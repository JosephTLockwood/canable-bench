// Installer for the CANable bench - a window, not a console.
//
// The bench is a folder of PowerShell and shell scripts, and on a fresh Windows
// machine that folder is genuinely hard to run: a ZIP from GitHub arrives with
// mark-of-the-web on every file, the default execution policy refuses unsigned
// .ps1 files outright, and "cd into your robot project first" is a step that a
// student double-clicking a download will not have done. This wraps all of that
// into one artifact - it carries the bench as an embedded ZIP, unpacks it, fetches
// the two large pieces the bench needs (a Linux guest image and a trimmed QEMU,
// both checked against a SHA-256 built into this executable), and finishes the
// things that used to be left as homework: a desktop shortcut, a Start menu
// entry, and the CAN commands in WPILib's VS Code.
//
// It installs NOTHING system-wide. No service, no driver, no registry key, no
// elevation: files land in a folder in the user's own profile, and two shortcuts
// go in the user's own Desktop and Start Menu folders. That is the whole point -
// on the computers this exists for, a student has no administrator to ask.
//
// The same work runs headless for --extract-only and --unattended, which is how
// build-release.ps1 tests the payload and how a teacher installs twenty machines.
//
// Built by tools/build-release.ps1 with the .NET Framework compiler that ships in
// Windows, so producing a release needs nothing installed.

using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Drawing;
using System.IO;
using System.IO.Compression;
using System.Net;
using System.Reflection;
using System.Security.Cryptography;
using System.Text;
using System.Threading;
using System.Windows.Forms;

[assembly: System.Reflection.AssemblyTitle("CANable Bench setup")]
[assembly: System.Reflection.AssemblyProduct("CANable Bench")]
[assembly: System.Reflection.AssemblyDescription("Installs the CANable bench: robot code on real CTRE hardware over a CANable, with no administrator.")]
[assembly: System.Reflection.AssemblyInformationalVersion("__VERSION__")]

internal sealed class BenchException : Exception
{
    public BenchException(string message) : base(message) { }
}

internal sealed class InstallOptions
{
    public string InstallDir;
    public string Project;
    public string AssetsDir;
    public bool ExtractOnly;
    public bool DesktopShortcut = true;
    public bool StartMenu = true;
    public bool VsCode = true;
    public string WpilibRoot = Bench.DefaultWpilibRoot;
}

/// <summary>What the worker tells whoever is watching: a window, or a console.</summary>
internal interface IInstallProgress
{
    void Head(string m);
    void Say(string m);
    void Ok(string m);
    void Warn(string m);
    void Percent(int pct, string detail);   // -1 clears the bar
    /// <summary>VS Code is open. True to try again, false to skip the VS Code step.</summary>
    bool AskRetryVsCode();
}

internal static class Installer
{
    // All stamped by build-release.ps1.
    public const string Version = "__VERSION__";
    public const string Commit  = "__COMMIT__";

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

    [STAThread]
    private static int Main(string[] args)
    {
        var o = new InstallOptions();
        bool unattended = false;

        for (int i = 0; i < args.Length; i++)
        {
            string a = args[i];
            string k = a.StartsWith("--") ? a.Substring(2) : (a.StartsWith("-") ? a.Substring(1) : a);

            if (Eq(k, "help") || Eq(k, "h") || Eq(k, "?")) { Bench.UseParentConsole(); Usage(); return 0; }
            if (Eq(k, "version") || Eq(k, "v"))
            {
                Bench.UseParentConsole();
                Console.WriteLine("canable-bench " + Version + " (" + Commit + ")");
                return 0;
            }
            if (Eq(k, "extract-only") || Eq(k, "extractonly")) { o.ExtractOnly = true; unattended = true; continue; }
            if (Eq(k, "unattended") || Eq(k, "silent") || Eq(k, "quiet")) { unattended = true; continue; }
            if (Eq(k, "no-shortcut"))  { o.DesktopShortcut = false; continue; }
            if (Eq(k, "no-startmenu")) { o.StartMenu = false; continue; }
            if (Eq(k, "no-vscode"))    { o.VsCode = false; continue; }
            if (Eq(k, "dir") || Eq(k, "installdir") || Eq(k, "install-dir"))
            {
                if (i + 1 >= args.Length) return Bad(a + " needs a path after it.");
                o.InstallDir = args[++i];
                continue;
            }
            if (Eq(k, "project") || Eq(k, "p"))
            {
                if (i + 1 >= args.Length) return Bad(a + " needs a path after it.");
                o.Project = args[++i];
                continue;
            }
            if (Eq(k, "wpilib"))
            {
                if (i + 1 >= args.Length) return Bad(a + " needs a path after it.");
                o.WpilibRoot = args[++i];
                continue;
            }
            // For a school with no internet on the machines it is installing on:
            // put bench.qcow2 and qemu.zip on a memory stick, point at it, and
            // nothing is downloaded. The SHA-256 check is the same either way, so
            // a stick with the wrong build on it is caught rather than trusted.
            if (Eq(k, "assets") || Eq(k, "assets-dir"))
            {
                if (i + 1 >= args.Length) return Bad(a + " needs a path after it.");
                o.AssetsDir = args[++i];
                continue;
            }
            return Bad("unrecognised option: " + a + "\n          Try --help.");
        }

        if (string.IsNullOrEmpty(o.InstallDir)) o.InstallDir = DefaultInstallDir();
        if (string.IsNullOrEmpty(o.Project) && Bench.IsWpilibProject(Directory.GetCurrentDirectory()))
            o.Project = Directory.GetCurrentDirectory();

        if (unattended)
        {
            Bench.UseParentConsole();
            var console = new ConsoleProgress();
            try
            {
                Console.WriteLine();
                console.Head("CANable bench installer " + Version + "  (no admin needed)");
                InstallWorker.Run(o, console);
                return 0;
            }
            catch (BenchException ex) { Console.WriteLine(); console.Fail(ex.Message); return 1; }
            catch (Exception ex) { Console.WriteLine(); console.Fail(ex.GetType().Name + ": " + ex.Message); return 1; }
        }

        Ui.PrepareApplication();
        Application.Run(new InstallerForm(o));
        return 0;
    }

