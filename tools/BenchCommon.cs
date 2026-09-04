// Shared between the two executables this project ships: the installer
// (BenchInstaller.cs) and the student-facing app (BenchApp.cs). Both are
// compiled by tools/build-release.ps1 with the C# compiler inside Windows, so
// everything here has to be C# 5 against .NET Framework 4 - no string
// interpolation, no ?., no nameof.
//
// Nothing here needs an administrator. Shortcuts go into the user's own Desktop
// and Start Menu folders, settings live beside the bench, and PowerShell is the
// one already on every Windows 10 and 11 machine.

using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.IO;
using System.Reflection;
using System.Runtime.InteropServices;
using System.Text;
using System.Drawing;
using System.Drawing.Drawing2D;
using System.Windows.Forms;

internal static class Bench
{
    // The app's file name on disk is stable and space-free so every command line
    // that names it is easy to quote. The name a student sees is the shortcut's.
    public const string AppExeName   = "canable-bench.exe";
    public const string ShortcutName = "CANable Bench";
    public const string DefaultWpilibRoot = @"C:\Users\Public\wpilib";
    public const string SetupGuideUrl = "https://github.com/JosephTLockwood/canable-bench/blob/main/SETUP.md";

    // ------------------------------------------------------------ settings ---

    // One key=value per line, beside the bench. Not JSON on purpose: .NET
    // Framework has no JSON library that is not System.Web, and a file a teacher
    // can read and fix in Notepad is worth more than a schema. It is not in the
    // payload, so an upgrade run over an existing install leaves it alone.
    public static string SettingsPath(string benchDir)
    {
        return Path.Combine(benchDir, "bench.settings");
    }

