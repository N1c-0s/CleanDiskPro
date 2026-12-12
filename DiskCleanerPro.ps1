#Requires -Version 5.1
<#
    DiskCleaner Pro 1.0 — nettoyeur de disque avancé pour Windows 10 / 11
    ---------------------------------------------------------------------
    - Interface graphique (WinForms), analyse et nettoyage en arrière-plan
    - Moteur de scan/suppression en C# compilé (rapide, ne suit jamais les jonctions)
    - Windows, Windows Update, Optimisation de distribution, vidages, journaux,
      navigateurs (Chrome, Edge, Brave, Vivaldi, Opera, Firefox), applications
      (Discord, Teams, Slack, VS Code, Spotify, Steam), caches GPU, caches dev,
      Windows.old, DISM (WinSxS), Corbeille
    - Recherche des gros fichiers
    - Nettoyage automatique planifié (paramètre -Auto)

    Utilisation : double-cliquer sur « Lancer DiskCleaner Pro.bat »
    Mode automatique (sans interface) : powershell -ExecutionPolicy Bypass -File DiskCleanerPro.ps1 -Auto
#>
param([switch]$Auto, [switch]$SelfTest)

$ErrorActionPreference = 'Continue'
$AppName    = 'DiskCleaner Pro'
$AppVersion = '1.2'

# ------------------------------------------------------------------ Chemin du programme (.ps1 ou .exe compilé)
$SelfPath = if ($PSCommandPath) { $PSCommandPath } else { [System.Diagnostics.Process]::GetCurrentProcess().MainModule.FileName }
$SelfDir  = Split-Path -Parent $SelfPath
$IsExe    = $SelfPath -like '*.exe'

# ------------------------------------------------------------------ Élévation
$IsAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole(
    [Security.Principal.WindowsBuiltInRole]::Administrator)