    private static int Bad(string why)
    {
        Bench.UseParentConsole();
        Console.WriteLine();
        Console.WriteLine("   [FAIL] " + why);
        // A bad switch on a double-clicked exe has nowhere to print to; a window
        // is the only thing the person will see.
        try { MessageBox.Show(why, "CANable Bench setup", MessageBoxButtons.OK, MessageBoxIcon.Warning); } catch { }
        return 2;
    }

    private static bool Eq(string a, string b)
    {
        return string.Equals(a, b, StringComparison.OrdinalIgnoreCase);
    }

    private static void Usage()
    {
        Console.WriteLine();
        Console.WriteLine("  canable-bench-setup.exe " + Version);
        Console.WriteLine();
        Console.WriteLine("  Unpacks the CANable bench and the Linux guest it runs in. Double-click");
        Console.WriteLine("  it for a window; the switches below are for scripted installs.");
        Console.WriteLine();
        Console.WriteLine("  Nothing is installed and nothing is elevated: the bench runs inside");
        Console.WriteLine("  QEMU in software emulation, and the CANable stays a COM port on");
        Console.WriteLine("  Windows' own in-box driver. No WSL, no Hyper-V, no administrator.");
        Console.WriteLine();
        Console.WriteLine("    --unattended       install with no window, using the switches below.");
        Console.WriteLine("    --project <path>   the WPILib robot project to start with. Optional;");
        Console.WriteLine("                       the app asks for one the first time otherwise.");
        Console.WriteLine("    --dir <path>       where to unpack the bench.");
        Console.WriteLine("                       Default: %USERPROFILE%\\canable-bench");
        Console.WriteLine("    --assets <path>    take bench.qcow2 and qemu.zip from this folder");
        Console.WriteLine("                       instead of downloading them. For a room with no");
        Console.WriteLine("                       internet: copy them onto a memory stick once.");
        Console.WriteLine("                       The SHA-256 check applies either way.");
        Console.WriteLine("    --wpilib <path>    where WPILib is, if not C:\\Users\\Public\\wpilib");
        Console.WriteLine("    --no-shortcut      no desktop shortcut");
        Console.WriteLine("    --no-startmenu     no Start menu entry");
        Console.WriteLine("    --no-vscode        do not add the CAN commands to WPILib's VS Code");
        Console.WriteLine("    --extract-only     unpack the bench and stop, fetching nothing.");
        Console.WriteLine("    --version          print the version and exit.");
        Console.WriteLine();
    }

    // ---------------------------------------------------------------- work ----