    public static Dictionary<string, string> ReadSettings(string benchDir)
    {
        var map = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase);
        string path = SettingsPath(benchDir);
        if (!File.Exists(path)) return map;
        try
        {
            foreach (string raw in File.ReadAllLines(path, Encoding.UTF8))
            {
                string line = raw.Trim();
                if (line.Length == 0 || line.StartsWith("#")) continue;
                int eq = line.IndexOf('=');
                if (eq <= 0) continue;
                map[line.Substring(0, eq).Trim()] = line.Substring(eq + 1).Trim();
            }
        }
        catch { }
        return map;
    }

    public static void WriteSettings(string benchDir, Dictionary<string, string> map)
    {
        var sb = new StringBuilder();
        sb.AppendLine("# CANable Bench settings. Written by the app; safe to edit or delete.");
        foreach (var kv in map)
        {
            if (string.IsNullOrEmpty(kv.Value)) continue;
            sb.Append(kv.Key).Append('=').AppendLine(kv.Value);
        }
        File.WriteAllText(SettingsPath(benchDir), sb.ToString(), new UTF8Encoding(false));
    }

    // ------------------------------------------------------------- project ---

    public static bool IsWpilibProject(string dir)
    {
        if (string.IsNullOrEmpty(dir)) return false;
        return File.Exists(Path.Combine(dir, "build.gradle"))
            && File.Exists(Path.Combine(dir, "gradlew.bat"))
            && Directory.Exists(Path.Combine(dir, "vendordeps"));
    }

    // ------------------------------------------------------------- wpilib ----

    /// <summary>
    /// The extension folders of every WPILib VS Code under a root, so the caller
    /// can say "found WPILib 2027" rather than "found a folder".
    /// </summary>
    public static List<string> WpilibYearsWithVsCode(string root)
    {
        var years = new List<string>();
        try
        {
            if (!Directory.Exists(root)) return years;
            foreach (string year in Directory.GetDirectories(root))
            {
                if (Directory.Exists(Path.Combine(year, @"vscode\data\extensions")))
                    years.Add(Path.GetFileName(year));
            }
        }
        catch { }
        years.Sort(StringComparer.OrdinalIgnoreCase);
        return years;
    }

    public static bool IsVsCodeRunning()
    {
        try { return Process.GetProcessesByName("Code").Length > 0; }
        catch { return false; }
    }

    // ---------------------------------------------------------- powershell ---

    public static string PowerShellExe()
    {
        string windir = Environment.GetEnvironmentVariable("WINDIR");
        if (string.IsNullOrEmpty(windir)) windir = @"C:\Windows";
        string exe = Path.Combine(windir, @"System32\WindowsPowerShell\v1.0\powershell.exe");
        return File.Exists(exe) ? exe : "powershell.exe";
    }

    /// <summary>
    /// A hidden PowerShell running one of the bench's scripts, with its output
    /// redirected to whoever is asking. -ExecutionPolicy Bypass is what a
    /// double-clicked run-bench.cmd used to pass, and for the same reason: the
    /// default policy refuses unsigned .ps1 files, and these are unsigned.
    /// </summary>
    public static ProcessStartInfo ScriptStartInfo(string script, IEnumerable<string> args, string workDir)
    {
        var sb = new StringBuilder("-NoProfile -NonInteractive -ExecutionPolicy Bypass -File ");
        sb.Append(Quote(script));
        foreach (string a in args) sb.Append(' ').Append(Quote(a));
        var psi = new ProcessStartInfo(PowerShellExe(), sb.ToString());
        psi.UseShellExecute = false;
        psi.CreateNoWindow = true;
        psi.RedirectStandardOutput = true;
        psi.RedirectStandardError = true;
        psi.RedirectStandardInput = false;
        // PowerShell writes redirected output in the OEM code page; read it the
        // same way or every box-drawing or accented character comes out mangled.
        Encoding oem = Encoding.Default;
        try { oem = Encoding.GetEncoding(System.Globalization.CultureInfo.CurrentCulture.TextInfo.OEMCodePage); } catch { }
        psi.StandardOutputEncoding = oem;
        psi.StandardErrorEncoding = oem;
        if (!string.IsNullOrEmpty(workDir)) psi.WorkingDirectory = workDir;
        return psi;
    }

    /// <summary>
    /// Quote one argument for powershell.exe's command line. A PowerShell switch
    /// (-TunerOnly) or a plain number must NOT be quoted - a quoted "-TunerOnly"
    /// is passed to the script as a positional string, not a switch.
    /// </summary>
    public static string Quote(string a)
    {
        if (string.IsNullOrEmpty(a)) return "\"\"";
        bool plain = true;
        foreach (char c in a)
        {
            if (!(char.IsLetterOrDigit(c) || c == '-' || c == '_' || c == '.' || c == ':' || c == '\\' || c == '/'))
            { plain = false; break; }
        }
        if (plain) return a;
        // PowerShell -File argument quoting: double quotes, with embedded ones
        // doubled. A trailing backslash before the closing quote would escape it
        // under the C runtime's rules, so double that too.
        string s = a.Replace("\"", "\"\"");
        if (s.EndsWith("\\")) s += "\\";
        return "\"" + s + "\"";
    }

    // ----------------------------------------------------------- shortcuts ---

    public static string DesktopShortcutPath()
    {
        return Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.DesktopDirectory), ShortcutName + ".lnk");
    }

    public static string StartMenuShortcutPath()
    {
        return Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.Programs), ShortcutName + ".lnk");
    }

    /// <summary>
    /// Write a .lnk through the Windows Script Host shell object, late-bound so
    /// no interop assembly has to exist at compile time. Per-user folders only;
    /// nothing here touches the all-users Desktop, which would need elevation.
    /// </summary>
    public static void CreateShortcut(string lnkPath, string target, string workDir, string description)
    {
        Type shellType = Type.GetTypeFromProgID("WScript.Shell");
        if (shellType == null) throw new InvalidOperationException("Windows Script Host is not available, so no shortcut can be written.");
        object shell = Activator.CreateInstance(shellType);
        try
        {
            object lnk = shellType.InvokeMember("CreateShortcut", BindingFlags.InvokeMethod, null, shell, new object[] { lnkPath });
            Type lt = lnk.GetType();
            lt.InvokeMember("TargetPath", BindingFlags.SetProperty, null, lnk, new object[] { target });
            lt.InvokeMember("WorkingDirectory", BindingFlags.SetProperty, null, lnk, new object[] { workDir });
            lt.InvokeMember("Description", BindingFlags.SetProperty, null, lnk, new object[] { description });
            lt.InvokeMember("IconLocation", BindingFlags.SetProperty, null, lnk, new object[] { target + ",0" });
            lt.InvokeMember("Save", BindingFlags.InvokeMethod, null, lnk, null);
            Marshal.FinalReleaseComObject(lnk);
        }
        finally
        {
            Marshal.FinalReleaseComObject(shell);
        }
    }

    // ------------------------------------------------------------- console ---

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool AttachConsole(int pid);
    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern IntPtr GetStdHandle(int which);

    /// <summary>
    /// Both executables are windowed programs, so a plain double-click opens no
    /// console. For --version and --help, run from a terminal, borrow the parent's
    /// console - but only when nothing has redirected our output already. When
    /// build-release.ps1 pipes `--version | Out-String`, stdout is that pipe, and
    /// attaching a console on top of it would send the text to the screen instead
    /// of to the check that wanted it.
    /// </summary>
    public static void UseParentConsole()
    {
        IntPtr h = GetStdHandle(-11);
        if (h == IntPtr.Zero || h == new IntPtr(-1)) AttachConsole(-1);
    }

    // ------------------------------------------------------------- guest ----

    /// <summary>
    /// The port the guest daemon was started on, from the state file
    /// vm\start-vm.ps1 writes, or the default when there is none.
    /// </summary>
    public static int BenchdPort(string benchDir)
    {
        try
        {
            string state = Path.Combine(benchDir, @"vm\vm-state.json");
            if (File.Exists(state))
            {
                var m = System.Text.RegularExpressions.Regex.Match(File.ReadAllText(state), "\"benchd\"\\s*:\\s*(\\d+)");
                if (m.Success) return int.Parse(m.Groups[1].Value);
            }
        }
        catch { }
        return 5808;
    }

    public static bool GuestInstalled(string benchDir)
    {
        return File.Exists(Path.Combine(benchDir, @"vm\qemu\qemu-system-x86_64.exe"))
            && File.Exists(Path.Combine(benchDir, @"vm\bench.qcow2"));
    }
}

