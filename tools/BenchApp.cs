// CANable Bench - the window a student actually uses.
//
// WHY THIS EXISTS
//
// The bench is a folder of PowerShell, and it works - but "double-click a .cmd,
// read a terminal, press Ctrl-C to stop" is a workflow for the person who wrote
// it, not for a student in a workshop. This is one window with three buttons and
// a Stop button. Everything it does, it does by running the same scripts the
// terminal always ran, hidden, and showing their output here; nothing about the
// bench's behaviour lives in this file. If the scripts change, this keeps working,
// and if this is missing, the scripts still run from a terminal exactly as before.
//
// WHAT STOP MEANS
//
// Ctrl-C in the old terminal reached only the PowerShell poll loop; the robot JVM
// is inside a QEMU guest behind a socket, and the script's `finally` asked the
// guest daemon to end the session (POST /stop), which signals the whole process
// group so Phoenix commands neutral before the bus closes. The Stop button does
// the same thing in the same order: ask the guest to stop, give the script a
// moment to notice and finish tidily, and only then - if it is stuck somewhere
// that has no session to stop, such as a Windows Gradle build - kill it. The
// guest and the CAN relay are never killed from here: they outlive a session on
// purpose (see lib/Benchd.ps1), and Guest > Shut down is the way to end them.
//
// Built by tools/build-release.ps1 with the C# compiler inside Windows. Nothing
// needs installing, and nothing here needs an administrator.

using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Drawing;
using System.IO;
using System.Management;
using System.Net;
using System.Text;
using System.Text.RegularExpressions;
using System.Threading;
using System.Windows.Forms;

[assembly: System.Reflection.AssemblyTitle("CANable Bench")]
[assembly: System.Reflection.AssemblyProduct("CANable Bench")]
[assembly: System.Reflection.AssemblyDescription("Robot code on real CTRE hardware over a CANable, with no administrator.")]
[assembly: System.Reflection.AssemblyInformationalVersion("__VERSION__")]

internal static class BenchApp
{
    // Stamped by build-release.ps1.
    public const string Version = "__VERSION__";
    public const string Commit  = "__COMMIT__";

    [STAThread]
    private static int Main(string[] args)
    {
        string project = null;
        string mode = null;

        for (int i = 0; i < args.Length; i++)
        {
            string a = args[i];
            string k = a.StartsWith("--") ? a.Substring(2) : (a.StartsWith("-") ? a.Substring(1) : a);
            if (Eq(k, "version") || Eq(k, "v"))
            {
                Bench.UseParentConsole();
                Console.WriteLine("canable-bench " + Version + " (" + Commit + ")");
                return 0;
            }
            if (Eq(k, "help") || Eq(k, "h") || Eq(k, "?"))
            {
                Bench.UseParentConsole();
                Console.WriteLine();
                Console.WriteLine("  canable-bench.exe " + Version);
                Console.WriteLine();
                Console.WriteLine("  Runs a WPILib robot project against real CTRE hardware over a CANable,");
                Console.WriteLine("  with no WSL, no Hyper-V and no administrator.");
                Console.WriteLine();
                Console.WriteLine("    --project <path>   open with this robot project selected");
                Console.WriteLine("    --run              start running the robot code straight away");
                Console.WriteLine("    --tuner-only       start the Tuner X-only mode straight away");
                Console.WriteLine("    --smoke-test       start verifying the rig straight away");
                Console.WriteLine("    --version          print the version and exit");
                Console.WriteLine();
                return 0;
            }
            if (Eq(k, "project") || Eq(k, "p"))
            {
                if (i + 1 < args.Length) project = args[++i];
                continue;
            }
            if (Eq(k, "run"))        { mode = "run";   continue; }
            if (Eq(k, "tuner-only") || Eq(k, "tuneronly")) { mode = "tuner"; continue; }
            if (Eq(k, "smoke-test") || Eq(k, "smoketest")) { mode = "smoke"; continue; }
        }

        Ui.PrepareApplication();
        Application.Run(new BenchForm(AppDomain.CurrentDomain.BaseDirectory.TrimEnd('\\'), project, mode));
        return 0;
    }

    private static bool Eq(string a, string b)
    {
        return string.Equals(a, b, StringComparison.OrdinalIgnoreCase);
    }
}

// ---------------------------------------------------------------------------
// Running one script, hidden, and streaming what it prints.
// ---------------------------------------------------------------------------

internal sealed class ScriptRun
{
    public event Action<string> Output;   // raw text, any thread
    public event Action<int> Exited;      // exit code, any thread

    private readonly Process proc;
    private volatile bool finished;

    public ScriptRun(string benchDir, string script, IEnumerable<string> args)
    {
        proc = new Process();
        proc.StartInfo = Bench.ScriptStartInfo(Path.Combine(benchDir, script), args, benchDir);
    }

    public bool HasExited { get { try { return proc.HasExited; } catch { return true; } } }

