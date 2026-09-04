// Self-extracting installer for the CANable bench.
//
// The bench is a folder of PowerShell and shell scripts, and on a fresh Windows
// machine that folder is genuinely hard to run: a ZIP from GitHub arrives with
// mark-of-the-web on every file, the default execution policy refuses unsigned
// .ps1 files outright, and "cd into your robot project first" is a step that a
// student double-clicking a download will not have done. This wraps all of that
// into one artifact - it carries the bench as an embedded ZIP, unpacks it,
// finds (or asks for) the robot project, and runs setup.ps1 with an execution
// policy that cannot refuse it.
//
// Built by tools/build-release.ps1 with the .NET Framework compiler that ships
// in Windows, so producing a release needs nothing installed.

using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.IO;
using System.IO.Compression;
using System.Linq;
using System.Net;
using System.Reflection;
using System.Runtime.InteropServices;
using System.Security.Cryptography;
using System.Windows.Forms;

internal static class Installer
{
    // All stamped by build-release.ps1.
    private const string Version = "__VERSION__";
    private const string Commit  = "__COMMIT__";

    // "wsl" or "vm". Two editions from one source file, and deliberately so: they
    // differ in about eighty lines - what happens after the bench is unpacked -
    // and out of a copy of this file the two would drift in the four hundred they
    // share. The wsl edition hands over to setup.ps1, which needs WSL2 and an
    // administrator; the vm edition downloads a Linux guest and a trimmed QEMU
    // and needs neither.
    private const string Edition = "__EDITION__";

    // The two things too large for git, published as release assets and fetched
    // on first install. Both are checked against a SHA-256 stamped into this
    // executable at build time - so what a school PC ends up running is what was
    // built, and a truncated or substituted download stops here rather than
    // becoming a VM that behaves oddly.
    private const string ImageUrl   = "__IMAGE_URL__";
    private const string ImageSha   = "__IMAGE_SHA__";
    private const string QemuUrl    = "__QEMU_URL__";
    private const string QemuSha    = "__QEMU_SHA__";

    private const string ResourceName = "payload.zip";

    private static bool IsVmEdition { get { return Edition == "vm"; } }

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern uint GetConsoleProcessList(uint[] processList, uint count);

    // True when the console belongs to us alone, which is what double-clicking
    // from Explorer looks like. Run from an existing PowerShell there are at
    // least two processes on it, and pausing would just be in the way.
    private static bool OwnsConsole()
    {
        try
        {
            uint[] buf = new uint[4];
            return GetConsoleProcessList(buf, (uint)buf.Length) <= 1;
        }
        catch { return false; }
    }

    private static void Say(string m)  { Console.WriteLine("   " + m); }
    private static void Ok(string m)   { Write(ConsoleColor.Green,  "   [ok]   " + m); }
    private static void Warn(string m) { Write(ConsoleColor.Yellow, "   [warn] " + m); }
    private static void Head(string m) { Console.WriteLine(); Write(ConsoleColor.Cyan, "== " + m); }

    private static void Write(ConsoleColor c, string m)
    {
        ConsoleColor old = Console.ForegroundColor;
        try { Console.ForegroundColor = c; Console.WriteLine(m); }
        finally { Console.ForegroundColor = old; }
    }

    private sealed class BenchException : Exception
    {
        public BenchException(string message) : base(message) { }
    }

    [STAThread]
    private static int Main(string[] args)
    {
        int rc;
        try
        {
            rc = Run(args);
        }
        catch (BenchException ex)
        {
            Console.WriteLine();
            Write(ConsoleColor.Red, "   [FAIL] " + ex.Message);
            rc = 1;
        }
        catch (Exception ex)
        {
            Console.WriteLine();
            Write(ConsoleColor.Red, "   [FAIL] " + ex.GetType().Name + ": " + ex.Message);
            rc = 1;
        }

        if (OwnsConsole())
        {
            Console.WriteLine();
            Console.WriteLine("   Press Enter to close this window.");
            try { Console.ReadLine(); } catch { }
        }
        return rc;
    }