// ---------------------------------------------------------------------------
// A small flat look shared by both windows. WinForms defaults date from another
// century; these few helpers - one palette, flat rounded buttons, white cards on
// a light ground, a dark title band - are the whole of the styling, so the two
// executables look like one product without either carrying a UI framework.
// ---------------------------------------------------------------------------

internal static class Ui
{
    public static readonly Color Ground      = Color.FromArgb(243, 244, 246);
    public static readonly Color CardBack    = Color.White;
    public static readonly Color CardBorder  = Color.FromArgb(229, 231, 235);
    public static readonly Color Ink         = Color.FromArgb(17, 24, 39);
    public static readonly Color InkSoft     = Color.FromArgb(107, 114, 128);
    public static readonly Color BandBack    = Color.FromArgb(17, 24, 39);
    public static readonly Color BandText    = Color.FromArgb(243, 244, 246);
    public static readonly Color BandSoft    = Color.FromArgb(156, 163, 175);
    public static readonly Color Accent      = Color.FromArgb(37, 99, 235);
    public static readonly Color AccentDark  = Color.FromArgb(29, 78, 216);
    public static readonly Color Green       = Color.FromArgb(22, 163, 74);
    public static readonly Color GreenDark   = Color.FromArgb(21, 128, 61);
    public static readonly Color Amber       = Color.FromArgb(217, 119, 6);
    public static readonly Color AmberDark   = Color.FromArgb(180, 83, 9);
    public static readonly Color Slate       = Color.FromArgb(71, 85, 105);
    public static readonly Color SlateDark   = Color.FromArgb(51, 65, 85);
    public static readonly Color Red         = Color.FromArgb(220, 38, 38);
    public static readonly Color RedDark     = Color.FromArgb(185, 28, 28);
    public static readonly Color Neutral     = Color.FromArgb(229, 231, 235);
    public static readonly Color NeutralDark = Color.FromArgb(209, 213, 219);
    public static readonly Color Disabled    = Color.FromArgb(226, 232, 240);
    public static readonly Color DisabledInk = Color.FromArgb(148, 163, 184);