    public void Start()
    {
        proc.Start();
        // Read by chunk, not by line. The scripts print progress as dots with no
        // newline for up to a minute while the guest boots, and a line reader
        // would show nothing at all until the line ended.
        var t1 = new Thread(() => Pump(proc.StandardOutput));
        var t2 = new Thread(() => Pump(proc.StandardError));
        t1.IsBackground = true; t2.IsBackground = true;
        t1.Start(); t2.Start();

        // "Finished" is the PROCESS exiting, never the pipes closing. The pipes
        // are inherited by everything the script starts, and the Windows Gradle
        // build leaves a daemon behind that lives for hours - so end-of-file on
        // stdout would arrive long after the run had ended, and the window sat
        // with every button disabled after a smoke test had already printed PASS.
        // A short grace period lets the readers deliver what was written just
        // before the exit; after it, anything still arriving is a grandchild's.
        var w = new Thread(() =>
        {
            int code = -1;
            try { proc.WaitForExit(); code = proc.ExitCode; } catch { }
            Thread.Sleep(400);
            finished = true;
            var e = Exited;
            if (e != null) e(code);
        });
        w.IsBackground = true;
        w.Start();
    }

    private void Pump(StreamReader reader)
    {
        var buf = new char[4096];
        try
        {
            int n;
            while ((n = reader.Read(buf, 0, buf.Length)) > 0)
            {
                if (finished) break;
                var h = Output;
                if (h != null) h(new string(buf, 0, n));
            }
        }
        catch { }
    }

    /// <summary>
    /// Kill the script and whatever it started - EXCEPT the guest and the CAN
    /// relay, which are meant to outlive it. QEMU is a child of this PowerShell
    /// (start-vm.ps1 launches it) and so is the relay, so a plain process-tree
    /// kill would take the bench down with the session and cost the next run a
    /// minute's boot and a lost CAN path.
    /// </summary>
    public void Kill()
    {
        int root;
        try { root = proc.Id; } catch { return; }
        var children = new Dictionary<int, List<int>>();
        var names = new Dictionary<int, string>();
        var cmdlines = new Dictionary<int, string>();
        try
        {
            using (var searcher = new ManagementObjectSearcher("SELECT ProcessId, ParentProcessId, Name, CommandLine FROM Win32_Process"))
            foreach (ManagementObject o in searcher.Get())
            {
                int pid = Convert.ToInt32(o["ProcessId"]);
                int ppid = Convert.ToInt32(o["ParentProcessId"]);
                names[pid] = Convert.ToString(o["Name"]) ?? "";
                cmdlines[pid] = Convert.ToString(o["CommandLine"]) ?? "";
                if (!children.ContainsKey(ppid)) children[ppid] = new List<int>();
                children[ppid].Add(pid);
            }
        }
        catch { }

        var doomed = new List<int>();
        var queue = new Queue<int>();
        queue.Enqueue(root);
        while (queue.Count > 0)
        {
            int pid = queue.Dequeue();
            if (pid != root)
            {
                string name = names.ContainsKey(pid) ? names[pid] : "";
                string cl = cmdlines.ContainsKey(pid) ? cmdlines[pid] : "";
                if (name.StartsWith("qemu-system", StringComparison.OrdinalIgnoreCase)) continue;
                if (cl.IndexOf("can-relay.ps1", StringComparison.OrdinalIgnoreCase) >= 0) continue;
            }
            doomed.Add(pid);
            if (children.ContainsKey(pid)) foreach (int c in children[pid]) queue.Enqueue(c);
        }
        // Children first, so nothing gets a chance to notice its parent going and
        // do something clever about it.
        doomed.Reverse();
        foreach (int pid in doomed)
        {
            try { Process.GetProcessById(pid).Kill(); } catch { }
        }
    }
}

// ---------------------------------------------------------------------------
// The window.
// ---------------------------------------------------------------------------

internal sealed class BenchForm : Form
{
    private readonly string benchDir;
    private Dictionary<string, string> settings;

    private TextBox projectBox;
    private Button browseBtn, runBtn, tunerBtn, smokeBtn, stopBtn, dsBtn, guestBtn, toolsBtn, helpBtn;
    private Label statusLabel, warnLabel;
    private RichTextBox log;
    private CheckBox advToggle, mismatchChk, skipBuildChk, refreshChk;
    private FlowLayoutPanel advPanel;
    private TextBox busBox;
    private NumericUpDown armBox;
    private Panel statusDot;

    private ScriptRun run;
    private string runKind;          // "session" for the bench, "tool" for everything else
    private bool stopping;
    private string dsUrl;
    private int lineStart;           // where the current log line began, for colouring
    private readonly StringBuilder lineBuf = new StringBuilder();