    private static int Run(string[] args)
    {
        string installDir = null;
        string project = null;
        string assetsDir = null;
        bool extractOnly = false;
        var passthrough = new List<string>();

        for (int i = 0; i < args.Length; i++)
        {
            string a = args[i];
            string k = a.StartsWith("--") ? a.Substring(2) : (a.StartsWith("-") ? a.Substring(1) : a);

            if (Eq(k, "help") || Eq(k, "h") || Eq(k, "?")) { Usage(); return 0; }
            if (Eq(k, "version") || Eq(k, "v"))
            {
                Console.WriteLine("canable-bench " + Version + " (" + Commit + ")");
                return 0;
            }
            if (Eq(k, "extract-only") || Eq(k, "extractonly")) { extractOnly = true; continue; }
            if (Eq(k, "dir") || Eq(k, "installdir") || Eq(k, "install-dir"))
            {
                if (i + 1 >= args.Length) throw new BenchException(a + " needs a path after it.");
                installDir = args[++i];
                continue;
            }
            if (Eq(k, "project") || Eq(k, "p"))
            {
                if (i + 1 >= args.Length) throw new BenchException(a + " needs a path after it.");
                project = args[++i];
                continue;
            }
            // For a school with no internet on the machines it is installing on:
            // put bench.qcow2 and qemu.zip on a memory stick, point at it, and
            // nothing is downloaded. The SHA-256 check is the same either way, so
            // a stick with the wrong build on it is caught rather than trusted.
            if (Eq(k, "assets") || Eq(k, "assets-dir"))
            {
                if (i + 1 >= args.Length) throw new BenchException(a + " needs a path after it.");
                assetsDir = args[++i];
                continue;
            }
            // Anything else is a setup.ps1 switch (-SkipUsbBind, -Distro ...).
            passthrough.Add(a);
        }

        Console.WriteLine();
        Write(ConsoleColor.Cyan, "########################################################");
        Write(ConsoleColor.Cyan, "#  CANable bench installer " + Version +
                                 (IsVmEdition ? "  (school computers: no WSL, no admin)" : ""));
        Write(ConsoleColor.Cyan, "########################################################");

        if (string.IsNullOrEmpty(installDir)) installDir = DefaultInstallDir();
        installDir = Path.GetFullPath(installDir);

        string why = PathUnusable(installDir, "install directory");
        if (why != null) throw new BenchException(why);

        // ----------------------------------------------------------- project --
        // Resolved BEFORE anything is written, so cancelling the file dialog or
        // pointing at the wrong folder leaves the machine exactly as it was.
        if (!extractOnly)
        {
            Head("Robot project");
            if (string.IsNullOrEmpty(project)) project = FindProject();
            if (string.IsNullOrEmpty(project)) throw new BenchException(
                "no robot project chosen, so there is nothing to pin the natives to.\n" +
                "          Re-run from inside your robot project, or pass:\n" +
                "            canable-bench-setup.exe --project C:\\path\\to\\YourRobotProject");

            project = Path.GetFullPath(project);
            why = PathUnusable(project, "robot project");
            if (why != null) throw new BenchException(why);
            if (!IsWpilibProject(project)) throw new BenchException(
                "that is not a WPILib robot project - no build.gradle, gradlew.bat and vendordeps in:\n" +
                "          " + project);
            Ok(project);
        }

        // ------------------------------------------------------------ unpack --
        Head("Unpacking the bench");
        Directory.CreateDirectory(installDir);
        int files = Extract(installDir);
        Ok(files + " files -> " + installDir);

        // The bench reads its own folder for prebuilt modules and wsl/*.sh, so a
        // half-written unpack is worth catching here rather than three minutes
        // into a WSL step.
        foreach (string need in new[] { "setup.ps1", "run-bench.ps1", "wsl", "lib" })
        {
            string p = Path.Combine(installDir, need);
            if (!File.Exists(p) && !Directory.Exists(p))
                throw new BenchException("the unpacked bench is missing " + need + " - the download may be truncated.");
        }

        if (extractOnly)
        {
            Console.WriteLine();
            Say("Unpacked only, as asked. Set it up with:");
            Say("  " + Path.Combine(installDir, "setup.ps1"));
            return 0;
        }

        if (IsVmEdition) return SetUpVm(installDir, project, assetsDir);

        WriteSessionLauncher(installDir, project);

        // ------------------------------------------------------------- setup --
        Head("Handing over to setup.ps1");
        Say("This is the long part. Expect a few administrator prompts.");
        Console.WriteLine();

        var ps = new List<string>
        {
            "-NoProfile",
            "-ExecutionPolicy", "Bypass",
            "-File", Path.Combine(installDir, "setup.ps1"),
            "-Project", project
        };
        ps.AddRange(passthrough);

        int rc = RunPowerShell(ps, installDir);
        if (rc != 0)
        {
            Console.WriteLine();
            Warn("setup did not finish cleanly (exit " + rc + "). The message above says why.");
            Say("Fix it and re-run this installer, or run setup directly:");
            Say("  powershell -ExecutionPolicy Bypass -File \"" + Path.Combine(installDir, "setup.ps1") + "\" -Project \"" + project + "\"");
            return rc;
        }

        Console.WriteLine();
        Write(ConsoleColor.Green, "########################################################");
        Write(ConsoleColor.Green, "#  the bench lives at " + installDir);
        Write(ConsoleColor.Green, "#");
        Write(ConsoleColor.Green, "#  Every session, double-click:");
        Write(ConsoleColor.Green, "#     " + Path.Combine(installDir, "run-bench.cmd"));
        Write(ConsoleColor.Green, "#  or, from any robot project:");
        Write(ConsoleColor.Green, "#     " + Path.Combine(installDir, "run-bench.ps1"));
        Write(ConsoleColor.Green, "########################################################");
        return 0;
    }