    internal static class InstallWorker
    {
        public static void Run(InstallOptions o, IInstallProgress p)
        {
            string installDir = Path.GetFullPath(o.InstallDir);
            string why = PathUnusable(installDir, "install directory");
            if (why != null) throw new BenchException(why);

            string project = null;
            if (!string.IsNullOrEmpty(o.Project))
            {
                project = Path.GetFullPath(o.Project);
                if (!Bench.IsWpilibProject(project))
                    throw new BenchException("that is not a WPILib robot project - no build.gradle, gradlew.bat and vendordeps in:\n          " + project);
            }

            // A running app holds its own exe open, and the extraction below
            // would fail on that one file with a message about sharing violations.
            if (!o.ExtractOnly && Process.GetProcessesByName("canable-bench").Length > 0)
                throw new BenchException("CANable Bench is open. Close it, then run this installer again.");

            // ------------------------------------------------------------ unpack --
            p.Head("Unpacking the bench");
            Directory.CreateDirectory(installDir);
            int files = Extract(installDir);
            p.Ok(files + " files -> " + installDir);

            foreach (string need in new[] { "run-bench.ps1", "install-vscode.ps1", "guest", "lib", "vm", Bench.AppExeName })
            {
                string path = Path.Combine(installDir, need);
                if (!File.Exists(path) && !Directory.Exists(path))
                    throw new BenchException("the unpacked bench is missing " + need + " - the download may be truncated.");
            }

            if (o.ExtractOnly)
            {
                p.Say("Unpacked only, as asked. The guest image and QEMU are not here, so the");
                p.Say("bench will not start until you fetch them - run this without --extract-only.");
                return;
            }

            // ------------------------------------------------------------- guest --
            string vmDir = Path.Combine(installDir, "vm");
            Directory.CreateDirectory(vmDir);

            p.Head("The Linux guest and QEMU");
            p.Say("Two files, about 850 MB together. Downloaded once; later installs reuse them.");

            string image = Path.Combine(vmDir, "bench.qcow2");
            string qemuZip = Path.Combine(vmDir, "qemu.zip");
            FetchAsset(p, "the Linux guest image", ImageUrl, ImageSha, image, o.AssetsDir, "bench.qcow2");
            FetchAsset(p, "QEMU", QemuUrl, QemuSha, qemuZip, o.AssetsDir, "qemu.zip");

            p.Head("Unpacking QEMU");
            string qemuExe = Path.Combine(vmDir, "qemu\\qemu-system-x86_64.exe");
            if (File.Exists(qemuExe))
            {
                p.Ok("already unpacked");
            }
            else
            {
                int n = Unzip(qemuZip, vmDir);
                if (!File.Exists(qemuExe))
                    throw new BenchException("qemu.zip unpacked, but there is no vm\\qemu\\qemu-system-x86_64.exe in it.\n" +
                                             "          The archive is not the one this installer was built against.");
                p.Ok(n + " files -> " + Path.Combine(vmDir, "qemu"));
            }
            // The zip has done its job and is a quarter of the install. Keeping it
            // would double what a shared or roaming profile has to carry around.
            try { File.Delete(qemuZip); } catch { }

            // ----------------------------------------------------------- settings --
            p.Head("Finishing");
            var settings = Bench.ReadSettings(installDir);
            if (project != null) settings["project"] = project;
            try
            {
                Bench.WriteSettings(installDir, settings);
                p.Ok(project != null ? "robot project: " + project : "no robot project yet - the app asks for one");
            }
            catch (Exception ex) { p.Warn("could not write bench.settings (" + ex.Message + ")"); }

            string appExe = Path.Combine(installDir, Bench.AppExeName);
            string desc = "Run robot code against real CTRE hardware over a CANable";
            if (o.DesktopShortcut)
            {
                try { Bench.CreateShortcut(Bench.DesktopShortcutPath(), appExe, installDir, desc); p.Ok("desktop shortcut: " + Bench.ShortcutName); }
                catch (Exception ex) { p.Warn("could not write the desktop shortcut: " + ex.Message); }
            }
            if (o.StartMenu)
            {
                try { Bench.CreateShortcut(Bench.StartMenuShortcutPath(), appExe, installDir, desc); p.Ok("Start menu entry: " + Bench.ShortcutName); }
                catch (Exception ex) { p.Warn("could not write the Start menu entry: " + ex.Message); }
            }

            // ------------------------------------------------------------ vs code --
            if (o.VsCode) InstallVsCode(p, installDir, o.WpilibRoot);

            p.Head("Done");
            p.Ok("the bench lives at " + installDir);
            p.Say("Plug the CANable in, open CANable Bench, and press Run robot code.");
        }

        /// <summary>
        /// Run install-vscode.ps1 hidden and show what it says. It refuses to work
        /// under a running VS Code (exit 2) - the editor owns its extension list
        /// and rewrites it from memory - so that case is offered as Retry/Skip
        /// rather than reported as a failure.
        /// </summary>
        private static void InstallVsCode(IInstallProgress p, string installDir, string wpilibRoot)
        {
            p.Head("The CAN commands in WPILib's VS Code");
            var years = Bench.WpilibYearsWithVsCode(wpilibRoot);
            if (years.Count == 0)
            {
                p.Warn("no WPILib VS Code found under " + wpilibRoot + " - skipped.");
                p.Say("Install WPILib, then use Tools > Add the CAN commands to VS Code in the app.");
                return;
            }
            p.Say("found WPILib " + string.Join(", ", years.ToArray()));

            while (true)
            {
                if (Bench.IsVsCodeRunning())
                {
                    if (p.AskRetryVsCode()) continue;
                    p.Warn("skipped because VS Code is open. Later: Tools > Add the CAN commands to VS Code in the app.");
                    return;
                }
                var args = new List<string>();
                if (!string.Equals(wpilibRoot, Bench.DefaultWpilibRoot, StringComparison.OrdinalIgnoreCase)) { args.Add("-WpilibRoot"); args.Add(wpilibRoot); }
                var psi = Bench.ScriptStartInfo(Path.Combine(installDir, "install-vscode.ps1"), args, installDir);
                string output;
                int rc;
                using (var proc = Process.Start(psi))
                {
                    output = proc.StandardOutput.ReadToEnd() + proc.StandardError.ReadToEnd();
                    proc.WaitForExit();
                    rc = proc.ExitCode;
                }
                foreach (string raw in output.Replace("\r", "").Split('\n'))
                {
                    string line = raw.Trim();
                    if (line.Length == 0 || line.StartsWith("==")) continue;
                    if (line.StartsWith("[ok]")) p.Ok(line.Substring(4).Trim());
                    else if (line.StartsWith("[warn]")) p.Warn(line.Substring(6).Trim());
                    else if (line.StartsWith("[FAIL]")) p.Warn(line.Substring(6).Trim());
                    else p.Say(line);
                }
                if (rc == 2)
                {
                    // The script saw a VS Code we did not - it started between the
                    // check above and the script's own. Same question.
                    if (p.AskRetryVsCode()) continue;
                    p.Warn("skipped because VS Code is open. Later: Tools > Add the CAN commands to VS Code in the app.");
                    return;
                }
                if (rc != 0) p.Warn("the VS Code step did not finish - the lines above say why. The bench itself is installed.");
                return;
            }
        }