    public BenchForm(string benchDir, string projectArg, string autoMode)
    {
        this.benchDir = benchDir;
        settings = Bench.ReadSettings(benchDir);

        Text = "CANable Bench";
        Ui.StyleForm(this);
        StartPosition = FormStartPosition.CenterScreen;

        // The designer's pattern, and the order matters: dimensions, then mode,
        // then every control, then resume. Scaling for the monitor's DPI happens
        // once, on the resume, over everything that has been added by then - a
        // form that sets these after its controls, or without suspending layout,
        // scales nothing and comes out at 96-dpi pixel sizes on a 150% laptop.
        SuspendLayout();
        AutoScaleDimensions = new SizeF(96f, 96f);
        AutoScaleMode = AutoScaleMode.Dpi;
        BuildBody();
        MinimumSize = new Size(820, 560);
        ClientSize = new Size(960, 680);
        ResumeLayout(false);
        PerformLayout();

        string project = projectArg;
        if (string.IsNullOrEmpty(project) && settings.ContainsKey("project")) project = settings["project"];
        if (!string.IsNullOrEmpty(project)) projectBox.Text = project;
        if (settings.ContainsKey("bus")) busBox.Text = settings["bus"];
        if (settings.ContainsKey("armMinutes")) { int m; if (int.TryParse(settings["armMinutes"], out m) && m >= 0 && m <= 1440) armBox.Value = m; }
        if (settings.ContainsKey("advanced") && settings["advanced"] == "1") advToggle.Checked = true;

        if (!Bench.GuestInstalled(benchDir))
        {
            warnLabel.Text = "The Linux guest is not installed beside this app (vm\\qemu and vm\\bench.qcow2 are missing). " +
                             "Run canable-bench-setup.exe to fetch it.";
            warnLabel.Visible = true;
        }

        Shown += delegate
        {
            Log("CANable Bench " + BenchApp.Version + "   bench folder: " + benchDir + "\r\n", Ui.LogHead);
            if (string.IsNullOrEmpty(projectBox.Text))
                Log("Choose your robot project (the folder with build.gradle in it), then press Run robot code.\r\n", null);
            else
                Log("Plug the CANable in, power the device, and press a button above.\r\n", null);
            ActiveControl = runBtn;
            if (autoMode != null) StartSession(autoMode);
        };
        FormClosing += OnClosing;
    }

    // ------------------------------------------------------------ layout ----