    // ------------------------------------------------------------ vm edition --

    /// <summary>
    /// Finish an install that will run the bench inside QEMU.
    ///
    /// Everything this does, a student account can do. Nothing is installed, no
    /// service is registered, no driver is loaded and no administrator is asked
    /// for anything: two files are downloaded into the bench's own folder, one of
    /// them is unzipped, and a .cmd is written. That is the entire difference
    /// between this edition and one that needs WSL2.
    /// </summary>
    private static int SetUpVm(string installDir, string project, string assetsDir)
    {
        string vmDir = Path.Combine(installDir, "vm");
        Directory.CreateDirectory(vmDir);

        Head("The Linux guest and QEMU");
        Say("Two files, about 850 MB together. They are downloaded once and then");
        Say("belong to this folder - a later session reuses them.");
        Console.WriteLine();

        string image = Path.Combine(vmDir, "bench.qcow2");
        string qemuZip = Path.Combine(vmDir, "qemu.zip");
        FetchAsset("the Linux guest image", ImageUrl, ImageSha, image, assetsDir, "bench.qcow2");
        FetchAsset("QEMU", QemuUrl, QemuSha, qemuZip, assetsDir, "qemu.zip");

        Head("Unpacking QEMU");
        string qemuExe = Path.Combine(vmDir, "qemu\\qemu-system-x86_64.exe");
        if (File.Exists(qemuExe))
        {
            Ok("already unpacked");
        }
        else
        {
            int n = Unzip(qemuZip, vmDir);
            if (!File.Exists(qemuExe))
                throw new BenchException("qemu.zip unpacked, but there is no vm\\qemu\\qemu-system-x86_64.exe in it.\n" +
                                         "          The archive is not the one this installer was built against.");
            Ok(n + " files -> " + Path.Combine(vmDir, "qemu"));
        }
        // The zip has done its job and is a quarter of the install. Keeping it
        // would double what a shared or roaming profile has to carry around.
        try { File.Delete(qemuZip); } catch { }

        WriteVmSessionLauncher(installDir, project);

        Console.WriteLine();
        Write(ConsoleColor.Green, "########################################################");
        Write(ConsoleColor.Green, "#  the bench lives at " + installDir);
        Write(ConsoleColor.Green, "#");
        Write(ConsoleColor.Green, "#  Plug the CANable in, then double-click:");
        Write(ConsoleColor.Green, "#     " + Path.Combine(installDir, "run-bench.cmd"));
        Write(ConsoleColor.Green, "#");
        Write(ConsoleColor.Green, "#  The first run boots the Linux guest, which takes about a");
        Write(ConsoleColor.Green, "#  minute, and then fetches your project's libraries, which");
        Write(ConsoleColor.Green, "#  takes several more. Later runs skip both.");
        Write(ConsoleColor.Green, "#");
        Write(ConsoleColor.Green, "#  Enable, the OpMode list and the gamepads open in your browser.");
        Write(ConsoleColor.Green, "########################################################");
        return 0;
    }

