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
using System.Reflection;
using System.Runtime.InteropServices;
using System.Windows.Forms;

internal static class Installer
{
    // Both stamped by build-release.ps1.
    private const string Version = "__VERSION__";
    private const string Commit  = "__COMMIT__";

    private const string ResourceName = "payload.zip";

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
            // Anything else is a setup.ps1 switch (-SkipUsbBind, -Distro ...).
            passthrough.Add(a);
        }

        Console.WriteLine();
        Write(ConsoleColor.Cyan, "########################################################");
        Write(ConsoleColor.Cyan, "#  CANable bench installer " + Version);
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

    private static bool Eq(string a, string b)
    {
        return string.Equals(a, b, StringComparison.OrdinalIgnoreCase);
    }

    private static void Usage()
    {
        Console.WriteLine();
        Console.WriteLine("  canable-bench-setup.exe " + Version);
        Console.WriteLine();
        Console.WriteLine("  Unpacks the CANable bench and runs its one-time setup.");
        Console.WriteLine();
        Console.WriteLine("    --project <path>   the WPILib robot project to pin the natives to.");
        Console.WriteLine("                       Defaults to the current directory, or asks.");
        Console.WriteLine("    --dir <path>       where to unpack the bench.");
        Console.WriteLine("                       Default: %USERPROFILE%\\canable-bench");
        Console.WriteLine("    --extract-only     unpack and stop. Run setup.ps1 yourself.");
        Console.WriteLine("    --version          print the version and exit.");
        Console.WriteLine();
        Console.WriteLine("  Any other switch is passed straight to setup.ps1 (-SkipUsbBind,");
        Console.WriteLine("  -Distro <name>).");
        Console.WriteLine();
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