    private void BuildBody()
    {
        // -- the band ------------------------------------------------------------
        var bandButtons = new FlowLayoutPanel { AutoSize = true, BackColor = Color.Transparent, WrapContents = false, Margin = new Padding(0) };
        guestBtn = Ui.BandButton("Guest  \u25BE");
        toolsBtn = Ui.BandButton("Tools  \u25BE");
        helpBtn  = Ui.BandButton("Help  \u25BE");
        guestBtn.Click += delegate { GuestMenu().Show(guestBtn, new Point(0, guestBtn.Height)); };
        toolsBtn.Click += delegate { ToolsMenu().Show(toolsBtn, new Point(0, toolsBtn.Height)); };
        helpBtn.Click  += delegate { HelpMenu().Show(helpBtn, new Point(0, helpBtn.Height)); };
        bandButtons.Controls.Add(guestBtn);
        bandButtons.Controls.Add(toolsBtn);
        bandButtons.Controls.Add(helpBtn);
        var band = Ui.Band("CANable Bench", "Your robot code on real CTRE hardware, over a CANable.  No WSL, no Hyper-V, no administrator.", bandButtons);

        // -- content ---------------------------------------------------------------
        var root = new TableLayoutPanel();
        root.Dock = DockStyle.Fill;
        root.Padding = new Padding(18, 14, 18, 14);
        root.ColumnCount = 1;
        root.ColumnStyles.Add(new ColumnStyle(SizeType.Percent, 100));
        root.RowCount = 4;
        root.RowStyles.Add(new RowStyle(SizeType.AutoSize));     // controls card
        root.RowStyles.Add(new RowStyle(SizeType.AutoSize));     // warning
        root.RowStyles.Add(new RowStyle(SizeType.Percent, 100)); // log card
        root.RowStyles.Add(new RowStyle(SizeType.AutoSize));     // status

        // ---- controls card
        var card = Ui.Card();
        card.Dock = DockStyle.Top;
        card.Margin = new Padding(0, 0, 0, 12);

        var projRow = new TableLayoutPanel { Dock = DockStyle.Top, AutoSize = true, ColumnCount = 3, BackColor = Color.Transparent, Margin = new Padding(0) };
        projRow.ColumnStyles.Add(new ColumnStyle(SizeType.AutoSize));
        projRow.ColumnStyles.Add(new ColumnStyle(SizeType.Percent, 100));
        projRow.ColumnStyles.Add(new ColumnStyle(SizeType.AutoSize));
        var projLabel = Ui.Label("Robot project");
        projLabel.Margin = new Padding(0, 7, 12, 0);
        projectBox = Ui.TextBox();
        projectBox.Dock = DockStyle.Fill;
        projectBox.Margin = new Padding(0, 3, 8, 3);
        browseBtn = Ui.Secondary("Browse\u2026");
        browseBtn.Margin = new Padding(0, 0, 0, 0);
        browseBtn.Padding = new Padding(14, 3, 14, 3);
        browseBtn.Click += delegate { BrowseProject(); };
        projRow.Controls.Add(projLabel, 0, 0);
        projRow.Controls.Add(projectBox, 1, 0);
        projRow.Controls.Add(browseBtn, 2, 0);
        card.Controls.Add(projRow, 0, 0);

        // Three equal columns, so the buttons share the width at any window size
        // instead of wrapping into a ragged second row.
        var btnRow = new TableLayoutPanel { Dock = DockStyle.Top, AutoSize = true, ColumnCount = 3, BackColor = Color.Transparent, Margin = new Padding(0, 12, 0, 0), Height = 62 };
        btnRow.ColumnStyles.Add(new ColumnStyle(SizeType.Percent, 33.34f));
        btnRow.ColumnStyles.Add(new ColumnStyle(SizeType.Percent, 33.33f));
        btnRow.ColumnStyles.Add(new ColumnStyle(SizeType.Percent, 33.33f));
        btnRow.RowStyles.Add(new RowStyle(SizeType.Absolute, 62));
        runBtn   = BigButton("Run robot code", "build, run on the hardware, Enable in your browser", Ui.Green, Ui.GreenDark);
        tunerBtn = BigButton("Tuner X only", "no robot code - the bus is ARMED for Tuner X", Ui.Amber, Ui.AmberDark);
        smokeBtn = BigButton("Verify the rig", "no driver station, no motion - checks bus and wiring", Ui.Slate, Ui.SlateDark);
        runBtn.Click   += delegate { StartSession("run"); };
        tunerBtn.Click += delegate { StartSession("tuner"); };
        smokeBtn.Click += delegate { StartSession("smoke"); };
        runBtn.Margin = new Padding(0, 0, 6, 0);
        tunerBtn.Margin = new Padding(6, 0, 6, 0);
        smokeBtn.Margin = new Padding(6, 0, 0, 0);
        btnRow.Controls.Add(runBtn, 0, 0); btnRow.Controls.Add(tunerBtn, 1, 0); btnRow.Controls.Add(smokeBtn, 2, 0);
        card.Controls.Add(btnRow, 0, 1);

        // Two non-wrapping rows rather than one wrapping FlowLayoutPanel: a
        // wrapping flow inside an AutoSize table reports a preferred height far
        // larger than it draws, and the card grew to fill the window with white.
        advToggle = Ui.Check("Advanced options", false);
        advToggle.ForeColor = Ui.InkSoft;
        advToggle.Font = Ui.Small;
        advToggle.Margin = new Padding(0, 10, 0, 0);
        advPanel = new FlowLayoutPanel { AutoSize = true, WrapContents = false, Visible = false, BackColor = Color.Transparent, Margin = new Padding(0, 4, 0, 0) };
        var advRow2 = new FlowLayoutPanel { AutoSize = true, WrapContents = false, Visible = false, BackColor = Color.Transparent, Margin = new Padding(0, 2, 0, 0) };
        var busLabel = Ui.Label("Bus name"); busLabel.Margin = new Padding(0, 7, 6, 0);
        busBox = Ui.TextBox(); busBox.Width = 110; busBox.Text = "auto"; busBox.Margin = new Padding(0, 3, 18, 3);
        mismatchChk  = Ui.Check("Allow bus mismatch", false);                 mismatchChk.Margin  = new Padding(0, 6, 18, 0);
        skipBuildChk = Ui.Check("Skip the build (relaunch last jar)", false); skipBuildChk.Margin = new Padding(0, 6, 18, 0);
        refreshChk   = Ui.Check("Re-extract Linux natives (slow)", false);    refreshChk.Margin   = new Padding(0, 6, 18, 0);
        var armLabel = Ui.Label("Tuner X armed for"); armLabel.Margin = new Padding(0, 7, 6, 0);
        armBox = new NumericUpDown { Minimum = 0, Maximum = 1440, Value = 30, Width = 62, Margin = new Padding(0, 3, 6, 3), Font = Ui.Body, BorderStyle = BorderStyle.FixedSingle };
        var armUnit = Ui.Hint("min (0 = no limit)"); armUnit.Margin = new Padding(0, 8, 0, 0);
        advPanel.Controls.AddRange(new Control[] { busLabel, busBox, mismatchChk, skipBuildChk, refreshChk });
        advRow2.Controls.AddRange(new Control[] { armLabel, armBox, armUnit });
        advToggle.CheckedChanged += delegate { advPanel.Visible = advRow2.Visible = advToggle.Checked; };
        advPanel.EnabledChanged += delegate { advRow2.Enabled = advPanel.Enabled; };
        card.Controls.Add(advToggle, 0, 2);
        card.Controls.Add(advPanel, 0, 3);
        card.Controls.Add(advRow2, 0, 4);
        root.Controls.Add(card, 0, 0);

        // ---- warning banner
        warnLabel = new Label { Dock = DockStyle.Top, AutoSize = true, Visible = false, ForeColor = Ui.LogWarn, Font = Ui.Body, Margin = new Padding(2, 0, 0, 10), MaximumSize = new Size(880, 0) };
        root.Controls.Add(warnLabel, 0, 1);

        // ---- log card
        var logCard = Ui.Card();
        logCard.AutoSize = false;
        logCard.Dock = DockStyle.Fill;
        logCard.Padding = new Padding(10, 8, 4, 4);
        logCard.Margin = new Padding(0);
        logCard.RowStyles.Add(new RowStyle(SizeType.Percent, 100));
        log = Ui.LogBox();
        log.Dock = DockStyle.Fill;
        // Inside a plain Panel, not straight in the table cell. A RichTextBox
        // reports its longest line as its preferred width, and a table never
        // shrinks a cell below that - so one long Gradle line would have pushed
        // the cards off the right of the window. A Panel's preferred size is its
        // own, and the text box scrolls inside it as it should.
        var logHost = new Panel { Dock = DockStyle.Fill, Margin = new Padding(0), BackColor = Ui.CardBack };
        logHost.Controls.Add(log);
        logCard.Controls.Add(logHost, 0, 0);
        root.Controls.Add(logCard, 0, 2);

        // ---- status row
        var statusRow = new TableLayoutPanel { Dock = DockStyle.Top, AutoSize = true, ColumnCount = 4, BackColor = Color.Transparent, Margin = new Padding(0, 12, 0, 0) };
        statusRow.ColumnStyles.Add(new ColumnStyle(SizeType.AutoSize));
        statusRow.ColumnStyles.Add(new ColumnStyle(SizeType.Percent, 100));
        statusRow.ColumnStyles.Add(new ColumnStyle(SizeType.AutoSize));
        statusRow.ColumnStyles.Add(new ColumnStyle(SizeType.AutoSize));
        statusDot = new Panel { Size = new Size(10, 10), BackColor = Ui.InkSoft, Margin = new Padding(2, 13, 8, 0) };
        Ui.Round(statusDot, 5);
        statusLabel = new Label { Text = "Ready.", AutoSize = true, Anchor = AnchorStyles.Left, Margin = new Padding(0, 9, 8, 0), Font = Ui.BodyBold, ForeColor = Ui.Ink };
        dsBtn = Ui.Secondary("Open driver station");
        dsBtn.Enabled = false; dsBtn.Margin = new Padding(0, 0, 8, 0);
        dsBtn.Click += delegate { OpenDriverStation(); };
        stopBtn = Ui.Button("Stop", Ui.Red, Ui.RedDark, Color.White);
        stopBtn.Enabled = false; stopBtn.Margin = new Padding(0);
        stopBtn.Padding = new Padding(28, 5, 28, 5);
        stopBtn.Click += delegate { StopSession(); };
        statusRow.Controls.Add(statusDot, 0, 0);
        statusRow.Controls.Add(statusLabel, 1, 0);
        statusRow.Controls.Add(dsBtn, 2, 0);
        statusRow.Controls.Add(stopBtn, 3, 0);
        root.Controls.Add(statusRow, 0, 3);

        Controls.Add(root);
        Controls.Add(band);
        root.BringToFront();
    }