        /// <summary>
        /// Put one release asset in place: from a local directory if one was given,
        /// otherwise over the network - and in both cases only if its SHA-256 matches
        /// the one stamped into this executable.
        /// </summary>
        private static void FetchAsset(IInstallProgress p, string what, string url, string wantSha, string dest,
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
                p.Say("checking the " + what + " already in vm\\ ...");
                string have = Sha256(dest);
                if (string.Equals(have, wantSha, StringComparison.OrdinalIgnoreCase))
                {
                    p.Ok(what + " is already here and matches");
                    return;
                }
                p.Warn("the " + what + " in vm\\ does not match this build - replacing it");
            }

            string tmp = dest + ".part";
            try { File.Delete(tmp); } catch { }

            if (!string.IsNullOrEmpty(assetsDir))
            {
                string src = Path.Combine(assetsDir, assetName);
                if (!File.Exists(src))
                    throw new BenchException("the offline folder has no " + assetName + " in it:\n          " + assetsDir);
                p.Say("copying " + what + " from " + assetsDir);
                File.Copy(src, tmp, true);
            }
            else
            {
                p.Say("downloading " + what);
                Download(p, what, url, tmp);
            }

            p.Percent(-1, "checking " + what);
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
            p.Percent(-1, null);
            p.Ok(what + " (" + Mb(new FileInfo(dest).Length) + " MB, SHA-256 verified)");
        }

        private static string Mb(long bytes)
        {
            return ((bytes + 524288) / 1048576).ToString();
        }

        private static void Download(IInstallProgress p, string what, string url, string dest)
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
                            p.Percent(pct, what + "  " + Mb(done) + " / " + Mb(total) + " MB");
                        }
                    }
                }
            }
        }

        private static string Sha256(string path)
        {
            using (var sha = SHA256.Create())
            using (var stream = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.Read, 1 << 20))
            {
                byte[] hash = sha.ComputeHash(stream);
                var sb = new StringBuilder(hash.Length * 2);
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
                        // Overwrite, but never clear the directory first. vm/ holds
                        // the guest image, the unpacked QEMU and the guest's disk,
                        // none of which are in the payload and all of which an
                        // upgrade over an existing install must leave alone.
                        e.ExtractToFile(target, true);
                        n++;
                    }
                    return n;
                }
            }
        }
    }

    // One rule, and it is about the guest disk rather than about quoting.
    //
    // The guest's 8 GB copy-on-write disk lives under the install directory and
    // QEMU writes to it constantly for the whole session. On a network share that
    // is slow enough to look broken and, on a disconnect, corrupts the disk under
    // a running guest. Said before anything is unpacked rather than discovered an
    // hour in.
    internal static string PathUnusable(string path, string what)
    {
        if (path.StartsWith("\\\\") || path.Length < 3 || path[1] != ':' || path[2] != '\\')
            return "the " + what + " must be on a local drive, not a network path:\n          " + path +
                   "\n          The guest's disk lives there and is written to for the whole\n" +
                   "          session. Choose a local folder.";
        return null;
    }

    internal static string DefaultInstallDir()
    {
        string home = Environment.GetEnvironmentVariable("USERPROFILE");
        // A domain machine can hand back a redirected profile on a network share,
        // which the rule above refuses. Fall back rather than fail.
        if (!string.IsNullOrEmpty(home) && PathUnusable(Path.Combine(home, "canable-bench"), "x") == null)
            return Path.Combine(home, "canable-bench");
        return @"C:\canable-bench";
    }

    // ------------------------------------------------------------- console ---

    private sealed class ConsoleProgress : IInstallProgress
    {
        private bool barShown;
        public void Head(string m) { EndBar(); Console.WriteLine(); Write(ConsoleColor.Cyan, "== " + m); }
        public void Say(string m)  { EndBar(); Console.WriteLine("   " + m); }
        public void Ok(string m)   { EndBar(); Write(ConsoleColor.Green,  "   [ok]   " + m); }
        public void Warn(string m) { EndBar(); Write(ConsoleColor.Yellow, "   [warn] " + m); }
        public void Fail(string m) { EndBar(); Write(ConsoleColor.Red,    "   [FAIL] " + m); }
        public void Percent(int pct, string detail)
        {
            if (pct < 0) { EndBar(); return; }
            barShown = true;
            Console.Write("\r   " + pct + "%  " + detail + "   ");
        }
        public bool AskRetryVsCode()
        {
            // Nobody is there to answer in an unattended install.
            return false;
        }
        private void EndBar() { if (barShown) { Console.WriteLine(); barShown = false; } }
        private static void Write(ConsoleColor c, string m)
        {
            ConsoleColor old = Console.ForegroundColor;
            try { Console.ForegroundColor = c; Console.WriteLine(m); }
            finally { Console.ForegroundColor = old; }
        }
    }
}