    public static readonly Color LogFail = Color.FromArgb(185, 28, 28);
    public static readonly Color LogWarn = Color.FromArgb(180, 83, 9);
    public static readonly Color LogOk   = Color.FromArgb(21, 128, 61);
    public static readonly Color LogHead = Color.FromArgb(29, 78, 216);

    public static Font Body     { get { return new Font("Segoe UI", 10f); } }
    public static Font BodyBold { get { return new Font("Segoe UI", 10f, FontStyle.Bold); } }
    public static Font Small    { get { return new Font("Segoe UI", 9f); } }
    public static Font Title    { get { return new Font("Segoe UI Semibold", 16f); } }
    public static Font Mono     { get { return new Font(MonoFace(), 9.5f); } }

    private static string MonoFace()
    {
        // Cascadia ships with Windows 11 and Windows Terminal; Consolas is on everything.
        using (var f = new Font("Cascadia Mono", 9.5f))
            return f.Name == "Cascadia Mono" ? "Cascadia Mono" : "Consolas";
    }

    [DllImport("user32.dll")]
    private static extern bool SetProcessDPIAware();

    /// <summary>Crisp text on a scaled display, instead of Windows stretching a 96-dpi bitmap.</summary>
    public static void PrepareApplication()
    {
        try { SetProcessDPIAware(); } catch { }
        Application.EnableVisualStyles();
        Application.SetCompatibleTextRenderingDefault(false);
    }

    public static void StyleForm(Form f)
    {
        f.BackColor = Ground;
        f.ForeColor = Ink;
        f.Font = Body;
        try { f.Icon = Icon.ExtractAssociatedIcon(Application.ExecutablePath); } catch { }
    }

    /// <summary>
    /// The dark band across the top: product name, one-line subtitle, and optional
    /// controls on the right. Sized by its own text so it survives any DPI.
    /// </summary>
    public static Panel Band(string title, string subtitle, Control rightSide)
    {
        var band = new TableLayoutPanel { Dock = DockStyle.Top, AutoSize = true, AutoSizeMode = AutoSizeMode.GrowAndShrink, ColumnCount = 2, BackColor = BandBack, Padding = new Padding(20, 12, 14, 12) };
        band.ColumnStyles.Add(new ColumnStyle(SizeType.Percent, 100));
        band.ColumnStyles.Add(new ColumnStyle(SizeType.AutoSize));
        var stack = new FlowLayoutPanel { FlowDirection = FlowDirection.TopDown, AutoSize = true, WrapContents = false, BackColor = Color.Transparent, Margin = new Padding(0) };
        stack.Controls.Add(new Label { Text = title, Font = Title, ForeColor = BandText, AutoSize = true, BackColor = Color.Transparent, Margin = new Padding(0) });
        stack.Controls.Add(new Label { Text = subtitle, Font = Small, ForeColor = BandSoft, AutoSize = true, BackColor = Color.Transparent, Margin = new Padding(2, 2, 0, 0) });
        band.Controls.Add(stack, 0, 0);
        if (rightSide != null)
        {
            rightSide.Anchor = AnchorStyles.Right | AnchorStyles.Top;
            rightSide.Margin = new Padding(0, 2, 0, 0);
            band.Controls.Add(rightSide, 1, 0);
        }
        return band;
    }

    /// <summary>
    /// A white panel with a hairline border, one column, rows added as controls
    /// are. Every "section" sits in one. A table rather than a Panel because a
    /// Panel's AutoSize does not follow docked children reliably, and a card that
    /// clips its own last row is worse than no card.
    /// </summary>
    public static TableLayoutPanel Card()
    {
        var p = new TableLayoutPanel { BackColor = CardBack, Padding = new Padding(16, 14, 16, 14), ColumnCount = 1, AutoSize = true, AutoSizeMode = AutoSizeMode.GrowAndShrink, GrowStyle = TableLayoutPanelGrowStyle.AddRows };
        p.ColumnStyles.Add(new ColumnStyle(SizeType.Percent, 100));
        p.Paint += (s, e) =>
        {
            using (var pen = new Pen(CardBorder))
                e.Graphics.DrawRectangle(pen, 0, 0, p.Width - 1, p.Height - 1);
        };
        return p;
    }