    private static Button BigButton(string title, string subtitle, Color back, Color hover)
    {
        var b = new TwoLineButton(title, subtitle, back, hover);
        b.Dock = DockStyle.Fill;
        return b;
    }

    // -------------------------------------------------------------- menus ----

    private ContextMenuStrip GuestMenu()
    {
        var m = Ui.Menu();
        m.Items.Add("Status", null, delegate { RunTool("Guest status", @"vm\start-vm.ps1", new[] { "-Status" }); });
        m.Items.Add("Shut down the guest", null, delegate
        {
            if (MessageBox.Show(this,
                "Shut the Linux guest down?\n\nIt keeps running between sessions on purpose - booting it again costs about a minute. " +
                "Nothing it has cached is lost. Shut it down when you are finished for the day, or if the bench says the CAN path is stuck.",
                "Shut down the guest", MessageBoxButtons.OKCancel, MessageBoxIcon.Question) == DialogResult.OK)
                RunTool("Shutting down the guest", @"vm\start-vm.ps1", new[] { "-Stop" });
        });
        m.Items.Add(new ToolStripSeparator());
        m.Items.Add("Reset the guest disk\u2026", null, delegate
        {
            if (MessageBox.Show(this,
                "Throw the guest's disk away and start from the published image?\n\n" +
                "This deletes everything the guest has cached, including your project's extracted Linux libraries. " +
                "The next run will spend about TWELVE MINUTES extracting them again.\n\n" +
                "Only do this if the guest is genuinely broken.",
                "Reset the guest disk", MessageBoxButtons.OKCancel, MessageBoxIcon.Warning, MessageBoxDefaultButton.Button2) == DialogResult.OK)
                RunTool("Resetting the guest disk", @"vm\start-vm.ps1", new[] { "-Reset", "-NoWait" });
        });
        return m;
    }

    private ContextMenuStrip ToolsMenu()
    {
        var m = Ui.Menu();
        m.Items.Add("Add the CAN commands to VS Code\u2026", null, delegate { InstallVsCode(null); });
        m.Items.Add("Put a shortcut on the desktop", null, delegate
        {
            try
            {
                Bench.CreateShortcut(Bench.DesktopShortcutPath(), Application.ExecutablePath, benchDir,
                                     "Run robot code against real CTRE hardware over a CANable");
                Log("[ok]   shortcut written to " + Bench.DesktopShortcutPath() + "\r\n", Ui.LogOk);
            }
            catch (Exception ex) { Log("[FAIL] could not write the shortcut: " + ex.Message + "\r\n", Ui.LogFail); }
        });
        m.Items.Add(new ToolStripSeparator());
        m.Items.Add("Open the driver station page", null, delegate { OpenDriverStation(); });
        m.Items.Add("Open the bench folder", null, delegate { try { Process.Start("explorer.exe", Bench.Quote(benchDir)); } catch { } });
        m.Items.Add("Clear the log", null, delegate { log.Clear(); lineStart = 0; lineBuf.Length = 0; });
        return m;
    }