// ---------------------------------------------------------------------------
// The window.
// ---------------------------------------------------------------------------

internal sealed class InstallerForm : Form, IInstallProgress
{
    private readonly InstallOptions opts;

    private TextBox projectBox, dirBox, assetsBox, wpilibBox;
    private CheckBox desktopChk, startChk, vscodeChk, offlineChk;
    private Label wpilibHint, statusLabel, detailLabel;
    private Button projectBrowse, dirBrowse, assetsBrowse, wpilibBrowse, installBtn, openBtn, closeBtn;
    private ProgressBar bar;
    private RichTextBox log;
    private TableLayoutPanel formCard;
    private Panel statusDot;

    private bool running, finished;

    public InstallerForm(InstallOptions o)
    {
        opts = o;
        Text = "CANable Bench setup";
        Ui.StyleForm(this);
        StartPosition = FormStartPosition.CenterScreen;
        FormBorderStyle = FormBorderStyle.FixedSingle;
        MaximizeBox = false;

        SuspendLayout();
        AutoScaleDimensions = new SizeF(96f, 96f);
        AutoScaleMode = AutoScaleMode.Dpi;
        Build();
        ClientSize = new Size(760, 720);
        ResumeLayout(false);
        PerformLayout();

        projectBox.Text = o.Project ?? "";
        dirBox.Text = o.InstallDir;
        desktopChk.Checked = o.DesktopShortcut;
        startChk.Checked = o.StartMenu;
        wpilibBox.Text = o.WpilibRoot;
        RefreshWpilibHint();
        vscodeChk.Checked = o.VsCode && Bench.WpilibYearsWithVsCode(o.WpilibRoot).Count > 0;
        if (!string.IsNullOrEmpty(o.AssetsDir)) { offlineChk.Checked = true; assetsBox.Text = o.AssetsDir; }
        FormClosing += delegate(object s, FormClosingEventArgs e)
        {
            if (running && MessageBox.Show(this, "The install is still running. Close anyway?\n\nA half-fetched guest image is thrown away; run the installer again to finish.",
                                            "Setup is running", MessageBoxButtons.OKCancel, MessageBoxIcon.Warning) != DialogResult.OK)
                e.Cancel = true;
        };
    }