    /// <summary>A flat, rounded, filled button.</summary>
    public static Button Button(string text, Color back, Color hover, Color fore)
    {
        var b = new Button();
        b.Text = text;
        b.FlatStyle = FlatStyle.Flat;
        b.FlatAppearance.BorderSize = 0;
        b.FlatAppearance.MouseOverBackColor = hover;
        b.FlatAppearance.MouseDownBackColor = hover;
        b.BackColor = back;
        b.ForeColor = fore;
        b.Font = BodyBold;
        b.Cursor = Cursors.Hand;
        b.UseVisualStyleBackColor = false;
        b.AutoSize = true;
        b.AutoSizeMode = AutoSizeMode.GrowAndShrink;
        b.Padding = new Padding(14, 5, 14, 5);
        Round(b, 6);
        b.EnabledChanged += delegate
        {
            b.BackColor = b.Enabled ? back : Disabled;
            b.ForeColor = b.Enabled ? fore : DisabledInk;
        };
        return b;
    }

    public static Button Primary(string text)   { return Button(text, Accent, AccentDark, Color.White); }
    public static Button Secondary(string text) { return Button(text, Neutral, NeutralDark, Ink); }

    /// <summary>A flat text-only button for the band: "Guest", "Tools", "Help".</summary>
    public static Button BandButton(string text)
    {
        var b = new Button();
        b.Text = text;
        b.FlatStyle = FlatStyle.Flat;
        b.FlatAppearance.BorderSize = 0;
        b.FlatAppearance.MouseOverBackColor = Color.FromArgb(55, 65, 81);
        b.FlatAppearance.MouseDownBackColor = Color.FromArgb(75, 85, 99);
        b.BackColor = BandBack;
        b.ForeColor = BandText;
        b.Font = Body;
        b.Cursor = Cursors.Hand;
        b.AutoSize = true;
        b.Padding = new Padding(8, 4, 8, 4);
        b.UseVisualStyleBackColor = false;
        return b;
    }

    /// <summary>Clip a control to a rounded rectangle, and keep it clipped when it resizes.</summary>
    public static void Round(Control c, int radius)
    {
        Action apply = () =>
        {
            if (c.Width <= 0 || c.Height <= 0) return;
            var path = new GraphicsPath();
            int d = radius * 2;
            var r = new Rectangle(0, 0, c.Width, c.Height);
            path.AddArc(r.X, r.Y, d, d, 180, 90);
            path.AddArc(r.Right - d, r.Y, d, d, 270, 90);
            path.AddArc(r.Right - d, r.Bottom - d, d, d, 0, 90);
            path.AddArc(r.X, r.Bottom - d, d, d, 90, 90);
            path.CloseFigure();
            c.Region = new Region(path);
        };
        c.Resize += delegate { apply(); };
        apply();
    }

    public static TextBox TextBox()
    {
        return new TextBox { BorderStyle = BorderStyle.FixedSingle, Font = Body };
    }

    public static Label Label(string text)
    {
        return new Label { Text = text, AutoSize = true, ForeColor = Ink, Font = Body, BackColor = Color.Transparent };
    }

    public static Label Hint(string text)
    {
        return new Label { Text = text, AutoSize = true, ForeColor = InkSoft, Font = Small, BackColor = Color.Transparent };
    }

    public static CheckBox Check(string text, bool on)
    {
        return new CheckBox { Text = text, Checked = on, AutoSize = true, ForeColor = Ink, Font = Body, BackColor = Color.Transparent, Cursor = Cursors.Hand };
    }