    private ContextMenuStrip HelpMenu()
    {
        var m = Ui.Menu();
        m.Items.Add("Setup guide (SETUP.md)", null, delegate { try { Process.Start(Bench.SetupGuideUrl); } catch { } });
        m.Items.Add("Tuner X: connect to 127.0.0.1", null, delegate
        {
            MessageBox.Show(this,
                "While the bench is running, point Phoenix Tuner X at 127.0.0.1.\n\n" +
                "Phoenix's diagnostics server comes up on port 1250 in every mode. 'Tuner X only' is the mode where the bench " +
                "holds the enable itself, so Tuner X's Control tab can drive a device with no Enable button anywhere.",
                "Tuner X", MessageBoxButtons.OK, MessageBoxIcon.Information);
        });
        m.Items.Add(new ToolStripSeparator());
        m.Items.Add("About CANable Bench", null, delegate
        {
            MessageBox.Show(this,
                "CANable Bench " + BenchApp.Version + "\nbuilt from " + BenchApp.Commit + "\n\n" +
                "Runs a WPILib robot project against real CTRE hardware over a CANable adapter, inside a Linux guest under QEMU. " +
                "No WSL, no Hyper-V, no administrator.\n\nMIT licence.",
                "About CANable Bench", MessageBoxButtons.OK, MessageBoxIcon.Information);
        });
        return m;
    }

    // ------------------------------------------------------------ actions ---

    private void BrowseProject()
    {
        using (var dlg = new OpenFileDialog())
        {
            dlg.Title = "Select your robot project's build.gradle";
            dlg.Filter = "WPILib robot project (build.gradle)|build.gradle";
            dlg.CheckFileExists = true;
            string start = projectBox.Text;
            if (string.IsNullOrEmpty(start) || !Directory.Exists(start))
                start = Environment.GetFolderPath(Environment.SpecialFolder.UserProfile);
            dlg.InitialDirectory = start;
            if (dlg.ShowDialog(this) == DialogResult.OK)
            {
                projectBox.Text = Path.GetDirectoryName(dlg.FileName);
                SaveSettings();
            }
        }
    }

    private void StartSession(string mode)
    {
        if (run != null) return;
        string project = projectBox.Text.Trim();
        if (string.IsNullOrEmpty(project))
        {
            MessageBox.Show(this, "Choose your robot project first - the folder with build.gradle in it.", "No project", MessageBoxButtons.OK, MessageBoxIcon.Information);
            BrowseProject();
            return;
        }
        if (!Bench.IsWpilibProject(project))
        {
            MessageBox.Show(this, "That is not a WPILib robot project - there is no build.gradle, gradlew.bat and vendordeps in:\n\n" + project +
                            "\n\nChoose the project folder itself, not its parent.", "Not a robot project", MessageBoxButtons.OK, MessageBoxIcon.Warning);
            return;
        }
        int arm = (int)armBox.Value;
        if (mode == "tuner")
        {
            string when = arm == 0 ? "It stays armed until you press Stop. Nothing will time out." : "It disarms itself after " + arm + " minutes, or when you press Stop.";
            if (MessageBox.Show(this,
                "Tuner X only: the bus will be ARMED with no robot code watching it.\n\n" +
                "Nothing you wrote runs in this mode. The bench holds Phoenix's enable itself, so Tuner X's Control tab can drive a device " +
                "with no Enable to press. Unload the mechanism before you touch a slider.\n\n" + when + "\n\nArm the bus?",
                "Arm the bus for Tuner X", MessageBoxButtons.OKCancel, MessageBoxIcon.Warning, MessageBoxDefaultButton.Button2) != DialogResult.OK)
                return;
        }
        SaveSettings();

        var args = new List<string> { "-Project", project };
        if (mode == "tuner") { args.Add("-TunerOnly"); args.Add("-ArmMinutes"); args.Add(arm.ToString()); }
        if (mode == "smoke") args.Add("-SmokeTest");
        string bus = busBox.Text.Trim();
        if (bus.Length > 0 && !string.Equals(bus, "auto", StringComparison.OrdinalIgnoreCase)) { args.Add("-BusName"); args.Add(bus); }
        if (mismatchChk.Checked) args.Add("-AllowBusMismatch");
        if (skipBuildChk.Checked && mode != "tuner") args.Add("-SkipBuild");
        if (refreshChk.Checked) args.Add("-RefreshNatives");

        string title = mode == "tuner" ? "Tuner X only" : (mode == "smoke" ? "Verifying the rig" : "Running robot code");
        dsUrl = null;
        dsBtn.Enabled = false;
        Launch("session", title, "run-bench.ps1", args);
        SetStatus(title + "\u2026", Ui.Accent);
    }

    private void RunTool(string title, string script, string[] args)
    {
        if (run != null) return;
        Launch("tool", title, script, args);
        SetStatus(title + "\u2026", Ui.Accent);
    }

    private void Launch(string kind, string title, string script, IEnumerable<string> args)
    {
        Log("\r\n== " + title + "   " + DateTime.Now.ToString("HH:mm:ss") + "\r\n", Ui.LogHead);
        try
        {
            run = new ScriptRun(benchDir, script, args);
            runKind = kind;
            stopping = false;
            run.Output += text => BeginInvoke(new Action<string>(AppendOutput), text);
            run.Exited += code => BeginInvoke(new Action<int>(OnRunExited), code);
            run.Start();
        }
        catch (Exception ex)
        {
            run = null;
            Log("[FAIL] could not start PowerShell: " + ex.Message + "\r\n", Ui.LogFail);
            SetStatus("Could not start.", Ui.Red);
            return;
        }
        SetBusy(true);
    }