    private void Build()
    {
        var band = Ui.Band("CANable Bench setup", "Installs nothing system-wide.  No WSL, no Hyper-V, no administrator - just a folder in your profile.", null);

        var root = new TableLayoutPanel { Dock = DockStyle.Fill, Padding = new Padding(18, 14, 18, 14), ColumnCount = 1 };
        root.ColumnStyles.Add(new ColumnStyle(SizeType.Percent, 100));
        root.RowStyles.Add(new RowStyle(SizeType.AutoSize));
        root.RowStyles.Add(new RowStyle(SizeType.Percent, 100));
        root.RowStyles.Add(new RowStyle(SizeType.AutoSize));

        // ---- the form card -------------------------------------------------------
        formCard = Ui.Card();
        formCard.Dock = DockStyle.Top;
        formCard.Margin = new Padding(0, 0, 0, 12);

        projectBox = Ui.TextBox(); projectBrowse = Ui.Secondary("Browse\u2026");
        projectBrowse.Click += delegate
        {
            using (var dlg = new OpenFileDialog())
            {
                dlg.Title = "Select your robot project's build.gradle";
                dlg.Filter = "WPILib robot project (build.gradle)|build.gradle";
                dlg.CheckFileExists = true;
                dlg.InitialDirectory = Directory.Exists(projectBox.Text) ? projectBox.Text : Environment.GetFolderPath(Environment.SpecialFolder.UserProfile);
                if (dlg.ShowDialog(this) == DialogResult.OK) projectBox.Text = Path.GetDirectoryName(dlg.FileName);
            }
        };
        formCard.Controls.Add(PathRow("Robot project", projectBox, projectBrowse,
            "Optional. The folder with build.gradle in it. The app asks for one the first time if you leave this empty."), 0, 0);

        dirBox = Ui.TextBox(); dirBrowse = Ui.Secondary("Browse\u2026");
        dirBrowse.Click += delegate
        {
            using (var dlg = new FolderBrowserDialog())
            {
                dlg.Description = "Where to put the bench (a folder called canable-bench is created inside)";
                dlg.ShowNewFolderButton = true;
                if (dlg.ShowDialog(this) == DialogResult.OK)
                {
                    string chosen = dlg.SelectedPath;
                    if (!chosen.EndsWith("canable-bench", StringComparison.OrdinalIgnoreCase)) chosen = Path.Combine(chosen, "canable-bench");
                    dirBox.Text = chosen;
                }
            }
        };
        var dirRow = PathRow("Install to", dirBox, dirBrowse,
            "A local drive, about 2 GB. The Linux guest's disk lives here and is written to constantly, so not a network share.");
        dirRow.Margin = new Padding(0, 10, 0, 0);
        formCard.Controls.Add(dirRow, 0, 1);

        var checks = new FlowLayoutPanel { FlowDirection = FlowDirection.TopDown, AutoSize = true, WrapContents = false, BackColor = Color.Transparent, Margin = new Padding(0, 12, 0, 0) };
        desktopChk = Ui.Check("Put a CANable Bench shortcut on the desktop", true);
        startChk   = Ui.Check("Add CANable Bench to the Start menu", true);
        vscodeChk  = Ui.Check("Add the CAN commands to WPILib's VS Code  (Ctrl+Shift+P, then \"CAN\")", true);
        checks.Controls.Add(desktopChk);
        checks.Controls.Add(startChk);
        checks.Controls.Add(vscodeChk);
        formCard.Controls.Add(checks, 0, 2);

        // WPILib location, under the VS Code checkbox, indented.
        wpilibBox = Ui.TextBox(); wpilibBrowse = Ui.Secondary("Change\u2026");
        wpilibBrowse.Click += delegate
        {
            using (var dlg = new FolderBrowserDialog())
            {
                dlg.Description = "Choose the WPILib folder (the one holding the year folders, e.g. 2027)";
                dlg.ShowNewFolderButton = false;
                if (dlg.ShowDialog(this) == DialogResult.OK) { wpilibBox.Text = dlg.SelectedPath; RefreshWpilibHint(); }
            }
        };
        wpilibBox.ReadOnly = true;
        var wpilibRow = PathRow("WPILib folder", wpilibBox, wpilibBrowse, null);
        wpilibRow.Margin = new Padding(24, 2, 0, 0);
        wpilibHint = Ui.Hint("");
        wpilibHint.Margin = new Padding(24, 0, 0, 0);
        formCard.Controls.Add(wpilibRow, 0, 3);
        formCard.Controls.Add(wpilibHint, 0, 4);
        vscodeChk.CheckedChanged += delegate { wpilibRow.Enabled = vscodeChk.Checked; };

        offlineChk = Ui.Check("No internet here: take the two large files (bench.qcow2, qemu.zip) from a folder or memory stick", false);
        offlineChk.Margin = new Padding(3, 12, 3, 0);
        assetsBox = Ui.TextBox(); assetsBrowse = Ui.Secondary("Browse\u2026");
        assetsBrowse.Click += delegate
        {
            using (var dlg = new FolderBrowserDialog())
            {
                dlg.Description = "The folder holding bench.qcow2 and qemu.zip";
                if (dlg.ShowDialog(this) == DialogResult.OK) assetsBox.Text = dlg.SelectedPath;
            }
        };
        var assetsRow = PathRow("Files are in", assetsBox, assetsBrowse, "Both files are still checked against the SHA-256 built into this installer.");
        assetsRow.Margin = new Padding(24, 2, 0, 0);
        assetsRow.Enabled = false;
        offlineChk.CheckedChanged += delegate { assetsRow.Enabled = offlineChk.Checked; };
        formCard.Controls.Add(offlineChk, 0, 5);
        formCard.Controls.Add(assetsRow, 0, 6);
        root.Controls.Add(formCard, 0, 0);

        // ---- progress card ----------------------------------------------------------
        var progCard = Ui.Card();
        progCard.AutoSize = false;
        progCard.Dock = DockStyle.Fill;
        progCard.Margin = new Padding(0);
        progCard.Padding = new Padding(12, 10, 12, 10);
        progCard.RowStyles.Add(new RowStyle(SizeType.AutoSize));
        progCard.RowStyles.Add(new RowStyle(SizeType.AutoSize));
        progCard.RowStyles.Add(new RowStyle(SizeType.Percent, 100));
        bar = new ProgressBar { Dock = DockStyle.Top, Height = 8, Style = ProgressBarStyle.Continuous, Margin = new Padding(0, 0, 0, 6), Visible = false };
        detailLabel = Ui.Hint("Ready to install.");
        detailLabel.Margin = new Padding(0, 0, 0, 6);
        log = Ui.LogBox();
        log.Dock = DockStyle.Fill;
        var logHost = new Panel { Dock = DockStyle.Fill, Margin = new Padding(0), BackColor = Ui.CardBack };
        logHost.Controls.Add(log);
        progCard.Controls.Add(bar, 0, 0);
        progCard.Controls.Add(detailLabel, 0, 1);
        progCard.Controls.Add(logHost, 0, 2);
        root.Controls.Add(progCard, 0, 1);

        // ---- bottom row ----------------------------------------------------------------
        var bottom = new TableLayoutPanel { Dock = DockStyle.Top, AutoSize = true, ColumnCount = 5, BackColor = Color.Transparent, Margin = new Padding(0, 12, 0, 0) };
        bottom.ColumnStyles.Add(new ColumnStyle(SizeType.AutoSize));
        bottom.ColumnStyles.Add(new ColumnStyle(SizeType.Percent, 100));
        bottom.ColumnStyles.Add(new ColumnStyle(SizeType.AutoSize));
        bottom.ColumnStyles.Add(new ColumnStyle(SizeType.AutoSize));
        bottom.ColumnStyles.Add(new ColumnStyle(SizeType.AutoSize));
        statusDot = new Panel { Size = new Size(10, 10), BackColor = Ui.InkSoft, Margin = new Padding(2, 13, 8, 0) };
        Ui.Round(statusDot, 5);
        statusLabel = new Label { Text = "Nothing has been changed yet.", AutoSize = true, Anchor = AnchorStyles.Left, Margin = new Padding(0, 9, 8, 0), Font = Ui.BodyBold, ForeColor = Ui.Ink };
        closeBtn = Ui.Secondary("Close"); closeBtn.Margin = new Padding(0, 0, 8, 0); closeBtn.Padding = new Padding(22, 5, 22, 5);
        closeBtn.Click += delegate { Close(); };
        openBtn = Ui.Button("Open CANable Bench", Ui.Green, Ui.GreenDark, Color.White); openBtn.Visible = false; openBtn.Margin = new Padding(0);
        openBtn.Click += delegate
        {
            try { Process.Start(new ProcessStartInfo(Path.Combine(Path.GetFullPath(dirBox.Text), Bench.AppExeName)) { WorkingDirectory = Path.GetFullPath(dirBox.Text), UseShellExecute = true }); }
            catch (Exception ex) { MessageBox.Show(this, "Could not start the app: " + ex.Message, "CANable Bench", MessageBoxButtons.OK, MessageBoxIcon.Warning); return; }
            Close();
        };
        installBtn = Ui.Primary("Install"); installBtn.Margin = new Padding(0); installBtn.Padding = new Padding(28, 5, 28, 5);
        installBtn.Click += delegate { StartInstall(); };
        bottom.Controls.Add(statusDot, 0, 0);
        bottom.Controls.Add(statusLabel, 1, 0);
        bottom.Controls.Add(closeBtn, 2, 0);
        bottom.Controls.Add(openBtn, 3, 0);
        bottom.Controls.Add(installBtn, 4, 0);
        root.Controls.Add(bottom, 0, 2);

        Controls.Add(root);
        Controls.Add(band);
        root.BringToFront();
    }