    public static RichTextBox LogBox()
    {
        var box = new RichTextBox();
        box.ReadOnly = true;
        box.BackColor = CardBack;
        box.ForeColor = Ink;
        box.BorderStyle = BorderStyle.None;
        box.Font = Mono;
        box.WordWrap = false;
        box.ScrollBars = RichTextBoxScrollBars.Both;
        box.DetectUrls = true;
        box.HideSelection = false;
        box.LinkClicked += (s, e) => { try { Process.Start(e.LinkText); } catch { } };
        return box;
    }

    public static ContextMenuStrip Menu()
    {
        var m = new ContextMenuStrip();
        m.Font = Body;
        m.ShowImageMargin = false;
        m.Renderer = new ToolStripProfessionalRenderer(new FlatColors());
        return m;
    }

    private sealed class FlatColors : ProfessionalColorTable
    {
        public override Color MenuItemSelected            { get { return Neutral; } }
        public override Color MenuItemBorder              { get { return Neutral; } }
        public override Color MenuBorder                  { get { return CardBorder; } }
        public override Color ToolStripDropDownBackground { get { return CardBack; } }
        public override Color ImageMarginGradientBegin    { get { return CardBack; } }
        public override Color ImageMarginGradientMiddle   { get { return CardBack; } }
        public override Color ImageMarginGradientEnd      { get { return CardBack; } }
        public override Color SeparatorDark               { get { return CardBorder; } }
        public override Color SeparatorLight              { get { return CardBack; } }
    }
}

/// <summary>
/// A big flat button with a bold title and a smaller second line. Painted here
/// because a WinForms Button renders one font, and a call to action reads better
/// when the verb is bold and the explanation is not.
/// </summary>
internal sealed class TwoLineButton : Button
{
    private readonly string subtitle;
    private readonly Color back, hover;
    private bool over, down;

    public TwoLineButton(string title, string subtitle, Color back, Color hover)
    {
        this.subtitle = subtitle;
        this.back = back;
        this.hover = hover;
        Text = title;
        FlatStyle = FlatStyle.Flat;
        FlatAppearance.BorderSize = 0;
        BackColor = back;
        ForeColor = Color.White;
        Cursor = Cursors.Hand;
        SetStyle(ControlStyles.UserPaint | ControlStyles.AllPaintingInWmPaint | ControlStyles.OptimizedDoubleBuffer, true);
        Ui.Round(this, 6);
    }

    protected override void OnMouseEnter(EventArgs e) { over = true; Invalidate(); base.OnMouseEnter(e); }
    protected override void OnMouseLeave(EventArgs e) { over = false; down = false; Invalidate(); base.OnMouseLeave(e); }
    protected override void OnMouseDown(MouseEventArgs e) { down = true; Invalidate(); base.OnMouseDown(e); }
    protected override void OnMouseUp(MouseEventArgs e) { down = false; Invalidate(); base.OnMouseUp(e); }
    protected override void OnEnabledChanged(EventArgs e) { Invalidate(); base.OnEnabledChanged(e); }

    protected override void OnPaint(PaintEventArgs e)
    {
        Color bg = !Enabled ? Ui.Disabled : (down || over ? hover : back);
        e.Graphics.Clear(bg);
        using (Font tf = Ui.BodyBold)
        using (Font sf = Ui.Small)
        {
            var flags = TextFormatFlags.HorizontalCenter | TextFormatFlags.NoPrefix | TextFormatFlags.SingleLine | TextFormatFlags.EndEllipsis;
            Size ts = TextRenderer.MeasureText(e.Graphics, Text, tf);
            Size ss = TextRenderer.MeasureText(e.Graphics, subtitle, sf);
            int total = ts.Height + ss.Height + 1;
            int y = (Height - total) / 2;
            TextRenderer.DrawText(e.Graphics, Text, tf, new Rectangle(6, y, Width - 12, ts.Height), Color.White, flags);
            TextRenderer.DrawText(e.Graphics, subtitle, sf, new Rectangle(6, y + ts.Height + 1, Width - 12, ss.Height), Color.FromArgb(226, 232, 240), flags);
        }
        if (Focused && ShowFocusCues)
            ControlPaint.DrawFocusRectangle(e.Graphics, new Rectangle(4, 4, Width - 8, Height - 8), Color.White, bg);
    }
}