    private void OnRunExited(int code)
    {
        run = null;
        SetBusy(false);
        bool wasSession = runKind == "session";
        if (stopping)
        {
            Log("   stopped.\r\n", null);
            SetStatus("Stopped.", Ui.InkSoft);
        }
        else if (code == 0)
        {
            SetStatus(wasSession ? "Finished." : "Done.", Ui.Green);
        }
        else
        {
            SetStatus("Stopped with an error - the red line in the log says why.", Ui.Red);
        }
        dsBtn.Enabled = false;
        dsUrl = null;
    }

    private void StopSession()
    {
        var current = run;
        if (current == null || stopping) return;
        stopping = true;
        stopBtn.Enabled = false;
        SetStatus("Stopping\u2026", Ui.Amber);
        Log("\r\n   stopping - asking the guest to end the session so the robot shuts down cleanly\r\n", null);
        int port = Bench.BenchdPort(benchDir);
        bool isSession = runKind == "session";
        var t = new Thread(() =>
        {
            // 1. The clean stop: what Ctrl-C's `finally` did. benchd signals the
            //    whole process group, the JVM runs its shutdown hooks and Phoenix
            //    commands neutral. The script sees the session end and exits.
            if (isSession)
            {
                try
                {
                    var req = (HttpWebRequest)WebRequest.Create("http://127.0.0.1:" + port + "/stop");
                    req.Method = "POST"; req.ContentLength = 0; req.Timeout = 10000;
                    using (req.GetResponse()) { }
                }
                catch { }
            }
            // 2. Give it a moment to finish on its own.
            for (int i = 0; i < 40 && !current.HasExited; i++) Thread.Sleep(250);
            // 3. Still here means it was somewhere with no session to end - the
            //    Windows build, or waiting for the guest to boot. Kill the script
            //    and its helpers, but never the guest or the relay.
            if (!current.HasExited)
            {
                BeginInvoke(new Action(() => Log("   the script did not finish on its own - stopping it\r\n", Ui.LogWarn)));
                current.Kill();
            }
        });
        t.IsBackground = true;
        t.Start();
    }

    private void OpenDriverStation()
    {
        string url = dsUrl ?? "http://127.0.0.1:5809/";
        try { Process.Start(url); } catch { }
    }

    // ------------------------------------------------------------- vs code ---

    private void InstallVsCode(string wpilibRoot)
    {
        if (run != null) return;
        if (Bench.IsVsCodeRunning())
        {
            var r = MessageBox.Show(this,
                "VS Code is open. Close it completely, then press Retry.\n\n" +
                "VS Code owns its extension list and rewrites it from memory, so the commands cannot be added underneath a running editor.",
                "Close VS Code first", MessageBoxButtons.RetryCancel, MessageBoxIcon.Information);
            if (r == DialogResult.Retry) InstallVsCode(wpilibRoot);
            return;
        }
        string root = wpilibRoot ?? Bench.DefaultWpilibRoot;
        if (Bench.WpilibYearsWithVsCode(root).Count == 0)
        {
            var r = MessageBox.Show(this,
                "No WPILib VS Code found under " + root + ".\n\nWPILib normally installs to C:\\Users\\Public\\wpilib\\<year>. " +
                "If yours is somewhere else, press OK and choose the folder that holds the <year> folders.",
                "WPILib not found", MessageBoxButtons.OKCancel, MessageBoxIcon.Information);
            if (r != DialogResult.OK) return;
            using (var dlg = new FolderBrowserDialog())
            {
                dlg.Description = "Choose the WPILib folder (the one holding the year folders, e.g. 2027)";
                dlg.ShowNewFolderButton = false;
                if (dlg.ShowDialog(this) != DialogResult.OK) return;
                root = dlg.SelectedPath;
            }
            if (Bench.WpilibYearsWithVsCode(root).Count == 0)
            {
                MessageBox.Show(this, "There is no <year>\\vscode\\data\\extensions under " + root + " either. Is WPILib installed?", "WPILib not found", MessageBoxButtons.OK, MessageBoxIcon.Warning);
                return;
            }
        }
        var args = new List<string>();
        if (!string.Equals(root, Bench.DefaultWpilibRoot, StringComparison.OrdinalIgnoreCase)) { args.Add("-WpilibRoot"); args.Add(root); }
        RunTool("Adding the CAN commands to WPILib's VS Code (" + string.Join(", ", Bench.WpilibYearsWithVsCode(root).ToArray()) + ")",
                "install-vscode.ps1", args.ToArray());
    }

    // ------------------------------------------------------------- output ----

    private void AppendOutput(string text)
    {
        text = text.Replace("\r", "");
        int from = 0;
        while (true)
        {
            int nl = text.IndexOf('\n', from);
            if (nl < 0)
            {
                string tail = text.Substring(from);
                lineBuf.Append(tail);
                AppendRaw(tail);
                break;
            }
            string piece = text.Substring(from, nl - from);
            lineBuf.Append(piece);
            AppendRaw(piece + "\r\n");
            string line = lineBuf.ToString();
            lineBuf.Length = 0;
            ColourLine(line);
            Notice(line);
            lineStart = log.TextLength;
            from = nl + 1;
        }
    }