    /// <summary>
    /// Put one release asset in place: from a local directory if one was given,
    /// otherwise over the network - and in both cases only if its SHA-256 matches
    /// the one stamped into this executable.
    /// </summary>
    private static void FetchAsset(string what, string url, string wantSha, string dest,
                                   string assetsDir, string assetName)
    {
        if (string.IsNullOrEmpty(wantSha) || wantSha.StartsWith("__"))
            throw new BenchException("this installer was built without a checksum for " + what + ".\n" +
                                     "          It cannot verify what it downloads, so it will not download it.\n" +
                                     "          Rebuild the release with tools\\build-release.ps1.");

        // Already here and correct? Then there is nothing to do, and saying so is
        // worth more than a progress bar - this is the path a re-install takes.
        if (File.Exists(dest))
        {
            Say("checking the " + what + " already in vm\\ ...");
            string have = Sha256(dest);
            if (string.Equals(have, wantSha, StringComparison.OrdinalIgnoreCase))
            {
                Ok(what + " is already here and matches");
                return;
            }
            Warn("the " + what + " in vm\\ does not match this build - replacing it");
        }

        string tmp = dest + ".part";
        try { File.Delete(tmp); } catch { }

        if (!string.IsNullOrEmpty(assetsDir))
        {
            string src = Path.Combine(assetsDir, assetName);
            if (!File.Exists(src))
                throw new BenchException("--assets was given, but there is no " + assetName + " in:\n          " + assetsDir);
            Say("copying " + what + " from " + assetsDir);
            File.Copy(src, tmp, true);
        }
        else
        {
            Say("downloading " + what);
            Download(url, tmp);
        }

        string got = Sha256(tmp);
        if (!string.Equals(got, wantSha, StringComparison.OrdinalIgnoreCase))
        {
            try { File.Delete(tmp); } catch { }
            throw new BenchException(what + " does not match its published SHA-256.\n" +
                                     "          expected " + wantSha + "\n" +
                                     "          got      " + got + "\n" +
                                     "          The download was truncated, or it is not the file this\n" +
                                     "          installer was built against. Try again; if it keeps happening,\n" +
                                     "          something between you and GitHub is rewriting the file.");
        }
        if (File.Exists(dest)) File.Delete(dest);
        File.Move(tmp, dest);
        Ok(what + " (" + Mb(new FileInfo(dest).Length) + " MB, SHA-256 verified)");
    }

    private static string Mb(long bytes)
    {
        return ((bytes + 524288) / 1048576).ToString();
    }