    private static TableLayoutPanel PathRow(string label, TextBox box, Button browse, string hint)
    {
        var row = new TableLayoutPanel { Dock = DockStyle.Top, AutoSize = true, ColumnCount = 3, BackColor = Color.Transparent, Margin = new Padding(0) };
        row.ColumnStyles.Add(new ColumnStyle(SizeType.Absolute, 118));
        row.ColumnStyles.Add(new ColumnStyle(SizeType.Percent, 100));
        row.ColumnStyles.Add(new ColumnStyle(SizeType.AutoSize));
        var l = Ui.Label(label); l.Margin = new Padding(0, 7, 8, 0);
        box.Dock = DockStyle.Fill; box.Margin = new Padding(0, 3, 8, 2);
        browse.Margin = new Padding(0); browse.Padding = new Padding(14, 3, 14, 3);
        row.Controls.Add(l, 0, 0);
        row.Controls.Add(box, 1, 0);
        row.Controls.Add(browse, 2, 0);
        if (hint != null)
        {
            var h = Ui.Hint(hint); h.Margin = new Padding(0, 0, 0, 0); h.MaximumSize = new Size(560, 0);
            row.Controls.Add(h, 1, 1);
        }
        return row;
    }

    private void RefreshWpilibHint()
    {
        var years = Bench.WpilibYearsWithVsCode(wpilibBox.Text);
        if (years.Count > 0)
        {
            wpilibHint.Text = "Found WPILib " + string.Join(", ", years.ToArray()) + ". Re-run this step after a WPILib upgrade (Tools menu in the app).";
            wpilibHint.ForeColor = Ui.InkSoft;
        }
        else
        {
            wpilibHint.Text = "No WPILib VS Code found there. WPILib normally installs to C:\\Users\\Public\\wpilib\\<year>; press Change if yours is elsewhere.";
            wpilibHint.ForeColor = Ui.LogWarn;
        }
    }

    // -------------------------------------------------------------- install ---