    private void AppendRaw(string s)
    {
        if (s.Length == 0) return;
        log.SelectionStart = log.TextLength;
        log.SelectionLength = 0;
        log.SelectionColor = log.ForeColor;
        log.AppendText(s);
        log.SelectionStart = log.TextLength;
        log.ScrollToCaret();
    }

    private void ColourLine(string line)
    {
        Color? c = null;
        if (line.Contains("[FAIL]") || line.Contains(" FAIL -")) c = Ui.LogFail;
        else if (line.Contains("[warn]")) c = Ui.LogWarn;
        else if (line.Contains("[ok]") || line.Contains("PASS -")) c = Ui.LogOk;
        else if (line.StartsWith("== ")) c = Ui.LogHead;
        if (c == null) return;
        int len = log.TextLength - lineStart;
        if (len <= 0) return;
        log.Select(lineStart, len);
        log.SelectionColor = c.Value;
        log.Select(log.TextLength, 0);
    }

    private void Log(string text, Color? colour)
    {
        lineStart = log.TextLength;
        log.SelectionStart = log.TextLength;
        log.SelectionColor = colour ?? log.ForeColor;
        log.AppendText(text);
        log.SelectionColor = log.ForeColor;
        log.ScrollToCaret();
        lineStart = log.TextLength;
    }

    /// <summary>
    /// Turn the script's section headers into a status line a student can read
    /// without reading the log. Nothing here changes behaviour; a header the
    /// script has not got is simply not shown.
    /// </summary>
    private void Notice(string line)
    {
        if (runKind != "session") return;
        string t = line.Trim();
        if (t.StartsWith("== bench guest")) SetStatus("Starting the Linux guest (about a minute if it is not already up)\u2026", Ui.Accent);
        else if (t.StartsWith("== bringing up")) SetStatus("Bringing up the CAN bus\u2026", Ui.Accent);
        else if (t.StartsWith("== building on Windows")) SetStatus("Building your robot code on Windows\u2026", Ui.Accent);
        else if (t.StartsWith("== staging")) SetStatus("Staging your build in the guest\u2026", Ui.Accent);
        else if (t.Contains("not in the guest yet")) SetStatus("First run on this project: extracting its Linux libraries. About 12 minutes; later runs skip this.", Ui.Amber);
        else if (t.StartsWith("== smoke test")) SetStatus("Verifying the rig - nothing can move\u2026", Ui.Accent);
        else if (t.StartsWith("== launching robot")) SetStatus("Robot starting. Enable and the OpMode list open in your browser shortly.", Ui.Green);
        else if (t.StartsWith("== starting the Tuner X server")) SetStatus("Bus ARMED for Tuner X. Connect Tuner X to 127.0.0.1.", Ui.Amber);
        else if (t.Contains("PASS - Phoenix connected")) SetStatus("PASS - the rig is good.", Ui.Green);
        else if (t.Contains("[FAIL]")) SetStatus("Failed: " + Regex.Replace(t, @"^.*\[FAIL\]\s*", ""), Ui.Red);

        var m = Regex.Match(t, @"(http://127\.0\.0\.1:\d+/)");
        if (m.Success && t.Contains("browser"))
        {
            dsUrl = m.Groups[1].Value;
            dsBtn.Enabled = true;
        }
    }

    // ------------------------------------------------------------- helpers ---

    private void SetStatus(string s, Color dot)
    {
        statusLabel.Text = s;
        statusDot.BackColor = dot;
    }

    private void SetBusy(bool busy)
    {
        runBtn.Enabled = tunerBtn.Enabled = smokeBtn.Enabled = !busy;
        browseBtn.Enabled = projectBox.Enabled = !busy;
        advPanel.Enabled = !busy;
        guestBtn.Enabled = toolsBtn.Enabled = !busy;
        stopBtn.Enabled = busy;
    }

    private void SaveSettings()
    {
        settings["project"] = projectBox.Text.Trim();
        settings["bus"] = busBox.Text.Trim();
        settings["armMinutes"] = ((int)armBox.Value).ToString();
        settings["advanced"] = advToggle.Checked ? "1" : "0";
        try { Bench.WriteSettings(benchDir, settings); } catch { }
    }

    private void OnClosing(object sender, FormClosingEventArgs e)
    {
        SaveSettings();
        if (run == null) return;
        if (runKind == "session")
        {
            var r = MessageBox.Show(this,
                "The bench is still running. Stop it and close?\n\nThe robot is stopped cleanly first. The Linux guest keeps running in the background, as it always does.",
                "Stop and close?", MessageBoxButtons.OKCancel, MessageBoxIcon.Question);
            if (r != DialogResult.OK) { e.Cancel = true; return; }
        }
        var current = run;
        StopSession();
        for (int i = 0; i < 60 && !current.HasExited; i++) { Application.DoEvents(); Thread.Sleep(100); }
        if (!current.HasExited) current.Kill();
    }
}