    private static void Download(string url, string dest)
    {
        // GitHub has not accepted TLS 1.0 or 1.1 for years, and .NET Framework's
        // default on an un-patched machine is still SSL3|TLS. Without this the
        // download fails with "The request was aborted: Could not create SSL/TLS
        // secure channel", which names nothing anybody can act on.
        //
        // Written as a numeric cast because SecurityProtocolType.Tls13 does not
        // exist in the framework this is compiled against, and naming it would be
        // a build error on the very machines that ship the compiler being used.
        // 3072 is Tls12, 12288 is Tls13.
        try { ServicePointManager.SecurityProtocol = (SecurityProtocolType)(3072 | 12288); }
        catch { ServicePointManager.SecurityProtocol = (SecurityProtocolType)3072; }

        var request = (HttpWebRequest)WebRequest.Create(url);
        request.UserAgent = "canable-bench-installer/" + Version;
        request.Timeout = 60000;
        request.ReadWriteTimeout = 120000;
        // A school proxy is normally configured for the machine rather than for
        // this process, and DefaultWebProxy picks that up. Credentials too, so a
        // proxy that wants the logged-in user gets them.
        request.Proxy = WebRequest.DefaultWebProxy;
        if (request.Proxy != null) request.Proxy.Credentials = CredentialCache.DefaultCredentials;

        using (var response = (HttpWebResponse)request.GetResponse())
        using (Stream input = response.GetResponseStream())
        using (var output = new FileStream(dest, FileMode.Create, FileAccess.Write, FileShare.None, 1 << 20))
        {
            long total = response.ContentLength;
            byte[] buffer = new byte[1 << 20];
            long done = 0;
            int lastPct = -1;
            int read;
            while ((read = input.Read(buffer, 0, buffer.Length)) > 0)
            {
                output.Write(buffer, 0, read);
                done += read;
                if (total > 0)
                {
                    int pct = (int)(done * 100 / total);
                    if (pct != lastPct)
                    {
                        lastPct = pct;
                        Console.Write("\r   " + pct + "%  " + Mb(done) + " / " + Mb(total) + " MB   ");
                    }
                }
            }
            Console.WriteLine();
        }
    }