if (-not $IsAdmin -and -not $Auto -and -not $SelfTest) {
    try {
        if ($IsExe) {
            Start-Process -FilePath $SelfPath -Verb RunAs -ErrorAction Stop
        } else {
            Start-Process -FilePath 'powershell.exe' -Verb RunAs -WindowStyle Hidden -ErrorAction Stop -ArgumentList @(
                '-NoProfile', '-ExecutionPolicy', 'Bypass', '-WindowStyle', 'Hidden', '-File', "`"$SelfPath`"")
        }
        exit
    } catch {
        # UAC refusé : on continue en mode limité
    }
}

$LogDir  = Join-Path $env:LOCALAPPDATA 'DiskCleanerPro'
$null    = New-Item -ItemType Directory -Path $LogDir -Force -ErrorAction SilentlyContinue
$LogFile = Join-Path $LogDir 'journal.log'

# ------------------------------------------------------------------ Moteur C#
$CSharp = @'
using System;
using System.IO;
using System.Collections.Generic;
using System.Runtime.InteropServices;
using System.Threading;
using System.Text;
using System.Diagnostics;
using System.Drawing;
using System.Drawing.Text;
using System.Windows.Forms;

public class DCResult { public long Bytes; public long Files; public long Failed; }
public class DCLargeFile { public string Path; public long Size; public DateTime Modified; }
public class DCProcResult { public int ExitCode; public string Output; }
public class DCNode
{
    public string Name; public string Path; public long Size; public long Files;
    public bool IsFiles; public bool IsOther; public DCNode Parent;
    public List<DCNode> Children = new List<DCNode>();
}

public static class DCCore
{
    public static volatile bool Cancel;
    public static volatile string Current = "";
    public static long Processed;          // octets traités (progression)
    public static long Dirs;               // dossiers parcourus
    public static volatile int DismPercent; // progression DISM (0-100)

    public static void ResetCounters() { Interlocked.Exchange(ref Processed, 0); Interlocked.Exchange(ref Dirs, 0); DismPercent = 0; }
    public static long GetProcessed() { return Interlocked.Read(ref Processed); }
    public static long GetDirs() { return Interlocked.Read(ref Dirs); }

    public static DCResult Measure(string path, int minAgeHours)
    { DCResult r = new DCResult(); Walk(path, minAgeHours, false, false, r); return r; }

    public static DCResult Delete(string path, int minAgeHours, bool removeRoot)
    { DCResult r = new DCResult(); Walk(path, minAgeHours, true, removeRoot, r); return r; }

    static void Walk(string root, int minAgeHours, bool delete, bool removeRoot, DCResult r)
    {
        DateTime cutoff = minAgeHours > 0 ? DateTime.UtcNow.AddHours(-minAgeHours) : DateTime.MaxValue;

        if (File.Exists(root)) { DoFile(new FileInfo(root), cutoff, delete, r); return; }
        if (!Directory.Exists(root)) return;

        Stack<DirectoryInfo> stack = new Stack<DirectoryInfo>();
        List<DirectoryInfo> dirs = new List<DirectoryInfo>();
        stack.Push(new DirectoryInfo(root));

        while (stack.Count > 0)
        {
            if (Cancel) return;
            DirectoryInfo d = stack.Pop();
            dirs.Add(d);
            Current = d.FullName;
            Interlocked.Increment(ref Dirs);
            try
            {
                foreach (DirectoryInfo sub in d.EnumerateDirectories())
                {
                    if ((sub.Attributes & FileAttributes.ReparsePoint) != 0)
                    {
                        // Ne jamais suivre une jonction / un lien. En mode suppression
                        // complète (Windows.old) on retire uniquement le lien lui-même.
                        if (delete && removeRoot) { try { sub.Delete(false); } catch { } }
                        continue;
                    }
                    stack.Push(sub);
                }
            }
            catch { }
            try
            {
                foreach (FileInfo f in d.EnumerateFiles())
                {
                    if (Cancel) return;
                    DoFile(f, cutoff, delete, r);
                }
            }
            catch { }
        }

        if (delete)
        {
            int stop = removeRoot ? 0 : 1;
            for (int i = dirs.Count - 1; i >= stop; i--)
            {
                try
                {
                    DirectoryInfo di = dirs[i];
                    using (IEnumerator<FileSystemInfo> e = di.EnumerateFileSystemInfos().GetEnumerator())
                    { if (e.MoveNext()) continue; }
                    if ((di.Attributes & FileAttributes.ReadOnly) != 0) di.Attributes &= ~FileAttributes.ReadOnly;
                    di.Delete(false);
                }
                catch { }
            }
        }
    }

    static void DoFile(FileInfo fi, DateTime cutoff, bool delete, DCResult r)
    {
        try
        {
            if (cutoff != DateTime.MaxValue && fi.LastWriteTimeUtc > cutoff) return;
            long len = fi.Length;
            if (delete)
            {
                if ((fi.Attributes & FileAttributes.ReadOnly) != 0) fi.Attributes = FileAttributes.Normal;
                fi.Delete();
            }
            r.Bytes += len;
            r.Files++;
            Interlocked.Add(ref Processed, len);
        }
        catch { r.Failed++; }
    }

    public static List<DCLargeFile> FindLarge(string root, long minBytes, int max)
    {
        List<DCLargeFile> list = new List<DCLargeFile>();
        Stack<DirectoryInfo> stack = new Stack<DirectoryInfo>();
        stack.Push(new DirectoryInfo(root));
        while (stack.Count > 0)
        {
            if (Cancel) break;
            DirectoryInfo d = stack.Pop();
            Current = d.FullName;
            Interlocked.Increment(ref Dirs);
            try
            {
                foreach (DirectoryInfo sub in d.EnumerateDirectories())
                    if ((sub.Attributes & FileAttributes.ReparsePoint) == 0) stack.Push(sub);
            }
            catch { }
            try
            {
                foreach (FileInfo f in d.EnumerateFiles())
                {
                    try
                    {
                        Interlocked.Add(ref Processed, f.Length);
                        if (f.Length >= minBytes)
                        {
                            DCLargeFile lf = new DCLargeFile();
                            lf.Path = f.FullName; lf.Size = f.Length; lf.Modified = f.LastWriteTime;
                            list.Add(lf);
                        }
                    }
                    catch { }
                }
            }
            catch { }
        }
        list.Sort(delegate (DCLargeFile a, DCLargeFile b) { return b.Size.CompareTo(a.Size); });
        if (list.Count > max) list.RemoveRange(max, list.Count - max);
        return list;
    }

    // ---- Carte du disque : tailles cumulées de chaque dossier
    public static long MinKeep = 1048576;   // dossiers < 1 Mo regroupés dans « (autres) »

    public static DCNode BuildTree(string root)
    {
        DCNode result = null;
        // pile de 64 Mo : certaines arborescences (node_modules...) sont très profondes
        Thread t = new Thread(delegate () { result = BuildDir(new DirectoryInfo(root), null); }, 64 * 1024 * 1024);
        t.Start(); t.Join();
        return result;
    }

    static int BySizeDesc(DCNode a, DCNode b) { return b.Size.CompareTo(a.Size); }

    static DCNode BuildDir(DirectoryInfo d, DCNode parent)
    {
        DCNode node = new DCNode();
        node.Name = parent == null ? d.FullName : d.Name;
        node.Path = d.FullName; node.Parent = parent;
        Current = d.FullName;
        Interlocked.Increment(ref Dirs);
        if (Cancel) return node;

        long fs = 0, fc = 0;
        try
        {
            foreach (FileInfo f in d.EnumerateFiles())
            {
                try { long l = f.Length; fs += l; fc++; Interlocked.Add(ref Processed, l); } catch { }
            }
        }
        catch { }

        List<DCNode> subs = new List<DCNode>();
        try
        {
            foreach (DirectoryInfo sub in d.EnumerateDirectories())
            {
                if (Cancel) break;
                if ((sub.Attributes & FileAttributes.ReparsePoint) != 0) continue;
                DCNode c = BuildDir(sub, node);
                node.Size += c.Size; node.Files += c.Files;
                subs.Add(c);
            }
        }
        catch { }

        node.Size += fs; node.Files += fc;
        if (fs > 0)
        {
            DCNode fn = new DCNode();
            fn.Name = "[fichiers]"; fn.Path = d.FullName; fn.Size = fs; fn.Files = fc; fn.IsFiles = true; fn.Parent = node;
            subs.Add(fn);
        }
        subs.Sort(BySizeDesc);
        DCNode other = null;
        for (int i = 0; i < subs.Count; i++)
        {
            DCNode c = subs[i];
            if (c.Size <= 0) continue;
            if (i < 80 && c.Size >= MinKeep) node.Children.Add(c);
            else
            {
                if (other == null)
                {
                    other = new DCNode(); other.Name = "(autres)"; other.Path = d.FullName; other.IsOther = true; other.Parent = node;
                }
                other.Size += c.Size; other.Files += c.Files;
            }
        }
        if (other != null) { node.Children.Add(other); node.Children.Sort(BySizeDesc); }
        return node;
    }

    [StructLayout(LayoutKind.Sequential)]
    struct SHQUERYRBINFO { public int cbSize; public long i64Size; public long i64NumItems; }

    [DllImport("shell32.dll", CharSet = CharSet.Unicode)]
    static extern int SHQueryRecycleBin(string pszRootPath, ref SHQUERYRBINFO pSHQueryRBInfo);

    [DllImport("shell32.dll", CharSet = CharSet.Unicode)]
    static extern int SHEmptyRecycleBin(IntPtr hwnd, string pszRootPath, uint dwFlags);

    public static long[] QueryRecycleBin()
    {
        try
        {
            SHQUERYRBINFO info = new SHQUERYRBINFO();
            info.cbSize = Marshal.SizeOf(typeof(SHQUERYRBINFO));
            if (SHQueryRecycleBin(null, ref info) != 0) return new long[] { 0, 0 };
            return new long[] { info.i64Size, info.i64NumItems };
        }
        catch { return new long[] { 0, 0 }; }
    }

    public static bool EmptyRecycleBin()
    {
        try { return SHEmptyRecycleBin(IntPtr.Zero, null, 0x7) == 0; } catch { return false; }
    }

    // Lance dism.exe en lisant sa sortie caractère par caractère pour suivre le pourcentage.
    public static DCProcResult RunDism(string args)
    {
        DCProcResult res = new DCProcResult();
        DismPercent = 0;
        StringBuilder all = new StringBuilder();
        StringBuilder line = new StringBuilder();
        ProcessStartInfo psi = new ProcessStartInfo(
            Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.System), "dism.exe"), args);
        psi.UseShellExecute = false; psi.CreateNoWindow = true;
        psi.RedirectStandardOutput = true; psi.RedirectStandardError = true;
        try { psi.StandardOutputEncoding = Encoding.GetEncoding(System.Globalization.CultureInfo.CurrentCulture.TextInfo.OEMCodePage); } catch { }
        using (Process p = Process.Start(psi))
        {
            p.ErrorDataReceived += delegate (object o, DataReceivedEventArgs e) { };
            p.BeginErrorReadLine();
            int ch;
            while ((ch = p.StandardOutput.Read()) != -1)
            {
                char c = (char)ch;
                all.Append(c);
                if (c == '\r' || c == '\n') { line.Length = 0; continue; }
                line.Append(c);
                if (c == '%') ParsePercent(line.ToString());
            }
            p.WaitForExit();
            res.ExitCode = p.ExitCode;
        }
        res.Output = all.ToString();
        return res;
    }

    static void ParsePercent(string s)
    {
        int end = s.LastIndexOf('%');
        int i = end - 1;
        while (i >= 0 && (char.IsDigit(s[i]) || s[i] == '.' || s[i] == ',')) i--;
        string num = s.Substring(i + 1, end - i - 1).Replace(',', '.');
        int dot = num.IndexOf('.');
        if (dot >= 0) num = num.Substring(0, dot);
        int v;
        if (int.TryParse(num, out v) && v >= 0 && v <= 100) DismPercent = v;
    }

    public static string Fmt(long b)
    {
        string[] u = { "o", "Ko", "Mo", "Go", "To" };
        double v = b; int i = 0;
        while (v >= 1024 && i < 4) { v /= 1024; i++; }
        return (i == 0 ? v.ToString("0") : v.ToString("0.##")) + " " + u[i];
    }
}

public static class DCNative
{
    [DllImport("kernel32.dll")] public static extern IntPtr GetConsoleWindow();
    [DllImport("user32.dll")]   public static extern bool ShowWindow(IntPtr hWnd, int nCmdShow);
    [DllImport("user32.dll")]   public static extern bool SetProcessDPIAware();
}
'@
# Contrôle « Carte du disque » (treemap squarifié, dessiné en C#)
$CSharpUI = @'
public class DCTreemap : Control
{
    class Hit { public RectangleF R; public DCNode N; public int Depth; }

    DCNode root, current, hover;
    readonly List<Hit> hits = new List<Hit>();
    readonly ToolTip tip = new ToolTip();
    public string EmptyText = "Choisissez un dossier ou un disque, puis cliquez sur « Analyser ».";
    public event EventHandler NodeChanged;

    static readonly int[] Pal = { 0x378ADD, 0x1D9E75, 0xD85A30, 0x7F77DD, 0xBA7517, 0xD4537E, 0x639922, 0x185FA5, 0x993C1D, 0x534AB7 };
    static Color Hex(int v) { return Color.FromArgb((v >> 16) & 255, (v >> 8) & 255, v & 255); }

    public DCTreemap()
    {
        SetStyle(ControlStyles.AllPaintingInWmPaint | ControlStyles.OptimizedDoubleBuffer |
                 ControlStyles.ResizeRedraw | ControlStyles.UserPaint, true);
        BackColor = Color.White;
        Font = new Font("Segoe UI", 8.5f);
        tip.InitialDelay = 250; tip.ReshowDelay = 80; tip.AutoPopDelay = 15000;
    }

    public DCNode Current { get { return current; } }
    public DCNode Root { get { return root; } }

    public void SetRoot(DCNode r) { root = r; current = r; hover = null; Invalidate(); Raise(); }
    public void GoUp() { if (current != null && current.Parent != null) { current = current.Parent; hover = null; Invalidate(); Raise(); } }
    public void Open(DCNode n) { if (n != null && n.Children.Count > 0) { current = n; hover = null; Invalidate(); Raise(); } }
    void Raise() { EventHandler h = NodeChanged; if (h != null) h(this, EventArgs.Empty); }

    protected override void OnPaint(PaintEventArgs e) { Render(e.Graphics, ClientRectangle); }

    public void Render(Graphics g, Rectangle bounds)
    {
        g.Clear(BackColor);
        g.TextRenderingHint = TextRenderingHint.ClearTypeGridFit;
        hits.Clear();
        if (current == null || current.Size <= 0 || current.Children.Count == 0)
        {
            TextRenderer.DrawText(g, current == null ? EmptyText : "Dossier vide", Font, bounds, Color.Gray,
                TextFormatFlags.HorizontalCenter | TextFormatFlags.VerticalCenter);
            return;
        }
        RectangleF area = new RectangleF(bounds.X + 1, bounds.Y + 1, bounds.Width - 2, bounds.Height - 2);
        int i = 0;
        foreach (KeyValuePair<DCNode, RectangleF> kv in Squarify(current.Children, area))
        {
            DCNode n = kv.Key;
            Color c = n.IsFiles ? Hex(0x878787) : n.IsOther ? Hex(0xB3B3B3) : Hex(Pal[i++ % Pal.Length]);
            DrawNode(g, n, kv.Value, c, 1);
        }
    }

    void DrawNode(Graphics g, DCNode n, RectangleF r, Color c, int depth)
    {
        if (r.Width < 1.5f || r.Height < 1.5f) return;
        Hit h = new Hit(); h.R = r; h.N = n; h.Depth = depth; hits.Add(h);
        using (SolidBrush b = new SolidBrush(c)) g.FillRectangle(b, r);
        using (Pen p = new Pen(BackColor, depth == 1 ? 2f : 1f)) g.DrawRectangle(p, r.X, r.Y, r.Width, r.Height);

        Color tc = Luma(c) > 160 ? Color.FromArgb(35, 35, 35) : Color.White;
        string label = n.Name + "  " + DCCore.Fmt(n.Size);
        int th = Font.Height + 4;
        TextFormatFlags tf = TextFormatFlags.Left | TextFormatFlags.EndEllipsis | TextFormatFlags.NoPrefix | TextFormatFlags.SingleLine;
        bool showKids = n.Children.Count > 0 && depth < 3 && r.Width > 50 && r.Height > th + 24;
        if (r.Width > 36 && r.Height > th - 2)
        {
            Rectangle tr = Rectangle.Round(new RectangleF(r.X + 3, r.Y + 2, r.Width - 6, th));
            TextRenderer.DrawText(g, label, Font, tr, tc, tf);
        }
        if (showKids)
        {
            RectangleF inner = new RectangleF(r.X + 3, r.Y + th, r.Width - 6, r.Height - th - 3);
            foreach (KeyValuePair<DCNode, RectangleF> kv in Squarify(n.Children, inner))
            {
                Color cc = (kv.Key.IsFiles || kv.Key.IsOther) ? Mix(c, Color.Gray, 0.45f) : c;
                DrawNode(g, kv.Key, kv.Value, Mix(cc, Color.White, 0.2f), depth + 1);
            }
        }
    }

    static int Luma(Color c) { return (c.R * 299 + c.G * 587 + c.B * 114) / 1000; }
    static Color Mix(Color a, Color b, float f)
    {
        return Color.FromArgb((int)(a.R + (b.R - a.R) * f), (int)(a.G + (b.G - a.G) * f), (int)(a.B + (b.B - a.B) * f));
    }

    static int BySizeDesc(DCNode a, DCNode b) { return b.Size.CompareTo(a.Size); }

    // Algorithme « squarified treemap » (Bruls, Huizing, van Wijk)
    static List<KeyValuePair<DCNode, RectangleF>> Squarify(List<DCNode> nodes, RectangleF r)
    {
        List<KeyValuePair<DCNode, RectangleF>> res = new List<KeyValuePair<DCNode, RectangleF>>();
        List<DCNode> items = new List<DCNode>();
        double total = 0;
        foreach (DCNode n in nodes) if (n.Size > 0) { items.Add(n); total += n.Size; }
        if (items.Count == 0 || r.Width <= 1 || r.Height <= 1) return res;
        items.Sort(BySizeDesc);
        double scale = (double)r.Width * r.Height / total;
        double x = r.X, y = r.Y, w = r.Width, h = r.Height;
        int i = 0;
        while (i < items.Count)
        {
            double side = Math.Min(w, h);
            if (side <= 0) break;
            int j = i; double sum = 0, worst = double.MaxValue;
            double big = items[i].Size * scale;
            while (j < items.Count)
            {
                double a = items[j].Size * scale;
                double ns = sum + a;
                double nw = Math.Max(side * side * big / (ns * ns), (ns * ns) / (side * side * a));
                if (j > i && nw > worst) break;
                worst = nw; sum = ns; j++;
            }
            if (w >= h)
            {
                double cw = sum / h, yy = y;
                for (int k = i; k < j; k++)
                {
                    double hh = items[k].Size * scale / cw;
                    res.Add(new KeyValuePair<DCNode, RectangleF>(items[k], new RectangleF((float)x, (float)yy, (float)cw, (float)hh)));
                    yy += hh;
                }
                x += cw; w -= cw;
            }
            else
            {
                double rh = sum / w, xx = x;
                for (int k = i; k < j; k++)
                {
                    double ww = items[k].Size * scale / rh;
                    res.Add(new KeyValuePair<DCNode, RectangleF>(items[k], new RectangleF((float)xx, (float)y, (float)ww, (float)rh)));
                    xx += ww;
                }
                y += rh; h -= rh;
            }
            i = j;
        }
        return res;
    }

    Hit HitAt(Point p)
    {
        for (int k = hits.Count - 1; k >= 0; k--) if (hits[k].R.Contains(p)) return hits[k];
        return null;
    }

    protected override void OnMouseMove(MouseEventArgs e)
    {
        base.OnMouseMove(e);
        Hit h = HitAt(e.Location);
        DCNode n = h == null ? null : h.N;
        if (n == hover) return;
        hover = n;
        if (n == null) { tip.SetToolTip(this, null); Cursor = Cursors.Default; return; }
        string kind = n.IsFiles ? "Fichiers situés directement dans :\n" : n.IsOther ? "Petits éléments regroupés dans :\n" : "";
        string pct = current != null && current.Size > 0 ? "  (" + (100.0 * n.Size / current.Size).ToString("0.#") + " %)" : "";
        tip.SetToolTip(this, kind + n.Path + "\n" + DCCore.Fmt(n.Size) + pct + "  -  " + n.Files.ToString("N0") + " fichier(s)");
        DCNode t = n; while (t != null && t.Children.Count == 0) t = t.Parent;
        Cursor = (t != null && t != current) ? Cursors.Hand : Cursors.Default;
    }

    protected override void OnMouseLeave(EventArgs e) { base.OnMouseLeave(e); hover = null; tip.SetToolTip(this, null); }

    protected override void OnMouseClick(MouseEventArgs e)
    {
        base.OnMouseClick(e);
        if (e.Button == MouseButtons.Right) { GoUp(); return; }
        if (e.Button != MouseButtons.Left) return;
        Hit h = HitAt(e.Location);
        if (h == null) return;
        DCNode t = h.N;
        while (t != null && t.Children.Count == 0) t = t.Parent;   // dossier cliqué le plus profond ayant du contenu
        if (t != null && t != current) Open(t);
    }
}
'@

if (-not ('DCCore' -as [type])) {
    Add-Type -TypeDefinition ($CSharp + "`n" + $CSharpUI) -Language CSharp -ReferencedAssemblies System.Windows.Forms, System.Drawing
}


# ------------------------------------------------------------------ Catégories
$LA = $env:LOCALAPPDATA; $RA = $env:APPDATA; $WD = $env:windir; $PD = $env:ProgramData
$SD = $env:SystemDrive;  $UP = $env:USERPROFILE
$PF86 = ${env:ProgramFiles(x86)}; if (-not $PF86) { $PF86 = $env:ProgramFiles }

function Get-ChromiumPaths([string]$UserData) {
    $out = @()
    foreach ($s in 'Cache', 'Code Cache', 'GPUCache', 'DawnCache', 'DawnGraphiteCache', 'DawnWebGPUCache', 'Service Worker\ScriptCache') {
        $out += "$UserData\*\$s"
    }
    $out += "$UserData\ShaderCache", "$UserData\GrShaderCache", "$UserData\GraphiteDawnCache"
    return $out
}
function Get-ElectronPaths([string]$Root) {
    $out = @()
    foreach ($s in 'Cache', 'Code Cache', 'GPUCache', 'DawnCache', 'DawnGraphiteCache', 'DawnWebGPUCache', 'Service Worker\ScriptCache') {
        $out += "$Root\$s"
    }
    return $out
}
function New-Cat {
    param([string]$Id, [string]$Group, [string]$Name, [string]$Desc, [string[]]$Paths,
          [bool]$Default = $true, [bool]$Admin = $false, [int]$Age = 0, [string]$Kind = 'files',
          [string[]]$Services = @(), [string[]]$Procs = @())
    @{ Id = $Id; Group = $Group; Name = $Name; Desc = $Desc; Paths = $Paths; Default = $Default; Admin = $Admin
       Age = $Age; Kind = $Kind; Services = $Services; Procs = $Procs }
}

$G_SYS = 'Système Windows'; $G_WEB = 'Navigateurs'; $G_APP = 'Applications'
$G_GPU = 'Cartes graphiques et jeux'; $G_DEV = 'Outils de développement'; $G_ADV = 'Avancé (à utiliser en connaissance de cause)'

$Categories = @(
    # --- Système
    (New-Cat -Id 'utemp' -Group $G_SYS -Name 'Fichiers temporaires (utilisateur)' -Age -1 `
        -Desc 'Dossier %TEMP% de votre session.' -Paths @($env:TEMP))
    (New-Cat -Id 'wtemp' -Group $G_SYS -Name 'Fichiers temporaires de Windows' -Age -1 -Admin $true `
        -Desc 'Dossier C:\Windows\Temp.' -Paths @("$WD\Temp"))
    (New-Cat -Id 'wu' -Group $G_SYS -Name 'Cache de Windows Update' -Admin $true -Services @('wuauserv', 'bits') `
        -Desc 'Mises à jour déjà téléchargées et installées (services arrêtés puis relancés).' -Paths @("$WD\SoftwareDistribution\Download"))
    (New-Cat -Id 'do' -Group $G_SYS -Name 'Optimisation de la distribution' -Admin $true -Services @('DoSvc') `
        -Desc 'Cache de partage des mises à jour entre PC.' `
        -Paths @("$WD\ServiceProfiles\NetworkService\AppData\Local\Microsoft\Windows\DeliveryOptimization\Cache"))
    (New-Cat -Id 'inet' -Group $G_SYS -Name 'Fichiers Internet temporaires' `
        -Desc 'Cache WinINet utilisé par Windows et de nombreuses applications.' -Paths @("$LA\Microsoft\Windows\INetCache"))
    (New-Cat -Id 'wer' -Group $G_SYS -Name "Rapports d'erreurs Windows" `
        -Desc 'Rapports de plantage archivés ou en attente d''envoi.' -Paths @(
            "$PD\Microsoft\Windows\WER\ReportArchive", "$PD\Microsoft\Windows\WER\ReportQueue", "$PD\Microsoft\Windows\WER\Temp",
            "$LA\Microsoft\Windows\WER\ReportArchive", "$LA\Microsoft\Windows\WER\ReportQueue"))
    (New-Cat -Id 'dumps' -Group $G_SYS -Name 'Fichiers de vidage mémoire' -Admin $true `
        -Desc 'MEMORY.DMP, minidumps, LiveKernelReports, CrashDumps (souvent plusieurs Go).' -Paths @(
            "$WD\MEMORY.DMP", "$WD\Minidump", "$WD\LiveKernelReports", "$LA\CrashDumps"))
    (New-Cat -Id 'logs' -Group $G_SYS -Name 'Journaux Windows (plus de 7 jours)' -Admin $true -Age 168 `
        -Desc 'Journaux CBS, DISM, Windows Update, installation.' -Paths @(
            "$WD\Logs\CBS", "$WD\Logs\DISM", "$WD\Logs\WindowsUpdate", "$WD\Logs\MoSetup", "$WD\Logs\SIH",
            "$WD\Logs\waasmedic", "$WD\System32\LogFiles\setupcln"))
    (New-Cat -Id 'thumbs' -Group $G_SYS -Name 'Cache des miniatures et icônes' -Default $false `
        -Desc 'Reconstruit automatiquement. Certains fichiers restent verrouillés par l''Explorateur.' -Paths @(
            "$LA\Microsoft\Windows\Explorer\thumbcache_*.db", "$LA\Microsoft\Windows\Explorer\iconcache_*.db"))
    (New-Cat -Id 'recycle' -Group $G_SYS -Name 'Corbeille' -Kind 'recycle' -Default $false `
        -Desc 'Vide définitivement la Corbeille de tous les lecteurs.')

    # --- Navigateurs
    (New-Cat -Id 'chrome' -Group $G_WEB -Name 'Google Chrome — cache' -Procs @('chrome') `
        -Desc 'Cache web, cache de code et GPU (tous les profils). Historique et mots de passe conservés.' `
        -Paths (Get-ChromiumPaths "$LA\Google\Chrome\User Data"))
    (New-Cat -Id 'edge' -Group $G_WEB -Name 'Microsoft Edge — cache' -Procs @('msedge') `
        -Desc 'Cache web, cache de code et GPU (tous les profils). Historique et mots de passe conservés.' `
        -Paths (Get-ChromiumPaths "$LA\Microsoft\Edge\User Data"))
    (New-Cat -Id 'brave' -Group $G_WEB -Name 'Brave — cache' -Procs @('brave') `
        -Desc 'Cache web, cache de code et GPU (tous les profils).' -Paths (Get-ChromiumPaths "$LA\BraveSoftware\Brave-Browser\User Data"))
    (New-Cat -Id 'vivaldi' -Group $G_WEB -Name 'Vivaldi — cache' -Procs @('vivaldi') `
        -Desc 'Cache web, cache de code et GPU (tous les profils).' -Paths (Get-ChromiumPaths "$LA\Vivaldi\User Data"))
    (New-Cat -Id 'opera' -Group $G_WEB -Name 'Opera / Opera GX — cache' -Procs @('opera') `
        -Desc 'Cache web, cache de code et GPU.' -Paths @(
            "$LA\Opera Software\*\Cache", "$RA\Opera Software\*\Code Cache", "$RA\Opera Software\*\GPUCache", "$RA\Opera Software\*\ShaderCache"))
    (New-Cat -Id 'firefox' -Group $G_WEB -Name 'Mozilla Firefox — cache' -Procs @('firefox') `
        -Desc 'cache2, startupCache, miniatures (tous les profils).' -Paths @(
            "$LA\Mozilla\Firefox\Profiles\*\cache2", "$LA\Mozilla\Firefox\Profiles\*\startupCache",
            "$LA\Mozilla\Firefox\Profiles\*\thumbnails", "$LA\Mozilla\Firefox\Profiles\*\jumpListCache"))

    # --- Applications
    (New-Cat -Id 'discord' -Group $G_APP -Name 'Discord — cache' -Procs @('Discord') `
        -Desc 'Images, vidéos et code mis en cache.' -Paths (Get-ElectronPaths "$RA\discord"))
    (New-Cat -Id 'teams' -Group $G_APP -Name 'Microsoft Teams — cache' -Procs @('ms-teams', 'Teams') `
        -Desc 'Nouveau Teams et Teams classique.' -Paths (
            (Get-ElectronPaths "$RA\Microsoft\Teams") +
            (Get-ChromiumPaths "$LA\Packages\MSTeams_8wekyb3d8bbwe\LocalCache\Microsoft\MSTeams\EBWebView")))
    (New-Cat -Id 'slack' -Group $G_APP -Name 'Slack — cache' -Procs @('slack') `
        -Desc 'Cache web et GPU.' -Paths (Get-ElectronPaths "$RA\Slack"))
    (New-Cat -Id 'vscode' -Group $G_APP -Name 'Visual Studio Code — cache' -Procs @('Code') `
        -Desc 'Caches, anciennes données de version, journaux.' -Paths (
            (Get-ElectronPaths "$RA\Code") + @("$RA\Code\CachedData", "$RA\Code\CachedExtensionVSIXs", "$RA\Code\logs")))
    (New-Cat -Id 'steam' -Group $G_APP -Name 'Steam — cache web' -Procs @('steam', 'steamwebhelper') `
        -Desc 'Cache du navigateur intégré et du magasin (pas les jeux).' -Paths @(
            "$PF86\Steam\appcache\httpcache", "$LA\Steam\htmlcache"))
    (New-Cat -Id 'spotify' -Group $G_APP -Name 'Spotify — cache de lecture' -Default $false -Procs @('Spotify') `
        -Desc 'Cache de streaming (les titres téléchargés hors ligne ne sont pas touchés).' -Paths @(
            "$LA\Spotify\Data", "$LA\Packages\SpotifyAB.SpotifyMusic_*\LocalCache\Spotify\Data"))

    # --- GPU / jeux
    (New-Cat -Id 'd3d' -Group $G_GPU -Name 'Cache de shaders DirectX' `
        -Desc 'Reconstruit au besoin (premiers lancements de jeux un peu plus lents).' -Paths @("$LA\D3DSCache"))
    (New-Cat -Id 'nvidia' -Group $G_GPU -Name 'Cache de shaders NVIDIA' `
        -Desc 'DXCache, GLCache, NV_Cache.' -Paths @(
            "$LA\NVIDIA\DXCache", "$LA\NVIDIA\GLCache", "$UP\AppData\LocalLow\NVIDIA\PerDriverVersion\DXCache",
            "$UP\AppData\LocalLow\NVIDIA\PerDriverVersion\GLCache", "$PD\NVIDIA Corporation\NV_Cache"))
    (New-Cat -Id 'amd' -Group $G_GPU -Name 'Cache de shaders AMD' `
        -Desc 'DxCache, DxcCache, GLCache, VkCache.' -Paths @("$LA\AMD\DxCache", "$LA\AMD\DxcCache", "$LA\AMD\GLCache", "$LA\AMD\VkCache"))
    (New-Cat -Id 'gpuinst' -Group $G_GPU -Name 'Restes d''installation de pilotes GPU' -Default $false -Admin $true `
        -Desc 'C:\NVIDIA, C:\AMD et téléchargements de pilotes NVIDIA déjà installés.' -Paths @(
            "$PD\NVIDIA Corporation\Downloader", "$SD\NVIDIA", "$SD\AMD"))

    # --- Développement
    (New-Cat -Id 'npm' -Group $G_DEV -Name 'Caches npm / Yarn / pnpm' -Default $false `
        -Desc 'Re-téléchargés au prochain install.' -Paths @("$LA\npm-cache", "$LA\Yarn\Cache", "$LA\pnpm-cache"))
    (New-Cat -Id 'pip' -Group $G_DEV -Name 'Cache pip' -Default $false -Desc 'Paquets Python mis en cache.' -Paths @("$LA\pip\Cache"))
    (New-Cat -Id 'nuget' -Group $G_DEV -Name 'Caches HTTP NuGet' -Default $false -Desc 'v3-cache et plugins-cache.' -Paths @(
            "$LA\NuGet\v3-cache", "$LA\NuGet\plugins-cache"))
    (New-Cat -Id 'gradle' -Group $G_DEV -Name 'Caches Gradle' -Default $false -Desc 'Dépendances et builds Gradle mis en cache.' -Paths @(
            "$UP\.gradle\caches"))

    # --- Avancé
    (New-Cat -Id 'winold' -Group $G_ADV -Name 'Anciennes installations de Windows' -Kind 'winold' -Default $false -Admin $true `
        -Desc 'Windows.old, $WINDOWS.~BT, $WINDOWS.~WS. Empêche tout retour à la version précédente.' -Paths @(
            "$SD\Windows.old", ($SD + '\$WINDOWS.~BT'), ($SD + '\$WINDOWS.~WS')))
    (New-Cat -Id 'dism' -Group $G_ADV -Name 'Magasin de composants WinSxS (DISM)' -Kind 'dism' -Default $false -Admin $true `
        -Desc 'Anciennes versions des composants remplacées par les mises à jour installées (WinSxS). Lent : 5 à 30 min.')
    (New-Cat -Id 'prefetch' -Group $G_ADV -Name 'Prefetch' -Default $false -Admin $true `
        -Desc 'Non recommandé : ralentit temporairement le lancement des applications.' -Paths @("$WD\Prefetch"))
)

# ------------------------------------------------------------------ Travailleur (arrière-plan)
$Worker = {
    param($Mode, $Cats, $Opts)

    function Send($h) { $sync.Q.Enqueue($h) }
    function Log([string]$Text, [string]$Color = 'Black') { Send @{ T = 'log'; Text = $Text; Color = $Color } }

    function Resolve-CatPaths($cat) {
        $list = New-Object System.Collections.Generic.List[string]
        foreach ($p in @($cat.Paths)) {
            if ([string]::IsNullOrWhiteSpace($p)) { continue }
            if ($p -match '[\*\?]') {
                Get-Item -Path $p -Force -ErrorAction SilentlyContinue | ForEach-Object { $list.Add($_.FullName) }
            } elseif (Test-Path -LiteralPath $p) {
                $list.Add($p)
            }
        }
        return , $list
    }

    function Get-Age($cat) {
        if ($cat.Age -eq -1) { if ($Opts.TempAge) { return 24 } else { return 0 } }
        return [int]$cat.Age
    }

    function Get-YesChar {
        switch ([System.Globalization.CultureInfo]::InstalledUICulture.TwoLetterISOLanguageName) {
            'fr' { 'O' } 'de' { 'J' } 'nl' { 'J' } 'es' { 'S' } 'it' { 'S' } 'pt' { 'S' } default { 'Y' }
        }
    }

    function Read-DismSize([string]$out, [string]$label) {
        $m = [regex]::Match($out, [regex]::Escape($label) + '\s*:\s*([\d\.,]+)\s*(bytes|KB|MB|GB|TB)')
        if (-not $m.Success) { return [long]0 }
        $v = [double]::Parse($m.Groups[1].Value.Replace(',', ''), [System.Globalization.CultureInfo]::InvariantCulture)
        switch ($m.Groups[2].Value) { 'KB' { $v *= 1KB } 'MB' { $v *= 1MB } 'GB' { $v *= 1GB } 'TB' { $v *= 1TB } }
        return [long]$v
    }

    # Progression pondérée : l'interface calcule % et temps restant à partir de ces valeurs
    function Begin-Step([double]$w, [string]$kind) {
        $sync.CurWeight = $w; $sync.CurKind = $kind
        [DCCore]::ResetCounters()
    }
    function End-Step { $sync.DoneWeight += $sync.CurWeight; $sync.CurWeight = 0; $sync.CurKind = 'none' }

    try {
        $n = [Math]::Max(1, @($Cats).Count); $i = 0
        $grand = [long]0
        $sync.DoneWeight = 0.0; $sync.CurWeight = 0.0; $sync.CurKind = 'none'

        if ($Mode -eq 'scan') {
            # chaque catégorie pèse 1 ; l'analyse DISM (1 à 3 min) pèse autant que tout le reste
            $nFiles = @($Cats | Where-Object { $_.Kind -ne 'dism' }).Count
            $sync.TotalWeight = [double]$nFiles + $(if ($Opts.AnalyzeDism) { [double][Math]::Max(5, $nFiles) } else { 0 })
            foreach ($c in $Cats) {
                if ([DCCore]::Cancel) { Log 'Analyse annulée.' 'DarkOrange'; break }
                $sync.Status = "Analyse : $($c.Name)"
                $bytes = [long]0; $files = [long]0; $filesText = $null
                if ($c.Kind -eq 'dism') {
                    if (-not $Opts.AnalyzeDism) { $i++; continue }
                    Begin-Step ([Math]::Max(5, $nFiles)) 'dism'
                    $sync.Status = 'Analyse du magasin de composants WinSxS par DISM (1 à 3 min)...'
                    $res = [DCCore]::RunDism('/Online /Cleanup-Image /AnalyzeComponentStore /English')
                    if ($res.ExitCode -eq 0) {
                        $bytes = (Read-DismSize $res.Output 'Backups and Disabled Features') + (Read-DismSize $res.Output 'Cache and Temporary Data')
                        $pk = [regex]::Match($res.Output, 'Number of Reclaimable Packages\s*:\s*(\d+)')
                        if ($pk.Success) { $filesText = "$($pk.Groups[1].Value) paquet(s)" }
                        $reco = [regex]::Match($res.Output, 'Cleanup Recommended\s*:\s*(\w+)')
                        if ($reco.Success -and $reco.Groups[1].Value -eq 'Yes') { Log ('DISM : nettoyage WinSxS recommandé, environ {0} récupérables.' -f [DCCore]::Fmt($bytes)) 'DarkBlue' }
                    } else {
                        $bytes = -1; Log "Analyse DISM impossible (code $($res.ExitCode))." 'DarkOrange'
                    }
                    End-Step
                    Send @{ T = 'item'; Id = $c.Id; Bytes = $bytes; Files = 0; FilesText = $filesText; Dism = $true }
                    if ($bytes -gt 0) { $grand += $bytes }
                    $i++; continue
                }
                Begin-Step 1 'count'
                if ($c.Kind -eq 'recycle') {
                    $r = [DCCore]::QueryRecycleBin(); $bytes = $r[0]; $files = $r[1]
                } else {
                    $age = Get-Age $c
                    foreach ($p in (Resolve-CatPaths $c)) {
                        $r = [DCCore]::Measure($p, $age); $bytes += $r.Bytes; $files += $r.Files
                    }
                }
                if ($bytes -gt 0) { $grand += $bytes }
                Send @{ T = 'item'; Id = $c.Id; Bytes = $bytes; Files = $files }
                End-Step
                $i++
            }
            Log ('Analyse terminée : {0} récupérables au total.' -f [DCCore]::Fmt($grand)) 'DarkBlue'
        }
        elseif ($Mode -eq 'clean') {
            if ($Opts.RestorePoint) {
                $sync.Status = 'Création d''un point de restauration...'
                try {
                    Checkpoint-Computer -Description "$($Opts.AppName) - avant nettoyage" -RestorePointType 'MODIFY_SETTINGS' -ErrorAction Stop
                    Log 'Point de restauration créé.' 'Green'
                } catch {
                    Log "Point de restauration non créé : $($_.Exception.Message)" 'DarkOrange'
                }
            }

            # poids = taille mesurée par l'analyse (min. 1 Mo) ; DISM ≈ 1,5 x le reste (min. 2 Go)
            $weights = @{}; $sumW = 0.0
            foreach ($c in $Cats) {
                if ($c.Kind -eq 'dism') { continue }
                $w = 1MB
                if ($Opts.Sizes -and $Opts.Sizes.ContainsKey($c.Id) -and $Opts.Sizes[$c.Id] -gt $w) { $w = $Opts.Sizes[$c.Id] }
                $weights[$c.Id] = [double]$w; $sumW += $w
            }
            foreach ($c in $Cats) { if ($c.Kind -eq 'dism') { $weights[$c.Id] = [Math]::Max(2GB, 1.5 * $sumW); $sumW += $weights[$c.Id] } }
            $sync.TotalWeight = $sumW

            foreach ($c in $Cats) {
                if ([DCCore]::Cancel) { Log 'Nettoyage annulé.' 'DarkOrange'; break }
                Begin-Step $weights[$c.Id] $(if ($c.Kind -eq 'dism') { 'dism' } else { 'bytes' })
                $sync.Status = "Nettoyage : $($c.Name)"
                $freed = [long]0; $files = [long]0; $failed = [long]0

                $stopped = @()
                foreach ($s in @($c.Services)) {
                    if (-not $s) { continue }
                    $svc = Get-Service -Name $s -ErrorAction SilentlyContinue
                    if ($svc -and $svc.Status -eq 'Running') {
                        try { Stop-Service -Name $s -Force -ErrorAction Stop; $stopped += $s } catch { }
                    }
                }

                try {
                    switch ($c.Kind) {
                        'recycle' {
                            $r = [DCCore]::QueryRecycleBin()
                            [void][DCCore]::EmptyRecycleBin()
                            $freed = $r[0]; $files = $r[1]
                        }
                        'dism' {
                            $dArgs = '/Online /Cleanup-Image /StartComponentCleanup'
                            if ($Opts.ResetBase) { $dArgs += ' /ResetBase' }
                            $sync.Status = 'DISM : nettoyage des anciennes versions de mises à jour (WinSxS)...'
                            Log "DISM en cours ($dArgs), merci de patienter..." 'Gray'
                            $res = [DCCore]::RunDism($dArgs)
                            if ($res.ExitCode -eq 0) { Log 'DISM : anciennes mises à jour supprimées du magasin de composants.' 'Green' }
                            else { Log "DISM a renvoyé le code $($res.ExitCode)." 'DarkOrange' }
                        }
                        'winold' {
                            $yes = Get-YesChar
                            foreach ($p in (Resolve-CatPaths $c)) {
                                Log "Prise de possession de $p (peut prendre plusieurs minutes)..." 'Gray'
                                & "$env:windir\System32\takeown.exe" /F $p /A /R /D $yes 2>&1 | Out-Null
                                & "$env:windir\System32\icacls.exe" $p /grant '*S-1-5-32-544:F' /T /C /Q 2>&1 | Out-Null
                                $r = [DCCore]::Delete($p, 0, $true)
                                $freed += $r.Bytes; $files += $r.Files; $failed += $r.Failed
                            }
                        }
                        default {
                            $age = Get-Age $c
                            foreach ($p in (Resolve-CatPaths $c)) {
                                $r = [DCCore]::Delete($p, $age, $false)
                                $freed += $r.Bytes; $files += $r.Files; $failed += $r.Failed
                            }
                        }
                    }
                } finally {
                    foreach ($s in $stopped) { try { Start-Service -Name $s -ErrorAction Stop } catch { } }
                }

                if ($c.Kind -ne 'dism') {
                    $msg = '{0} : {1} libérés ({2:N0} fichiers' -f $c.Name, [DCCore]::Fmt($freed), $files
                    if ($failed -gt 0) { $msg += (', {0:N0} en cours d''utilisation ignorés' -f $failed) }
                    $msg += ')'
                    if ($freed -gt 0) { Log $msg 'Green' } else { Log $msg 'Gray' }
                }
                $grand += $freed
                Send @{ T = 'cleaned'; Id = $c.Id }
                End-Step
                $i++
            }
            Send @{ T = 'total'; Bytes = $grand }
        }
        elseif ($Mode -eq 'large' -or $Mode -eq 'map') {
            # pour un disque entier, l'espace utilisé sert de total : % et temps restant fiables
            if ($Opts.Expected -gt 0) { $sync.TotalWeight = [double]$Opts.Expected; Begin-Step ([double]$Opts.Expected) 'bytes' }
            else { $sync.TotalWeight = 0.0; [DCCore]::ResetCounters() }
            $sync.ShowCurrent = $true
            if ($Mode -eq 'large') {
                $list = [DCCore]::FindLarge($Opts.Root, [long]$Opts.MinBytes, 1000)
                Send @{ T = 'large'; Items = $list }
            } else {
                $tree = [DCCore]::BuildTree($Opts.Root)
                Send @{ T = 'map'; Tree = $tree }
            }
            $sync.ShowCurrent = $false
        }
    } catch {
        Log "Erreur : $($_.Exception.Message)" 'Red'
    }
}

$sync = [hashtable]::Synchronized(@{
    Q = New-Object 'System.Collections.Concurrent.ConcurrentQueue[object]'
    Progress = 0; Status = ''; ShowCurrent = $false
    TotalWeight = 0.0; DoneWeight = 0.0; CurWeight = 0.0; CurKind = 'none'
})

# ------------------------------------------------------------------ Autotest (utilisé par GitHub Actions)
$script:fail = 0
function Test-Check([bool]$Cond, [string]$Name) {
    if ($Cond) { Write-Output "[OK]    $Name" } else { Write-Output "[ECHEC] $Name"; $script:fail++ }
}
if ($SelfTest) {
    Write-Output "$AppName $AppVersion - autotest ($([Environment]::OSVersion.VersionString), PowerShell $($PSVersionTable.PSVersion))"
    $t = Join-Path ([System.IO.Path]::GetTempPath()) ('dcp_' + [guid]::NewGuid().ToString('N'))
    $target = "$t-cible"
    try {
        $null = New-Item -ItemType Directory -Path "$t\a\b" -Force
        [System.IO.File]::WriteAllBytes("$t\a\b\x.bin", (New-Object byte[] 5000))
        [System.IO.File]::WriteAllBytes("$t\big.bin", (New-Object byte[] (3MB)))
        [System.IO.File]::WriteAllBytes("$t\old.tmp", (New-Object byte[] 100))
        (Get-Item -LiteralPath "$t\old.tmp").LastWriteTime = (Get-Date).AddDays(-3)

        $m = [DCCore]::Measure($t, 0)
        Test-Check ($m.Files -eq 3 -and $m.Bytes -eq (5000 + 3MB + 100)) 'Moteur : mesure'
        $m = [DCCore]::Measure($t, 24)
        Test-Check ($m.Files -eq 1 -and $m.Bytes -eq 100) "Moteur : filtre d'age"
        $l = [DCCore]::FindLarge($t, 1MB, 10)
        Test-Check ($l.Count -eq 1 -and $l[0].Size -eq 3MB) 'Moteur : gros fichiers'
        $tree = [DCCore]::BuildTree($t)
        Test-Check ($tree.Size -eq (5000 + 3MB + 100) -and $tree.Files -eq 3) 'Moteur : carte du disque'

        # Sécurité : une jonction ne doit jamais être suivie
        $null = New-Item -ItemType Directory -Path $target -Force
        [System.IO.File]::WriteAllBytes("$target\garder.txt", (New-Object byte[] 10))
        $null = New-Item -ItemType Junction -Path "$t\lien" -Target $target
        $d = [DCCore]::Delete($t, 0, $false)
        Test-Check ($d.Files -eq 3 -and (Test-Path -LiteralPath $t) -and -not (Test-Path -LiteralPath "$t\a")) 'Moteur : suppression'
        Test-Check (Test-Path -LiteralPath "$target\garder.txt") 'Securite : jonction non suivie'
    } catch {
        Test-Check $false "Moteur : $($_.Exception.Message)"
    } finally {
        try { if (Test-Path -LiteralPath "$t\lien") { [System.IO.Directory]::Delete("$t\lien", $false) } } catch { }
        Remove-Item -LiteralPath $t, $target -Recurse -Force -ErrorAction SilentlyContinue
    }

    Test-Check (([DCCore]::QueryRecycleBin()).Count -eq 2) 'Corbeille : interrogation'
    Test-Check ([DCCore]::Fmt(1536) -match '^1[.,]5 Ko$') 'Format des tailles'
    try {
        $r = [DCCore]::RunDism('/English /?')
        Test-Check ($r.Output.Length -gt 100) 'DISM : execution et lecture de la sortie'
    } catch { Test-Check $false "DISM : $($_.Exception.Message)" }

    # Analyse réelle de toutes les catégories sur la machine
    & $Worker 'scan' $Categories @{ TempAge = $true; AnalyzeDism = $false; Sizes = @{} }
    $items = 0; $errs = @(); $m = $null
    while ($sync.Q.TryDequeue([ref]$m)) {
        if ($m.T -eq 'item') { $items++; Write-Output ('          {0,-10} {1}' -f $m.Id, [DCCore]::Fmt([Math]::Max(0, $m.Bytes))) }
        elseif ($m.T -eq 'log' -and $m.Color -eq 'Red') { $errs += $m.Text }
    }
    foreach ($e in $errs) { Write-Output "          $e" }
    Test-Check ($items -eq @($Categories | Where-Object { $_.Kind -ne 'dism' }).Count -and $errs.Count -eq 0) "Analyse de toutes les categories ($items)"
}

# ------------------------------------------------------------------ Mode automatique (tâche planifiée)
if ($Auto) {
    $cats = @($Categories | Where-Object { $_.Default -and $_.Kind -eq 'files' -and ($IsAdmin -or -not $_.Admin) })
    & $Worker 'clean' $cats @{ TempAge = $true; RestorePoint = $false; AppName = $AppName; Sizes = @{} }
    $lines = @("==== $(Get-Date -Format 'yyyy-MM-dd HH:mm') — nettoyage automatique ====")
    $m = $null
    while ($sync.Q.TryDequeue([ref]$m)) {
        if ($m.T -eq 'log') { $lines += $m.Text }
        elseif ($m.T -eq 'total') { $lines += "TOTAL : $([DCCore]::Fmt($m.Bytes)) libérés" }
    }
    Add-Content -LiteralPath $LogFile -Value $lines -Encoding UTF8
    exit
}

# ------------------------------------------------------------------ Interface graphique
if (-not $SelfTest) { try { [void][DCNative]::ShowWindow([DCNative]::GetConsoleWindow(), 0) } catch { } }
Add-Type -AssemblyName System.Windows.Forms, System.Drawing, Microsoft.VisualBasic

[System.Windows.Forms.Application]::EnableVisualStyles()
try { [void][DCNative]::SetProcessDPIAware() } catch { }

$g = [System.Drawing.Graphics]::FromHwnd([IntPtr]::Zero); $Scale = $g.DpiX / 96; $g.Dispose()
function S([double]$v) { [int][Math]::Round($v * $script:Scale) }

$script:busy = $false
$script:job = $null
$script:sizes = @{}
$script:lastFreed = [long]0
$script:freeBefore = [long]0
$script:jobStart = [DateTime]::Now
$script:etaSmooth = -1.0
$script:dismInfo = $null

$cAccent = [System.Drawing.Color]::FromArgb(0, 120, 212)
$cHeader = [System.Drawing.Color]::FromArgb(24, 44, 74)
$cLight  = [System.Drawing.Color]::FromArgb(243, 245, 248)

function New-Btn([string]$Text, [int]$Width, [switch]$Primary) {
    $b = New-Object System.Windows.Forms.Button
    $b.Text = $Text; $b.Width = S $Width; $b.Height = S 30
    $b.FlatStyle = 'Flat'; $b.Cursor = [System.Windows.Forms.Cursors]::Hand
    $b.Margin = [System.Windows.Forms.Padding]::new((S 3))
    if ($Primary) {
        $b.BackColor = $cAccent; $b.ForeColor = [System.Drawing.Color]::White
        $b.FlatAppearance.BorderSize = 0
        $b.Font = New-Object System.Drawing.Font('Segoe UI Semibold', 9)
    } else {
        $b.BackColor = [System.Drawing.Color]::FromArgb(236, 239, 243)
        $b.FlatAppearance.BorderColor = [System.Drawing.Color]::FromArgb(196, 202, 210)
    }
    return $b
}
function New-Lbl([string]$Text) {
    $l = New-Object System.Windows.Forms.Label
    $l.Text = $Text; $l.AutoSize = $true
    $l.Margin = [System.Windows.Forms.Padding]::new((S 10), (S 10), (S 2), 0)
    return $l
}
function New-Flow([int]$Height, [string]$Dock = 'Top') {
    $f = New-Object System.Windows.Forms.FlowLayoutPanel
    $f.Dock = $Dock; $f.Height = S $Height; $f.WrapContents = $false
    $f.Padding = [System.Windows.Forms.Padding]::new(0, (S 4), 0, 0)
    return $f
}
function MsgBox([string]$Text, [string]$Buttons = 'OK', [string]$Icon = 'Information') {
    return [System.Windows.Forms.MessageBox]::Show($form, $Text, $AppName, $Buttons, $Icon)
}

# --- Fenêtre
$form = New-Object System.Windows.Forms.Form
$form.Text = "$AppName $AppVersion" + $(if ($IsAdmin) { ' — Administrateur' } else { ' — mode limité' })
$form.Size = [System.Drawing.Size]::new((S 1120), (S 760))
$form.MinimumSize = [System.Drawing.Size]::new((S 860), (S 560))
$form.StartPosition = 'CenterScreen'
$form.Font = New-Object System.Drawing.Font('Segoe UI', 9)
$form.BackColor = [System.Drawing.Color]::White
$form.AutoScaleMode = 'None'
try {
    $icoFile = Join-Path $SelfDir 'assets\icon.ico'
    if (Test-Path -LiteralPath $icoFile) { $form.Icon = New-Object System.Drawing.Icon($icoFile) }
    elseif ($IsExe) { $form.Icon = [System.Drawing.Icon]::ExtractAssociatedIcon($SelfPath) }
    else { $form.Icon = [System.Drawing.Icon]::ExtractAssociatedIcon("$env:windir\System32\cleanmgr.exe") }
} catch { }

# --- En-tête
$header = New-Object System.Windows.Forms.Panel
$header.Dock = 'Top'; $header.Height = S 78; $header.BackColor = $cHeader
$header.Width = $form.ClientSize.Width

$lblTitle = New-Object System.Windows.Forms.Label
$lblTitle.Text = $AppName; $lblTitle.AutoSize = $true
$lblTitle.Font = New-Object System.Drawing.Font('Segoe UI Semibold', 18)
$lblTitle.ForeColor = [System.Drawing.Color]::White
$lblTitle.Location = [System.Drawing.Point]::new((S 16), (S 8))

$lblSub = New-Object System.Windows.Forms.Label
$lblSub.AutoSize = $true; $lblSub.Location = [System.Drawing.Point]::new((S 19), (S 48))
if ($IsAdmin) {
    $lblSub.Text = 'Nettoyage approfondi : Windows, mises à jour, navigateurs, applications, caches GPU et développeurs'
    $lblSub.ForeColor = [System.Drawing.Color]::FromArgb(170, 195, 225)
} else {
    $lblSub.Text = 'Mode limité : relancez et acceptez la demande administrateur pour débloquer tous les nettoyages'
    $lblSub.ForeColor = [System.Drawing.Color]::FromArgb(255, 200, 90)
}

$lblDrive = New-Object System.Windows.Forms.Label
$lblDrive.AutoSize = $false; $lblDrive.TextAlign = 'MiddleRight'
$lblDrive.ForeColor = [System.Drawing.Color]::White
$lblDrive.Size = [System.Drawing.Size]::new((S 420), (S 22))
$lblDrive.Location = [System.Drawing.Point]::new($header.Width - (S 440), (S 12))
$lblDrive.Anchor = 'Top, Right'

$barDrive = New-Object System.Windows.Forms.ProgressBar
$barDrive.Size = [System.Drawing.Size]::new((S 420), (S 16))
$barDrive.Location = [System.Drawing.Point]::new($header.Width - (S 440), (S 42))
$barDrive.Anchor = 'Top, Right'

$header.Controls.AddRange(@($lblTitle, $lblSub, $lblDrive, $barDrive))

# --- Barre d'état
$statusPanel = New-Object System.Windows.Forms.Panel
$statusPanel.Dock = 'Bottom'; $statusPanel.Height = S 34; $statusPanel.BackColor = $cLight
$statusPanel.Width = $form.ClientSize.Width

$progress = New-Object System.Windows.Forms.ProgressBar
$progress.Location = [System.Drawing.Point]::new((S 10), (S 8))
$progress.Size = [System.Drawing.Size]::new((S 240), (S 18))
$progress.MarqueeAnimationSpeed = 30

$lblStatus = New-Object System.Windows.Forms.Label
$lblStatus.AutoSize = $false; $lblStatus.AutoEllipsis = $true; $lblStatus.TextAlign = 'MiddleLeft'
$lblEta = New-Object System.Windows.Forms.Label
$lblEta.AutoSize = $false; $lblEta.TextAlign = 'MiddleLeft'
$lblEta.Font = New-Object System.Drawing.Font('Segoe UI Semibold', 9)
$lblEta.ForeColor = $cAccent
$lblEta.Location = [System.Drawing.Point]::new((S 258), (S 6))
$lblEta.Size = [System.Drawing.Size]::new((S 290), (S 22))

$lblStatus.Location = [System.Drawing.Point]::new((S 552), (S 6))
$lblStatus.Size = [System.Drawing.Size]::new($statusPanel.Width - (S 940), (S 22))
$lblStatus.Anchor = 'Top, Left, Right'
$lblStatus.Text = 'Prêt.'

$lblTotal = New-Object System.Windows.Forms.Label
$lblTotal.AutoSize = $false; $lblTotal.TextAlign = 'MiddleRight'
$lblTotal.Font = New-Object System.Drawing.Font('Segoe UI Semibold', 9.5)
$lblTotal.Size = [System.Drawing.Size]::new((S 370), (S 22))
$lblTotal.Location = [System.Drawing.Point]::new($statusPanel.Width - (S 380), (S 6))
$lblTotal.Anchor = 'Top, Right'

$statusPanel.Controls.AddRange(@($progress, $lblEta, $lblStatus, $lblTotal))

# --- Onglets
$tabs = New-Object System.Windows.Forms.TabControl
$tabs.Dock = 'Fill'
$tabs.Padding = [System.Drawing.Point]::new((S 14), (S 5))
$tabClean = New-Object System.Windows.Forms.TabPage; $tabClean.Text = 'Nettoyage'
$tabLarge = New-Object System.Windows.Forms.TabPage; $tabLarge.Text = 'Gros fichiers'
$tabMap   = New-Object System.Windows.Forms.TabPage; $tabMap.Text = 'Carte du disque'
foreach ($t in $tabClean, $tabMap, $tabLarge) {
    $t.BackColor = [System.Drawing.Color]::White
    $t.Padding = [System.Windows.Forms.Padding]::new((S 8))
}
$tabs.TabPages.AddRange(@($tabClean, $tabMap, $tabLarge))

# ============ Onglet Nettoyage
$bar1 = New-Flow 44
$btnScan     = New-Btn 'Analyser' 110
$btnClean    = New-Btn 'Nettoyer' 130 -Primary
$btnCancel   = New-Btn 'Annuler' 90
$btnCancel.Enabled = $false
$btnRec      = New-Btn 'Recommandé' 110
$btnAll      = New-Btn 'Tout' 70
$btnNone     = New-Btn 'Aucun' 70
$btnSchedule = New-Btn 'Planifier...' 110
$btnLog      = New-Btn 'Journal' 80
$bar1.Controls.AddRange(@($btnScan, $btnClean, $btnCancel, (New-Lbl '   Sélection :'), $btnRec, $btnAll, $btnNone,
    (New-Lbl '   '), $btnSchedule, $btnLog))

$bar2 = New-Flow 32
$chkAge = New-Object System.Windows.Forms.CheckBox
$chkAge.Text = 'Conserver les fichiers temporaires de moins de 24 h (recommandé)'
$chkAge.Checked = $true; $chkAge.AutoSize = $true
$chkAge.Margin = [System.Windows.Forms.Padding]::new((S 6), (S 4), (S 20), 0)
$chkRestore = New-Object System.Windows.Forms.CheckBox
$chkRestore.Text = 'Créer un point de restauration avant le nettoyage'
$chkRestore.AutoSize = $true; $chkRestore.Enabled = $IsAdmin
$chkRestore.Margin = [System.Windows.Forms.Padding]::new((S 6), (S 4), (S 20), 0)
$chkReset = New-Object System.Windows.Forms.CheckBox
$chkReset.Text = 'DISM approfondi (/ResetBase)'
$chkReset.AutoSize = $true; $chkReset.Enabled = $IsAdmin
$chkReset.Margin = [System.Windows.Forms.Padding]::new((S 6), (S 4), (S 20), 0)
$tip = New-Object System.Windows.Forms.ToolTip
$tip.SetToolTip($chkReset, 'Libère davantage d''espace, mais les mises à jour déjà installées ne pourront plus être désinstallées.')
$bar2.Controls.AddRange(@($chkAge, $chkRestore, $chkReset))

$split = New-Object System.Windows.Forms.SplitContainer
$split.Dock = 'Fill'; $split.Orientation = 'Horizontal'

$lv = New-Object System.Windows.Forms.ListView
$lv.View = 'Details'; $lv.CheckBoxes = $true; $lv.FullRowSelect = $true; $lv.Dock = 'Fill'
$lv.ShowItemToolTips = $true; $lv.HideSelection = $false
[void]$lv.Columns.Add('Élément', (S 310))
[void]$lv.Columns.Add('Taille', (S 100), [System.Windows.Forms.HorizontalAlignment]::Right)
[void]$lv.Columns.Add('Fichiers', (S 80), [System.Windows.Forms.HorizontalAlignment]::Right)
[void]$lv.Columns.Add('Description', (S 560))

$lvGroups = @{}
foreach ($c in $Categories) {
    if (-not $lvGroups.ContainsKey($c.Group)) {
        $grp = New-Object System.Windows.Forms.ListViewGroup($c.Group, $c.Group)
        [void]$lv.Groups.Add($grp); $lvGroups[$c.Group] = $grp
    }
}
$itemsById = @{}
foreach ($c in $Categories) {
    $it = New-Object System.Windows.Forms.ListViewItem($c.Name)
    [void]$it.SubItems.Add('—'); [void]$it.SubItems.Add(''); [void]$it.SubItems.Add($c.Desc)
    $it.Group = $lvGroups[$c.Group]; $it.Tag = $c; $it.ToolTipText = $c.Desc
    if ($c.Admin -and -not $IsAdmin) {
        $it.ForeColor = [System.Drawing.Color]::Gray
        $it.SubItems[3].Text = '[Administrateur requis] ' + $c.Desc
    } else {
        $it.Checked = [bool]$c.Default
    }
    [void]$lv.Items.Add($it); $itemsById[$c.Id] = $it
}

$log = New-Object System.Windows.Forms.RichTextBox
$log.Dock = 'Fill'; $log.ReadOnly = $true; $log.BorderStyle = 'None'
$log.Font = New-Object System.Drawing.Font('Consolas', 9)
$log.BackColor = [System.Drawing.Color]::FromArgb(250, 251, 252)

$split.Panel1.Controls.Add($lv)
$split.Panel2.Controls.Add($log)

$tabClean.Controls.Add($split)
$tabClean.Controls.Add($bar2)
$tabClean.Controls.Add($bar1)

# ============ Onglet Gros fichiers
$bar3 = New-Flow 44
$txtRoot = New-Object System.Windows.Forms.TextBox
$txtRoot.Width = S 360; $txtRoot.Text = "$env:SystemDrive\"
$txtRoot.Margin = [System.Windows.Forms.Padding]::new((S 3), (S 7), (S 3), 0)
$btnBrowse = New-Btn 'Parcourir...' 100
$numMin = New-Object System.Windows.Forms.NumericUpDown
$numMin.Minimum = 1; $numMin.Maximum = 1000000; $numMin.Value = 500; $numMin.Width = S 80
$numMin.Increment = 100; $numMin.ThousandsSeparator = $true
$numMin.Margin = [System.Windows.Forms.Padding]::new((S 3), (S 7), (S 3), 0)
$btnFind = New-Btn 'Rechercher' 110 -Primary
$btnCancel2 = New-Btn 'Annuler' 90
$btnCancel2.Enabled = $false
$bar3.Controls.AddRange(@((New-Lbl 'Dossier :'), $txtRoot, $btnBrowse, (New-Lbl '  Taille minimale :'), $numMin,
    (New-Lbl 'Mo'), $btnFind, $btnCancel2))

$lv2 = New-Object System.Windows.Forms.ListView
$lv2.View = 'Details'; $lv2.FullRowSelect = $true; $lv2.MultiSelect = $true; $lv2.Dock = 'Fill'; $lv2.HideSelection = $false
[void]$lv2.Columns.Add('Taille', (S 100), [System.Windows.Forms.HorizontalAlignment]::Right)
[void]$lv2.Columns.Add('Modifié le', (S 140))
[void]$lv2.Columns.Add('Chemin', (S 760))

$bar4 = New-Flow 44 'Bottom'
$btnOpen    = New-Btn 'Ouvrir l''emplacement' 160
$btnRecycle = New-Btn 'Envoyer à la corbeille' 170
$btnKill    = New-Btn 'Supprimer définitivement' 180
$lblLarge   = New-Lbl 'Choisissez un dossier puis cliquez sur « Rechercher ».'
$bar4.Controls.AddRange(@($btnOpen, $btnRecycle, $btnKill, $lblLarge))

$tabLarge.Controls.Add($lv2)
$tabLarge.Controls.Add($bar4)
$tabLarge.Controls.Add($bar3)

# ============ Onglet Carte du disque
$bar5 = New-Flow 44
$txtMapRoot = New-Object System.Windows.Forms.TextBox
$txtMapRoot.Width = S 300; $txtMapRoot.Text = "$env:SystemDrive\"
$txtMapRoot.Margin = [System.Windows.Forms.Padding]::new((S 3), (S 7), (S 3), 0)
$btnMapBrowse = New-Btn 'Parcourir...' 100
$btnMap       = New-Btn 'Analyser' 110 -Primary
$btnCancel3   = New-Btn 'Annuler' 90
$btnCancel3.Enabled = $false
$btnUp        = New-Btn 'Remonter' 100
$btnMapOpen   = New-Btn 'Ouvrir dans l''Explorateur' 190
$bar5.Controls.AddRange(@((New-Lbl 'Dossier ou disque :'), $txtMapRoot, $btnMapBrowse, $btnMap, $btnCancel3,
    (New-Lbl '   '), $btnUp, $btnMapOpen))

$bar6 = New-Flow 30
$lblCrumb = New-Lbl ''
$lblCrumb.Font = New-Object System.Drawing.Font('Segoe UI Semibold', 9.5)
$lblCrumb.Margin = [System.Windows.Forms.Padding]::new((S 6), (S 4), (S 2), 0)
$lblHint = New-Lbl 'Clic : ouvrir un dossier   ·   Clic droit : remonter   ·   Survol : détails'
$lblHint.ForeColor = [System.Drawing.Color]::Gray
$lblHint.Margin = [System.Windows.Forms.Padding]::new((S 18), (S 5), (S 2), 0)
$bar6.Controls.AddRange(@($lblCrumb, $lblHint))

$treemap = New-Object DCTreemap
$treemap.Dock = 'Fill'

$tabMap.Controls.Add($treemap)
$tabMap.Controls.Add($bar6)
$tabMap.Controls.Add($bar5)

$form.Controls.Add($tabs)
$form.Controls.Add($statusPanel)
$form.Controls.Add($header)

# ------------------------------------------------------------------ Fonctions UI
function Write-Log([string]$Text, [string]$Color = 'Black') {
    $line = '[{0:HH:mm:ss}] {1}' -f (Get-Date), $Text
    $log.SelectionStart = $log.TextLength; $log.SelectionLength = 0
    $log.SelectionColor = [System.Drawing.Color]::FromName($Color)
    $log.AppendText($line + "`r`n")
    $log.SelectionColor = $log.ForeColor
    $log.ScrollToCaret()
    try { Add-Content -LiteralPath $LogFile -Value $line -Encoding UTF8 } catch { }
}

function Get-FreeSpace {
    try { return (New-Object System.IO.DriveInfo($env:SystemDrive)).AvailableFreeSpace } catch { return [long]0 }
}

function Update-Drive {
    try {
        $d = New-Object System.IO.DriveInfo($env:SystemDrive)
        $pct = [int](100 * ($d.TotalSize - $d.TotalFreeSpace) / $d.TotalSize)
        $lblDrive.Text = 'Disque {0}   {1} libres sur {2}   ({3} % utilisé)' -f $d.Name.TrimEnd('\'),
            [DCCore]::Fmt($d.AvailableFreeSpace), [DCCore]::Fmt($d.TotalSize), $pct
        $barDrive.Value = [Math]::Max(0, [Math]::Min(100, $pct))
    } catch { }
}

function Update-Total {
    if ($script:sizes.Count -eq 0) { $lblTotal.Text = ''; return }
    $sel = [long]0; $all = [long]0
    foreach ($it in $lv.Items) {
        $id = $it.Tag.Id
        if ($script:sizes.ContainsKey($id) -and $script:sizes[$id] -gt 0) {
            $all += $script:sizes[$id]
            if ($it.Checked) { $sel += $script:sizes[$id] }
        }
    }
    $lblTotal.Text = 'Sélection : {0}   |   Récupérable : {1}' -f [DCCore]::Fmt($sel), [DCCore]::Fmt($all)
}

function Get-Opts {
    return @{ TempAge = $chkAge.Checked; RestorePoint = ($chkRestore.Checked -and $IsAdmin); AppName = $AppName
              ResetBase = ($chkReset.Checked -and $IsAdmin); Sizes = $script:sizes.Clone(); AnalyzeDism = $false }
}

function Set-Busy([bool]$b) {
    $script:busy = $b
    foreach ($ctl in @($btnScan, $btnClean, $btnRec, $btnAll, $btnNone, $btnSchedule, $btnFind, $btnBrowse,
                       $btnRecycle, $btnKill, $chkAge, $btnMap, $btnMapBrowse)) { $ctl.Enabled = -not $b }
    $chkRestore.Enabled = (-not $b) -and $IsAdmin
    $chkReset.Enabled = (-not $b) -and $IsAdmin
    $btnCancel.Enabled = $b; $btnCancel2.Enabled = $b; $btnCancel3.Enabled = $b
    if ($b) { $form.Cursor = [System.Windows.Forms.Cursors]::AppStarting }
    else {
        $form.Cursor = [System.Windows.Forms.Cursors]::Default
        $progress.Style = 'Blocks'; $progress.Value = 0
        $lblEta.Text = 'Terminé en ' + (Format-Duration ([DateTime]::Now - $script:jobStart).TotalSeconds)
        $lblStatus.Text = 'Prêt.'
    }
}

function Start-Worker($Mode, $Cats, $Opts, [scriptblock]$OnDone) {
    [DCCore]::Cancel = $false
    $sync.Progress = 0; $sync.Status = 'Démarrage...'; $sync.ShowCurrent = $false
    $sync.TotalWeight = 0.0; $sync.DoneWeight = 0.0; $sync.CurWeight = 0.0; $sync.CurKind = 'none'
    [DCCore]::ResetCounters()
    $script:jobStart = [DateTime]::Now; $script:etaSmooth = -1.0
    $lblEta.Text = ''; $progress.Value = 0
    $rs = [runspacefactory]::CreateRunspace()
    $rs.ApartmentState = 'STA'; $rs.ThreadOptions = 'ReuseThread'
    $rs.Open()
    $rs.SessionStateProxy.SetVariable('sync', $sync)
    $ps = [powershell]::Create(); $ps.Runspace = $rs
    [void]$ps.AddScript($Worker.ToString()).AddArgument($Mode).AddArgument($Cats).AddArgument($Opts)
    Set-Busy $true
    $script:job = @{ PS = $ps; RS = $rs; Handle = $ps.BeginInvoke(); OnDone = $OnDone }
}

function Fill-Large($items) {
    $lv2.BeginUpdate(); $lv2.Items.Clear(); $total = [long]0
    foreach ($f in $items) {
        $it = New-Object System.Windows.Forms.ListViewItem([DCCore]::Fmt($f.Size))
        [void]$it.SubItems.Add($f.Modified.ToString('g'))
        [void]$it.SubItems.Add($f.Path)
        $it.Tag = $f.Path
        [void]$lv2.Items.Add($it); $total += $f.Size
    }
    $lv2.EndUpdate()
    $lblLarge.Text = '{0} fichier(s), {1} au total. Double-clic pour ouvrir l''emplacement.' -f $lv2.Items.Count, [DCCore]::Fmt($total)
}

function Read-Queue {
    $m = $null
    while ($sync.Q.TryDequeue([ref]$m)) {
        switch ($m.T) {
            'log' { Write-Log $m.Text $m.Color }
            'item' {
                $it = $itemsById[$m.Id]
                if ($it) {
                    if ($m.Bytes -lt 0) { $it.SubItems[1].Text = '—'; $it.SubItems[2].Text = '' }
                    else {
                        $prefix = if ($m.Dism) { '≈ ' } else { '' }
                        $it.SubItems[1].Text = $prefix + [DCCore]::Fmt($m.Bytes)
                        $it.SubItems[2].Text = if ($m.FilesText) { $m.FilesText } else { '{0:N0}' -f $m.Files }
                        $script:sizes[$m.Id] = [long]$m.Bytes
                    }
                    if ($m.Dism) { $script:dismInfo = @{ Bytes = $m.Bytes; Text = $it.SubItems[1].Text; Files = $it.SubItems[2].Text } }
                }
                Update-Total
            }
            'cleaned' {
                $it = $itemsById[$m.Id]; if ($it) { $it.SubItems[1].Text = 'Nettoyé' }
                if ($m.Id -eq 'dism') { $script:dismInfo = $null }
            }
            'total'   { $script:lastFreed = [long]$m.Bytes }
            'large'   { Fill-Large $m.Items }
            'map'     {
                $treemap.SetRoot($m.Tree)
                if ($m.Tree) { Write-Log ('Carte du disque : {0} analysés ({1:N0} fichiers).' -f [DCCore]::Fmt($m.Tree.Size), $m.Tree.Files) 'DarkBlue' }
            }
        }
    }
}

function Complete-Job {
    $j = $script:job; $script:job = $null
    try { [void]$j.PS.EndInvoke($j.Handle) } catch { Write-Log "Erreur : $($_.Exception.Message)" 'Red' }
    foreach ($e in $j.PS.Streams.Error) { Write-Log "Erreur : $e" 'Red' }
    $j.PS.Dispose(); $j.RS.Close(); $j.RS.Dispose()
    Set-Busy $false
    if ($j.OnDone) { & $j.OnDone }
}

function Format-Duration([double]$sec) {
    $sec = [Math]::Max(0, [Math]::Round($sec))
    if ($sec -lt 60) { return '{0} s' -f $sec }
    if ($sec -lt 3600) { return '{0} min {1:00} s' -f [Math]::Floor($sec / 60), ($sec % 60) }
    return '{0} h {1:00} min' -f [Math]::Floor($sec / 3600), [Math]::Floor(($sec % 3600) / 60)
}

function Update-Progress {
    $elapsed = ([DateTime]::Now - $script:jobStart).TotalSeconds
    if ($sync.TotalWeight -le 0) {
        # recherche de gros fichiers : pas de total connu à l'avance
        $lblEta.Text = 'Écoulé {0}  ·  {1:N0} dossiers' -f (Format-Duration $elapsed), [DCCore]::GetDirs()
        return
    }
    $cur = 0.0
    switch ($sync.CurKind) {
        'bytes' { $cur = [Math]::Min([double][DCCore]::GetProcessed(), $sync.CurWeight * 0.97) }
        'dism'  { $cur = $sync.CurWeight * [DCCore]::DismPercent / 100.0 }
        'count' { $cur = $sync.CurWeight * 0.5 }
    }
    $f = [Math]::Min(0.999, ($sync.DoneWeight + $cur) / $sync.TotalWeight)
    $progress.Value = [int][Math]::Round(100 * $f)
    $txt = '{0} %  ·  écoulé {1}' -f [int][Math]::Floor(100 * $f), (Format-Duration $elapsed)
    if ($f -ge 0.03 -and $elapsed -ge 3) {
        $eta = $elapsed * (1 - $f) / $f
        if ($script:etaSmooth -lt 0) { $script:etaSmooth = $eta } else { $script:etaSmooth = 0.85 * $script:etaSmooth + 0.15 * $eta }
        $txt += '  ·  reste ≈ ' + (Format-Duration $script:etaSmooth)
    } else {
        $txt += '  ·  estimation...'
    }
    $lblEta.Text = $txt
}

function Get-ExpectedBytes([string]$Root) {
    try {
        $full = [System.IO.Path]::GetFullPath($Root)
        $drv = [System.IO.Path]::GetPathRoot($full)
        if ($full.TrimEnd('\') -eq $drv.TrimEnd('\')) {
            $d = New-Object System.IO.DriveInfo($drv)
            return [long]($d.TotalSize - $d.TotalFreeSpace)
        }
    } catch { }
    return [long]0
}

function Update-Crumb {
    $n = $treemap.Current
    if (-not $n) { $lblCrumb.Text = ''; return }
    $parts = @(); $x = $n
    while ($x) { $parts = @($x.Name) + $parts; $x = $x.Parent }
    $lblCrumb.Text = ($parts -join '  ›  ') + '     ' + [DCCore]::Fmt($n.Size) + ('  ·  {0:N0} fichiers' -f $n.Files)
    $btnUp.Enabled = [bool]$n.Parent
}

function Start-Scan {
    $script:sizes = @{}
    $analyzeDism = $IsAdmin -and -not $script:dismInfo
    foreach ($it in $lv.Items) {
        if ($it.Tag.Kind -eq 'dism' -and -not $analyzeDism) {
            if ($script:dismInfo) {
                $it.SubItems[1].Text = $script:dismInfo.Text; $it.SubItems[2].Text = $script:dismInfo.Files
                if ($script:dismInfo.Bytes -gt 0) { $script:sizes['dism'] = $script:dismInfo.Bytes }
            }
            continue
        }
        $it.SubItems[1].Text = '...'; $it.SubItems[2].Text = ''
    }
    Update-Total
    Write-Log 'Analyse en cours...' 'Gray'
    if ($analyzeDism) { Write-Log 'Estimation de l''espace récupérable dans WinSxS par DISM (1 à 3 min, une fois par session)...' 'Gray' }
    $opts = Get-Opts; $opts.AnalyzeDism = $analyzeDism
    Start-Worker 'scan' @($Categories) $opts { Update-Total; Update-Drive }
}

# ------------------------------------------------------------------ Événements
$lv.Add_ItemCheck({
    param($s, $e)
    if ($script:busy) { $e.NewValue = $e.CurrentValue; return }
    $c = $lv.Items[$e.Index].Tag
    if ($c.Admin -and -not $IsAdmin -and $e.NewValue -eq 'Checked') { $e.NewValue = 'Unchecked' }
})
$lv.Add_ItemChecked({ Update-Total })

$btnScan.Add_Click({ Start-Scan })

$btnRec.Add_Click({  foreach ($it in $lv.Items) { $it.Checked = [bool]$it.Tag.Default } })
$btnAll.Add_Click({  foreach ($it in $lv.Items) { $it.Checked = $true } })
$btnNone.Add_Click({ foreach ($it in $lv.Items) { $it.Checked = $false } })

$cancelAction = { [DCCore]::Cancel = $true; $lblStatus.Text = 'Annulation en cours...' }
$btnCancel.Add_Click($cancelAction)
$btnCancel2.Add_Click($cancelAction)

$btnLog.Add_Click({ if (Test-Path -LiteralPath $LogFile) { Start-Process notepad.exe -ArgumentList "`"$LogFile`"" } })

$btnClean.Add_Click({
    $sel = @($lv.CheckedItems | ForEach-Object { $_.Tag })
    if ($sel.Count -eq 0) { [void](MsgBox 'Aucun élément sélectionné.'); return }

    $est = [long]0
    foreach ($c in $sel) { if ($script:sizes.ContainsKey($c.Id) -and $script:sizes[$c.Id] -gt 0) { $est += $script:sizes[$c.Id] } }
    $warn = ''
    if ($sel | Where-Object { $_.Kind -eq 'recycle' }) { $warn += "`n• La Corbeille sera vidée définitivement." }
    if ($sel | Where-Object { $_.Kind -eq 'winold' })  { $warn += "`n• Le retour à la version précédente de Windows ne sera plus possible." }
    if ($sel | Where-Object { $_.Kind -eq 'dism' })    {
        $warn += "`n• DISM peut prendre de 5 à 30 minutes."
        if ($chkReset.Checked) { $warn += "`n• /ResetBase : les mises à jour installées ne pourront plus être désinstallées." }
    }
    $msg = "Nettoyer $($sel.Count) élément(s)"
    if ($est -gt 0) { $msg += " (environ $([DCCore]::Fmt($est)))" }
    $msg += " ?$warn"
    if ((MsgBox $msg 'YesNo' 'Question') -ne 'Yes') { return }

    $procNames = @($sel | ForEach-Object { $_.Procs } | Where-Object { $_ } | Select-Object -Unique)
    if ($procNames.Count -gt 0) {
        $running = @(Get-Process -Name $procNames -ErrorAction SilentlyContinue)
        if ($running.Count -gt 0) {
            $names = ($running | Select-Object -ExpandProperty ProcessName -Unique) -join ', '
            $ans = MsgBox ("Ces applications sont ouvertes : $names`n`nLes fermer pour un nettoyage complet ?`n" +
                           "(Non = continuer : leurs fichiers verrouillés seront ignorés)") 'YesNoCancel' 'Warning'
            if ($ans -eq 'Cancel') { return }
            if ($ans -eq 'Yes') {
                foreach ($p in $running) { try { [void]$p.CloseMainWindow() } catch { } }
                Start-Sleep -Seconds 3
                Get-Process -Name $procNames -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue
                Start-Sleep -Milliseconds 800
            }
        }
    }

    $script:freeBefore = Get-FreeSpace
    $script:lastFreed = [long]0
    Write-Log "Nettoyage de $($sel.Count) élément(s)..." 'DarkBlue'
    Start-Worker 'clean' $sel (Get-Opts) {
        $gain = (Get-FreeSpace) - $script:freeBefore
        Write-Log ('TERMINÉ : {0} supprimés. Espace libre gagné sur {1} : {2}' -f [DCCore]::Fmt($script:lastFreed),
            $env:SystemDrive, [DCCore]::Fmt([Math]::Max(0, $gain))) 'Green'
        Update-Drive
        Start-Scan
    }
})

$btnSchedule.Add_Click({
    if (-not $IsAdmin) { [void](MsgBox 'La planification nécessite les droits administrateur.' 'OK' 'Warning'); return }
    $taskName = 'DiskCleaner Pro - nettoyage hebdomadaire'
    $existing = Get-ScheduledTask -TaskName $taskName -ErrorAction SilentlyContinue
    if ($existing) {
        if ((MsgBox "Un nettoyage automatique est déjà planifié.`n`nVoulez-vous le supprimer ?" 'YesNo' 'Question') -eq 'Yes') {
            Unregister-ScheduledTask -TaskName $taskName -Confirm:$false
            Write-Log 'Nettoyage automatique supprimé.' 'DarkOrange'
        }
        return
    }
    $q = "Planifier un nettoyage automatique chaque dimanche à 12:00 ?`n`n" +
         "Seuls les éléments « recommandés » sont nettoyés, sans interface (ni Corbeille, ni DISM, ni Windows.old).`n" +
         "Journal : $LogFile`n`nNe déplacez pas le programme après la planification."
    if ((MsgBox $q 'YesNo' 'Question') -ne 'Yes') { return }
    try {
        if ($IsExe) {
            $action = New-ScheduledTaskAction -Execute $SelfPath -Argument '-Auto'
        } else {
            $action = New-ScheduledTaskAction -Execute 'powershell.exe' `
                        -Argument "-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File `"$SelfPath`" -Auto"
        }
        $trigger   = New-ScheduledTaskTrigger -Weekly -DaysOfWeek Sunday -At '12:00'
        $principal = New-ScheduledTaskPrincipal -UserId ([Security.Principal.WindowsIdentity]::GetCurrent().Name) `
                        -LogonType Interactive -RunLevel Highest
        $settings  = New-ScheduledTaskSettingsSet -StartWhenAvailable -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries `
                        -ExecutionTimeLimit (New-TimeSpan -Hours 2)
        Register-ScheduledTask -TaskName $taskName -Action $action -Trigger $trigger -Principal $principal -Settings $settings -Force | Out-Null
        Write-Log 'Nettoyage automatique planifié chaque dimanche à 12:00.' 'Green'
    } catch {
        Write-Log "Impossible de planifier : $($_.Exception.Message)" 'Red'
    }
})

# --- Gros fichiers
$btnBrowse.Add_Click({
    $d = New-Object System.Windows.Forms.FolderBrowserDialog
    $d.Description = 'Dossier à analyser'
    if (Test-Path -LiteralPath $txtRoot.Text) { $d.SelectedPath = $txtRoot.Text }
    if ($d.ShowDialog($form) -eq 'OK') { $txtRoot.Text = $d.SelectedPath }
})

$btnFind.Add_Click({
    if (-not (Test-Path -LiteralPath $txtRoot.Text -PathType Container)) { [void](MsgBox 'Dossier introuvable.' 'OK' 'Warning'); return }
    $lv2.Items.Clear(); $lblLarge.Text = 'Recherche en cours...'
    $expected = Get-ExpectedBytes $txtRoot.Text
    if ($expected -le 0) { $progress.Style = 'Marquee' }
    $opts = @{ Root = $txtRoot.Text; MinBytes = ([long]$numMin.Value * 1MB); Expected = $expected }
    Start-Worker 'large' @() $opts { }
})

$openLocation = {
    if ($lv2.SelectedItems.Count -gt 0) {
        Start-Process explorer.exe -ArgumentList "/select,`"$($lv2.SelectedItems[0].Tag)`""
    }
}
$btnOpen.Add_Click($openLocation)
$lv2.Add_DoubleClick($openLocation)

function Remove-SelectedLarge([bool]$Permanent) {
    $sel = @($lv2.SelectedItems)
    if ($sel.Count -eq 0) { return }
    if ($Permanent) {
        $q = "Supprimer DÉFINITIVEMENT $($sel.Count) fichier(s) ?`n`nCette action est irréversible."
        if ((MsgBox $q 'YesNo' 'Warning') -ne 'Yes') { return }
    } else {
        $q = "Envoyer $($sel.Count) fichier(s) à la corbeille ?`n`n(L'espace sera réellement libéré en vidant la corbeille.)"
        if ((MsgBox $q 'YesNo' 'Question') -ne 'Yes') { return }
    }
    $mode = if ($Permanent) { 'DeletePermanently' } else { 'SendToRecycleBin' }
    foreach ($it in $sel) {
        try {
            [Microsoft.VisualBasic.FileIO.FileSystem]::DeleteFile([string]$it.Tag, 'OnlyErrorDialogs', $mode)
            Write-Log ('Supprimé ({0}) : {1}' -f $(if ($Permanent) { 'définitif' } else { 'corbeille' }), $it.Tag) 'Green'
            $lv2.Items.Remove($it)
        } catch {
            Write-Log "Impossible de supprimer $($it.Tag) : $($_.Exception.Message)" 'Red'
        }
    }
    Update-Drive
}
$btnRecycle.Add_Click({ Remove-SelectedLarge $false })
$btnKill.Add_Click({ Remove-SelectedLarge $true })

# --- Carte du disque
$btnMapBrowse.Add_Click({
    $d = New-Object System.Windows.Forms.FolderBrowserDialog
    $d.Description = 'Dossier ou disque à cartographier'
    if (Test-Path -LiteralPath $txtMapRoot.Text) { $d.SelectedPath = $txtMapRoot.Text }
    if ($d.ShowDialog($form) -eq 'OK') { $txtMapRoot.Text = $d.SelectedPath }
})
$btnMap.Add_Click({
    if (-not (Test-Path -LiteralPath $txtMapRoot.Text -PathType Container)) { [void](MsgBox 'Dossier introuvable.' 'OK' 'Warning'); return }
    $expected = Get-ExpectedBytes $txtMapRoot.Text
    if ($expected -le 0) { $progress.Style = 'Marquee' }
    $treemap.EmptyText = 'Analyse en cours...'
    $treemap.SetRoot($null)
    Write-Log "Carte du disque : analyse de $($txtMapRoot.Text)..." 'Gray'
    Start-Worker 'map' @() @{ Root = [System.IO.Path]::GetFullPath($txtMapRoot.Text); Expected = $expected } {
        $treemap.EmptyText = 'Choisissez un dossier ou un disque, puis cliquez sur « Analyser ».'
        $treemap.Invalidate()
    }
})
$btnCancel3.Add_Click($cancelAction)
$btnUp.Add_Click({ $treemap.GoUp() })
$btnMapOpen.Add_Click({
    $n = $treemap.Current
    if ($n) { Start-Process explorer.exe -ArgumentList "`"$($n.Path)`"" }
})
$treemap.Add_NodeChanged({ Update-Crumb })
$btnUp.Enabled = $false

# --- Minuterie : remonte les messages du travailleur vers l'interface
$timer = New-Object System.Windows.Forms.Timer
$timer.Interval = 150
$timer.Add_Tick({
    Read-Queue
    if ($script:job) {
        if ($sync.ShowCurrent) { $lblStatus.Text = 'Analyse : ' + [DCCore]::Current } else { $lblStatus.Text = $sync.Status }
        if ($sync.CurKind -eq 'dism') { $lblStatus.Text = $sync.Status + $(if ([DCCore]::DismPercent -gt 0) { ' (' + [DCCore]::DismPercent + ' %)' } else { '' }) }
        Update-Progress
        if ($script:job.Handle.IsCompleted) { Read-Queue; Complete-Job }
    }
})

$form.Add_Shown({
    $split.SplitterDistance = [int]($split.Height * 0.66)
    if ($SelfTest) { return }
    Update-Drive
    Write-Log "$AppName $AppVersion démarré." 'DarkBlue'
    if (-not $IsAdmin) { Write-Log 'Mode limité : les éléments grisés nécessitent les droits administrateur.' 'DarkOrange' }
    $timer.Start()
    Start-Scan
})
$form.Add_FormClosing({ if ($script:job) { [DCCore]::Cancel = $true }; $timer.Stop() })

if ($SelfTest) {
    try {
        $form.Show()
        [System.Windows.Forms.Application]::DoEvents()
        Test-Check ($lv.Items.Count -eq $Categories.Count) 'Interface : construction'

        # vraie analyse affichée dans l'interface
        & $Worker 'scan' $Categories @{ TempAge = $true; AnalyzeDism = $false; Sizes = @{} }
        Read-Queue; Update-Drive
        $sync.TotalWeight = 100.0; $sync.DoneWeight = 38.0; $sync.CurKind = 'none'
        $script:jobStart = [DateTime]::Now.AddSeconds(-52); Update-Progress
        $lblStatus.Text = 'Capture automatique (autotest)'
        [System.Windows.Forms.Application]::DoEvents()
        $bmp = New-Object System.Drawing.Bitmap($form.Width, $form.Height)
        $form.DrawToBitmap($bmp, [System.Drawing.Rectangle]::new(0, 0, $form.Width, $form.Height))
        $bmp.Save((Join-Path $SelfDir 'capture-nettoyage.png'), [System.Drawing.Imaging.ImageFormat]::Png); $bmp.Dispose()

        # carte du disque sur le dossier Windows
        $tabs.SelectedTab = $tabMap
        $demo = [DCCore]::BuildTree($env:windir)
        $treemap.SetRoot($demo)
        [System.Windows.Forms.Application]::DoEvents()
        Test-Check ($demo.Size -gt 0 -and $lblCrumb.Text.Length -gt 0) "Interface : carte du disque ($([DCCore]::Fmt($demo.Size)))"
        $bmp = New-Object System.Drawing.Bitmap($form.Width, $form.Height)
        $form.DrawToBitmap($bmp, [System.Drawing.Rectangle]::new(0, 0, $form.Width, $form.Height))
        $bmp.Save((Join-Path $SelfDir 'capture-carte.png'), [System.Drawing.Imaging.ImageFormat]::Png); $bmp.Dispose()
        $form.Close()
    } catch {
        Test-Check $false "Interface : $($_.Exception.Message)"
    }
    $form.Dispose()
    if ($script:fail -eq 0) { Write-Output 'AUTOTEST REUSSI' } else { Write-Output "AUTOTEST : $($script:fail) echec(s)" }
    exit $script:fail
}

[void]$form.ShowDialog()
$form.Dispose()
if ($script:job) { [Environment]::Exit(0) }