    private void StartInstall()
    {
        if (running || finished) return;
        string project = projectBox.Text.Trim();
        if (project.Length > 0 && !Bench.IsWpilibProject(project))
        {
            MessageBox.Show(this, "That is not a WPILib robot project - there is no build.gradle, gradlew.bat and vendordeps in:\n\n" + project +
                            "\n\nChoose the project folder itself, or leave it empty and pick one in the app later.", "Not a robot project", MessageBoxButtons.OK, MessageBoxIcon.Warning);
            return;
        }
        string dir = dirBox.Text.Trim();
        if (dir.Length == 0) { MessageBox.Show(this, "Choose where to install.", "Install to", MessageBoxButtons.OK, MessageBoxIcon.Information); return; }
        string why = Installer.PathUnusable(Path.GetFullPath(dir), "install directory");
        if (why != null) { MessageBox.Show(this, why.Replace("\n          ", "\n"), "Install to", MessageBoxButtons.OK, MessageBoxIcon.Warning); return; }
        if (offlineChk.Checked && !Directory.Exists(assetsBox.Text.Trim()))
        {
            MessageBox.Show(this, "Choose the folder that holds bench.qcow2 and qemu.zip, or untick the offline option.", "Offline files", MessageBoxButtons.OK, MessageBoxIcon.Information);
            return;
        }

        opts.Project = project.Length > 0 ? project : null;
        opts.InstallDir = dir;
        opts.AssetsDir = offlineChk.Checked ? assetsBox.Text.Trim() : null;
        opts.DesktopShortcut = desktopChk.Checked;
        opts.StartMenu = startChk.Checked;
        opts.VsCode = vscodeChk.Checked;
        opts.WpilibRoot = wpilibBox.Text.Trim();

        running = true;
        formCard.Enabled = false;
        installBtn.Enabled = false;
        closeBtn.Enabled = true;
        SetStatus("Installing\u2026", Ui.Accent);
        log.Clear();

        var t = new Thread(() =>
        {
            try
            {
                Installer.InstallWorker.Run(opts, this);
                BeginInvoke(new Action(() =>
                {
                    running = false; finished = true;
                    SetStatus("Installed. Plug the CANable in and open the app.", Ui.Green);
                    detailLabel.Text = "Done.";
                    bar.Visible = false;
                    installBtn.Visible = false;
                    openBtn.Visible = true;
                    ActiveControl = openBtn;
                }));
            }
            catch (Exception ex)
            {
                string msg = ex is BenchException ? ex.Message : ex.GetType().Name + ": " + ex.Message;
                BeginInvoke(new Action(() =>
                {
                    running = false;
                    Append("[FAIL] " + msg.Replace("\n          ", "\n       ") + "\r\n", Ui.LogFail);
                    SetStatus("Setup did not finish - the red line says why.", Ui.Red);
                    detailLabel.Text = "Fix the problem above and press Install again.";
                    bar.Visible = false;
                    formCard.Enabled = true;
                    installBtn.Enabled = true;
                    installBtn.Text = "Try again";
                }));
            }
        });
        t.IsBackground = true;
        t.Start();
    }

    // ---------------------------------------------------------- IInstallProgress ---

    public void Head(string m) { Post(() => { Append("\r\n" + m + "\r\n", Ui.LogHead); detailLabel.Text = m; }); }
    public void Say(string m)  { Post(() => Append("   " + m + "\r\n", null)); }
    public void Ok(string m)   { Post(() => Append("   [ok]   " + m + "\r\n", Ui.LogOk)); }
    public void Warn(string m) { Post(() => Append("   [warn] " + m + "\r\n", Ui.LogWarn)); }
    public void Percent(int pct, string detail)
    {
        Post(() =>
        {
            if (pct < 0)
            {
                if (detail != null) { bar.Visible = true; bar.Style = ProgressBarStyle.Marquee; detailLabel.Text = detail + "\u2026"; }
                else { bar.Visible = false; bar.Style = ProgressBarStyle.Continuous; }
                return;
            }
            bar.Visible = true;
            bar.Style = ProgressBarStyle.Continuous;
            bar.Value = Math.Max(0, Math.Min(100, pct));
            detailLabel.Text = pct + "%   " + detail;
        });
    }
    public bool AskRetryVsCode()
    {
        var result = DialogResult.Cancel;
        Invoke(new Action(() =>
        {
            result = MessageBox.Show(this,
                "VS Code is open. Close it completely, then press Retry.\n\n" +
                "VS Code owns its extension list and rewrites it from memory, so the commands cannot be added underneath a running editor. " +
                "Press Cancel to skip this step; the app can do it later from its Tools menu.",
                "Close VS Code first", MessageBoxButtons.RetryCancel, MessageBoxIcon.Information);
        }));
        return result == DialogResult.Retry;
    }

    private void Post(Action a)
    {
        if (IsDisposed) return;
        try { BeginInvoke(a); } catch { }
    }

    private void Append(string text, Color? colour)
    {
        log.SelectionStart = log.TextLength;
        log.SelectionLength = 0;
        log.SelectionColor = colour ?? log.ForeColor;
        log.AppendText(text);
        log.SelectionColor = log.ForeColor;
        log.ScrollToCaret();
    }

    private void SetStatus(string s, Color dot)
    {
        statusLabel.Text = s;
        statusDot.BackColor = dot;
    }
}