    private static string Sha256(string path)
    {
        using (var sha = SHA256.Create())
        using (var stream = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.Read, 1 << 20))
        {
            byte[] hash = sha.ComputeHash(stream);
            var sb = new System.Text.StringBuilder(hash.Length * 2);
            foreach (byte b in hash) sb.Append(b.ToString("x2"));
            return sb.ToString();
        }
    }

    private static int Unzip(string zipPath, string dest)
    {
        using (ZipArchive zip = ZipFile.OpenRead(zipPath))
        {
            int n = 0;
            foreach (ZipArchiveEntry e in zip.Entries)
            {
                if (string.IsNullOrEmpty(e.Name)) continue;
                // Same zip-slip guard as the payload extraction: an entry named
                // ..\..\something would otherwise land outside the bench folder.
                string target = Path.GetFullPath(Path.Combine(dest, e.FullName));
                string root = dest.EndsWith("\\") ? dest : dest + "\\";
                if (!target.StartsWith(root, StringComparison.OrdinalIgnoreCase))
                    throw new BenchException("archive entry escapes the target directory: " + e.FullName);
                Directory.CreateDirectory(Path.GetDirectoryName(target));
                e.ExtractToFile(target, true);
                n++;
            }
            return n;
        }
    }

    // As WriteSessionLauncher, but pinned to the VM backend. Not left to run-bench's
    // own auto-detection: a machine that later gains WSL - a student takes the
    // laptop home and installs it - would silently start using a bench that was
    // never set up, and fail in a way that has nothing to do with what changed.
    private static void WriteVmSessionLauncher(string installDir, string project)
    {
        string cmd = Path.Combine(installDir, "run-bench.cmd");
        string body =
            "@echo off\r\n" +
            "rem Written by the installer. Runs the bench inside the QEMU guest in vm\\,\r\n" +
            "rem against the project below. Edit the path to point at a different one.\r\n" +
            "rem\r\n" +
            "rem -Backend vm is pinned deliberately: this machine was set up for the VM,\r\n" +
            "rem and if WSL ever appears on it that is not a reason to start using it.\r\n" +
            "powershell -NoProfile -ExecutionPolicy Bypass -File \"%~dp0run-bench.ps1\" -Backend vm -Project \"" + project + "\" %*\r\n" +
            "if errorlevel 1 pause\r\n";
        try
        {
            File.WriteAllText(cmd, body);
            Ok("session launcher: " + cmd);
        }
        catch (Exception ex)
        {
            Warn("could not write run-bench.cmd (" + ex.Message + ") - run run-bench.ps1 -Backend vm directly.");
        }
    }

    private static bool Eq(string a, string b)
    {
        return string.Equals(a, b, StringComparison.OrdinalIgnoreCase);
    }

    private static void Usage()
    {
        Console.WriteLine();
        Console.WriteLine("  " + (IsVmEdition ? "canable-bench-vm-setup.exe " : "canable-bench-setup.exe ") + Version);
        Console.WriteLine();
        if (IsVmEdition)
        {
            Console.WriteLine("  Unpacks the CANable bench and the Linux guest it runs in.");
            Console.WriteLine();
            Console.WriteLine("  For a computer you are not an administrator on: no WSL, no Hyper-V,");
            Console.WriteLine("  nothing installed. The bench runs inside QEMU in software emulation,");
            Console.WriteLine("  and the CANable stays a COM port on Windows.");
        }
        else
        {
            Console.WriteLine("  Unpacks the CANable bench and runs its one-time setup.");
        }
        Console.WriteLine();
        Console.WriteLine("    --project <path>   the WPILib robot project to work on.");
        Console.WriteLine("                       Defaults to the current directory, or asks.");
        Console.WriteLine("    --dir <path>       where to unpack the bench.");
        Console.WriteLine("                       Default: %USERPROFILE%\\canable-bench");
        Console.WriteLine("    --extract-only     unpack and stop.");
        Console.WriteLine("    --version          print the version and exit.");
        if (IsVmEdition)
        {
            Console.WriteLine("    --assets <path>    take bench.qcow2 and qemu.zip from this folder");
            Console.WriteLine("                       instead of downloading them. For a room with no");
            Console.WriteLine("                       internet: copy them onto a memory stick once.");
            Console.WriteLine("                       The SHA-256 check applies either way.");
        }
        Console.WriteLine();
        if (!IsVmEdition)
        {
            Console.WriteLine("  Any other switch is passed straight to setup.ps1 (-SkipUsbBind,");
            Console.WriteLine("  -Distro <name>).");
            Console.WriteLine();
        }
    }

    // Mirrors lib\Usb.ps1's Test-BenchPathUsable. Both the bench directory and
    // the project get interpolated into single-quoted `bash -c` strings, one of
    // them as root, so the same two rules have to hold here - and it is far
    // better to say so before unpacking a bench somewhere unusable.
    private static string PathUnusable(string path, string what)
    {
        if (path.IndexOf('\'') >= 0)
            return "the " + what + " path contains an apostrophe:\n          " + path +
                   "\n          WSL is handed this path inside single quotes, so it cannot be used." +
                   "\n          Choose somewhere else with --dir.";
        if (path.StartsWith("\\\\") || path.Length < 3 || path[1] != ':' || path[2] != '\\')
            return "the " + what + " must be on a local drive, not a network path:\n          " + path;
        return null;
    }

    private static string DefaultInstallDir()
    {
        string home = Environment.GetEnvironmentVariable("USERPROFILE");
        // A domain machine can hand back a redirected or apostrophed profile, and
        // both are paths WSL cannot be given. Fall back rather than fail.
        if (!string.IsNullOrEmpty(home) && PathUnusable(Path.Combine(home, "canable-bench"), "x") == null)
            return Path.Combine(home, "canable-bench");
        return @"C:\canable-bench";
    }

    private static int Extract(string dest)
    {
        Assembly asm = Assembly.GetExecutingAssembly();
        using (Stream s = asm.GetManifestResourceStream(ResourceName))
        {
            if (s == null) throw new BenchException("this executable carries no payload - it was not built correctly.");
            using (var zip = new ZipArchive(s, ZipArchiveMode.Read))
            {
                int n = 0;
                foreach (ZipArchiveEntry e in zip.Entries)
                {
                    if (string.IsNullOrEmpty(e.Name)) continue; // directory entry

                    // Zip-slip: an entry named ..\..\something would otherwise be
                    // written outside the install directory.
                    string target = Path.GetFullPath(Path.Combine(dest, e.FullName));
                    string root = dest.EndsWith("\\") ? dest : dest + "\\";
                    if (!target.StartsWith(root, StringComparison.OrdinalIgnoreCase))
                        throw new BenchException("payload entry escapes the install directory: " + e.FullName);

                    Directory.CreateDirectory(Path.GetDirectoryName(target));
                    // Overwrite, but never clear the directory first: prebuilt/
                    // may hold kernel modules this machine spent 30 minutes
                    // building, and they are not in the payload.
                    e.ExtractToFile(target, true);
                    n++;
                }
                return n;
            }
        }
    }

    private static bool IsWpilibProject(string dir)
    {
        return File.Exists(Path.Combine(dir, "build.gradle"))
            && File.Exists(Path.Combine(dir, "gradlew.bat"))
            && Directory.Exists(Path.Combine(dir, "vendordeps"));
    }

    private static string FindProject()
    {
        string cwd = Directory.GetCurrentDirectory();
        if (IsWpilibProject(cwd))
        {
            Say("using the current directory");
            return cwd;
        }

        Say("this is not a robot project:");
        Say("  " + cwd);
        Console.WriteLine();
        Say("A file dialog is open - select the build.gradle of your robot project.");

        using (var dlg = new OpenFileDialog())
        {
            dlg.Title = "Select your robot project's build.gradle";
            dlg.Filter = "WPILib robot project (build.gradle)|build.gradle";
            dlg.CheckFileExists = true;
            dlg.InitialDirectory = Environment.GetFolderPath(Environment.SpecialFolder.UserProfile);
            if (dlg.ShowDialog() != DialogResult.OK) return null;
            return Path.GetDirectoryName(dlg.FileName);
        }
    }

    // A .cmd next to the bench, with the project baked in, so a session is a
    // double-click. run-bench.ps1 defaults to the current directory, and the
    // current directory of a double-clicked script is the bench - not a robot
    // project - so without this the obvious thing to click does not work.
    private static void WriteSessionLauncher(string installDir, string project)
    {
        string cmd = Path.Combine(installDir, "run-bench.cmd");
        string body =
            "@echo off\r\n" +
            "rem Written by the installer. Runs the bench against the project it was\r\n" +
            "rem set up against. Edit the path below to point at a different one, or\r\n" +
            "rem call run-bench.ps1 -Project <path> yourself.\r\n" +
            "powershell -NoProfile -ExecutionPolicy Bypass -File \"%~dp0run-bench.ps1\" -Project \"" + project + "\" %*\r\n" +
            "if errorlevel 1 pause\r\n";
        try
        {
            File.WriteAllText(cmd, body);
            Ok("session launcher: " + cmd);
        }
        catch (Exception ex)
        {
            Warn("could not write run-bench.cmd (" + ex.Message + ") - run run-bench.ps1 directly.");
        }
    }

    private static int RunPowerShell(List<string> argv, string workingDir)
    {
        var psi = new ProcessStartInfo
        {
            FileName = "powershell.exe",
            WorkingDirectory = workingDir,
            UseShellExecute = false
        };
        psi.Arguments = string.Join(" ", Quote(argv).ToArray());

        using (Process p = Process.Start(psi))
        {
            p.WaitForExit();
            return p.ExitCode;
        }
    }

    private static IEnumerable<string> Quote(IEnumerable<string> argv)
    {
        foreach (string a in argv)
            yield return (a.IndexOf(' ') >= 0 || a.Length == 0) ? "\"" + a + "\"" : a;
    }
}
