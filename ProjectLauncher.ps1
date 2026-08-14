#Requires -Version 7.0
<#
.SYNOPSIS
  ProjectSystem Windows Forms launcher for create / archive / restore.
.PARAMETER SelfTest
  Load forms and controls, print GUI_LOAD_OK=1, exit without showing window.
  Does not move any real projects.
.PARAMETER SettingsPath
  V1 settings file. Defaults to %LOCALAPPDATA%\ProjectSystem\settings.json.
#>
[CmdletBinding()]
param(
    [switch]$SelfTest,
    [string]$ProjectsRoot = '',
    [string]$ProgramRoot = '',
    [string]$SettingsPath = ''
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

if (-not $ProgramRoot) {
    $ProgramRoot = $PSScriptRoot
}
if (-not $SettingsPath) {
    $localApplicationData = [Environment]::GetFolderPath([Environment+SpecialFolder]::LocalApplicationData)
    if ([string]::IsNullOrWhiteSpace($localApplicationData)) {
        throw '无法确定本地应用程序数据目录，未打开项目控件。'
    }
    $SettingsPath = Join-Path (Join-Path $localApplicationData 'ProjectSystem') 'settings.json'
}
$SettingsPath = [IO.Path]::GetFullPath($SettingsPath)

$modulePath = Join-Path $ProgramRoot 'ProjectSystem.psm1'
if (-not (Test-Path -LiteralPath $modulePath)) {
    if ($SelfTest) {
        Write-Error "MODULE_MISSING=$modulePath"
        exit 1
    }
    throw "找不到模块：$modulePath"
}
Import-Module $modulePath -Force

# The V1 state file is the sole startup authority. In particular, do not infer
# a root from legacy config.json or create a missing root before this check.
$projectState = Get-ProjectSystemState -SettingsPath $SettingsPath
if ($projectState.Mode -eq 'Ready') {
    $ProjectsRoot = [string]$projectState.ProjectRoot
}

Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
# Per-monitor DPI + ClearType-friendly defaults reduce soft/scaled WinForms chrome.
try {
    [void][System.Windows.Forms.Application]::SetHighDpiMode([System.Windows.Forms.HighDpiMode]::PerMonitorV2)
}
catch {
    # Older runtime: keep going; layout still works at system DPI.
}
[System.Windows.Forms.Application]::EnableVisualStyles()
try {
    [System.Windows.Forms.Application]::SetCompatibleTextRenderingDefault($false)
}
catch {
    # Already set in this process (re-entry / host reuse).
}

function Get-LauncherStateProblemSummary {
    param([AllowEmptyCollection()][object[]]$Problems)

    $summaries = [System.Collections.Generic.List[string]]::new()
    foreach ($problem in @($Problems)) {
        $summary = (([string]$problem) -replace '[\r\n]+', ' ').Trim()
        if ([string]::IsNullOrWhiteSpace($summary)) {
            continue
        }
        # State.Problems is intended for user-facing diagnostics. Keep the gate
        # concise and never turn a multi-line exception/stack into its main UI.
        if ($summary.Length -gt 360) {
            $summary = $summary.Substring(0, 357) + '...'
        }
        $summaries.Add($summary)
    }
    if ($summaries.Count -eq 0) {
        $summaries.Add('未提供额外的诊断原因。')
    }
    return $summaries.ToArray()
}

function Get-LauncherLegacyConfigCandidate {
    param([Parameter(Mandatory)][string]$ProgramRoot)

    $legacyConfigPath = Join-Path $ProgramRoot 'config.json'
    try {
        $item = Get-Item -LiteralPath $legacyConfigPath -Force -ErrorAction Stop
    }
    catch {
        return $null
    }
    if ($item -isnot [IO.FileInfo]) {
        return $null
    }
    try {
        $legacyConfig = Get-Content -LiteralPath $item.FullName -Raw -Encoding UTF8 -ErrorAction Stop | ConvertFrom-Json -ErrorAction Stop
    }
    catch {
        return [pscustomobject]@{
            ConfigPath = $item.FullName
            Candidate  = $null
            ParseError = $_.Exception.Message
        }
    }
    $candidate = $null
    $prop = $legacyConfig.PSObject.Properties['ProjectsRoot']
    if ($null -ne $prop -and -not [string]::IsNullOrWhiteSpace([string]$prop.Value)) {
        try {
            $candidate = [IO.Path]::GetFullPath([string]$prop.Value)
        }
        catch {
            $candidate = [string]$prop.Value
        }
    }
    return [pscustomobject]@{
        ConfigPath = $item.FullName
        Candidate  = $candidate
        ParseError = $null
    }
}

function New-LauncherStateGateForm {
    param(
        [Parameter(Mandatory)]$State,
        [Parameter(Mandatory)][string]$SettingsPath,
        $LegacyCandidateInfo = $null
    )

    # Legacy import is FirstRun-only. Blocked must never offer overwrite via old config.json.
    $hasLegacyCandidate = ($State.Mode -eq 'FirstRun') -and
        ($null -ne $LegacyCandidateInfo) -and
        (-not [string]::IsNullOrWhiteSpace([string]$LegacyCandidateInfo.Candidate))
    # Gate palette (self-contained: verification extracts this function standalone).
    if (-not ('ProjectSystemUi.RoundedButton' -as [type])) {
        $uiAsmRefs = @(
            [System.Windows.Forms.Control].Assembly.Location
            [System.Drawing.Graphics].Assembly.Location
            [System.Drawing.Color].Assembly.Location
            [System.ComponentModel.Component].Assembly.Location
        )
        $uiTypeSource = @'
using System;
using System.Drawing;
using System.Drawing.Drawing2D;
using System.Windows.Forms;

namespace ProjectSystemUi {
    public static class RoundHelper {
        public static GraphicsPath Rounded(Rectangle r, int radius) {
            GraphicsPath p = new GraphicsPath();
            int d = radius * 2;
            if (radius <= 0 || r.Width < d || r.Height < d) { p.AddRectangle(r); return p; }
            p.AddArc(r.X, r.Y, d, d, 180, 90);
            p.AddArc(r.Right - d, r.Y, d, d, 270, 90);
            p.AddArc(r.Right - d, r.Bottom - d, d, d, 0, 90);
            p.AddArc(r.X, r.Bottom - d, d, d, 90, 90);
            p.CloseFigure();
            return p;
        }
    }

    public sealed class ProjectListItem {
        public string Label { get; private set; }
        public string Key { get; private set; }
        public object Record { get; private set; }
        public bool IsArchived { get; private set; }

        public ProjectListItem(string label, string key, object record, bool isArchived) {
            Label = label ?? string.Empty;
            Key = key ?? string.Empty;
            Record = record;
            IsArchived = isArchived;
        }

        public override string ToString() { return Label; }
    }

    public sealed class ProjectListBox : ListBox {
        private SolidBrush backgroundBrush;
        private SolidBrush activeTextBrush;
        private SolidBrush archivedTextBrush;
        private SolidBrush selectionFillBrush;
        private SolidBrush selectionTextBrush;
        private StringFormat textFormat;
        private float scaleFactor = 1f;

        public Color ActiveTextColor { get; set; }
        public Color ArchivedTextColor { get; set; }
        public Color SelectionFillColor { get; set; }
        public Color SelectionTextColor { get; set; }
        public float ScaleFactor {
            get { return scaleFactor; }
            set { scaleFactor = value > 0f ? value : 1f; }
        }

        public ProjectListBox() {
            DrawMode = DrawMode.OwnerDrawFixed;
            IntegralHeight = false;
            ActiveTextColor = Color.FromArgb(17, 24, 39);
            ArchivedTextColor = Color.FromArgb(107, 114, 128);
            SelectionFillColor = Color.FromArgb(227, 235, 253);
            SelectionTextColor = Color.FromArgb(30, 64, 175);
            textFormat = new StringFormat();
            textFormat.Alignment = StringAlignment.Near;
            textFormat.LineAlignment = StringAlignment.Center;
            textFormat.Trimming = StringTrimming.EllipsisCharacter;
            textFormat.FormatFlags = StringFormatFlags.NoWrap;
            SetStyle(ControlStyles.AllPaintingInWmPaint | ControlStyles.OptimizedDoubleBuffer | ControlStyles.ResizeRedraw, true);
            DoubleBuffered = true;
        }

        private static void ReplaceBrush(ref SolidBrush brush, Color color) {
            if (brush != null && brush.Color == color) { return; }
            if (brush != null) { brush.Dispose(); }
            brush = new SolidBrush(color);
        }

        private void EnsureBrushes() {
            ReplaceBrush(ref backgroundBrush, BackColor);
            ReplaceBrush(ref activeTextBrush, ActiveTextColor);
            ReplaceBrush(ref archivedTextBrush, ArchivedTextColor);
            ReplaceBrush(ref selectionFillBrush, SelectionFillColor);
            ReplaceBrush(ref selectionTextBrush, SelectionTextColor);
        }

        public void DrawProjectItem(Graphics graphics, Rectangle bounds, int index, DrawItemState state) {
            if (graphics == null) { throw new ArgumentNullException("graphics"); }
            if (index < 0 || index >= Items.Count) { return; }

            EnsureBrushes();
            graphics.SmoothingMode = SmoothingMode.AntiAlias;
            graphics.PixelOffsetMode = PixelOffsetMode.HighQuality;
            graphics.TextRenderingHint = System.Drawing.Text.TextRenderingHint.ClearTypeGridFit;
            graphics.FillRectangle(backgroundBrush, bounds);

            ProjectListItem item = Items[index] as ProjectListItem;
            string text = item != null ? item.Label : Convert.ToString(Items[index]);
            bool selected = (state & DrawItemState.Selected) == DrawItemState.Selected;
            SolidBrush textBrush = (item != null && item.IsArchived) ? archivedTextBrush : activeTextBrush;

            if (selected) {
                int insetX = Math.Max(2, (int)(6f * scaleFactor));
                int insetY = Math.Max(1, (int)(3f * scaleFactor));
                Rectangle row = new Rectangle(
                    bounds.X + insetX,
                    bounds.Y + insetY,
                    Math.Max(0, bounds.Width - (2 * insetX) - 1),
                    Math.Max(0, bounds.Height - (2 * insetY) - 1));
                int radius = Math.Max(2, (int)(6f * scaleFactor));
                if (row.Width > 0 && row.Height > 0) {
                    using (GraphicsPath path = RoundHelper.Rounded(row, Math.Min(radius, Math.Min(row.Width, row.Height) / 2))) {
                        graphics.FillPath(selectionFillBrush, path);
                    }
                }
                textBrush = selectionTextBrush;
            }

            int textLeft = Math.Max(1, (int)(14f * scaleFactor));
            int textRight = Math.Max(1, (int)(20f * scaleFactor));
            Rectangle textBounds = new Rectangle(
                bounds.X + textLeft,
                bounds.Y,
                Math.Max(0, bounds.Width - textRight),
                bounds.Height);
            graphics.DrawString(text ?? string.Empty, Font, textBrush, textBounds, textFormat);
        }

        protected override void OnDrawItem(DrawItemEventArgs e) {
            DrawProjectItem(e.Graphics, e.Bounds, e.Index, e.State);
        }

        protected override void Dispose(bool disposing) {
            if (disposing) {
                if (backgroundBrush != null) { backgroundBrush.Dispose(); backgroundBrush = null; }
                if (activeTextBrush != null) { activeTextBrush.Dispose(); activeTextBrush = null; }
                if (archivedTextBrush != null) { archivedTextBrush.Dispose(); archivedTextBrush = null; }
                if (selectionFillBrush != null) { selectionFillBrush.Dispose(); selectionFillBrush = null; }
                if (selectionTextBrush != null) { selectionTextBrush.Dispose(); selectionTextBrush = null; }
                if (textFormat != null) { textFormat.Dispose(); textFormat = null; }
            }
            base.Dispose(disposing);
        }
    }

    public class RoundedButton : Button {
        public int CornerRadius { get; set; }
        public Color FillColor { get; set; }
        public Color HoverFillColor { get; set; }
        public Color PressFillColor { get; set; }
        public Color EdgeColor { get; set; }
        private bool hover;
        private bool press;
        public RoundedButton() {
            CornerRadius = 6;
            FillColor = Color.White;
            HoverFillColor = Color.FromArgb(243, 246, 255);
            PressFillColor = Color.FromArgb(226, 236, 253);
            EdgeColor = Color.FromArgb(208, 213, 219);
            FlatStyle = FlatStyle.Flat;
            FlatAppearance.BorderSize = 0;
            SetStyle(ControlStyles.AllPaintingInWmPaint | ControlStyles.UserPaint | ControlStyles.OptimizedDoubleBuffer | ControlStyles.ResizeRedraw, true);
            UseCompatibleTextRendering = false;
        }
        protected override void OnMouseEnter(EventArgs e) { hover = true; Invalidate(); base.OnMouseEnter(e); }
        protected override void OnMouseLeave(EventArgs e) { hover = false; Invalidate(); base.OnMouseLeave(e); }
        protected override void OnMouseDown(MouseEventArgs e) { press = true; Invalidate(); base.OnMouseDown(e); }
        protected override void OnMouseUp(MouseEventArgs e) { press = false; Invalidate(); base.OnMouseUp(e); }
        protected override void OnPaint(PaintEventArgs e) {
            Graphics g = e.Graphics;
            Color back = (Parent != null) ? Parent.BackColor : SystemColors.Control;
            g.Clear(back);
            g.SmoothingMode = SmoothingMode.AntiAlias;
            g.PixelOffsetMode = PixelOffsetMode.HighQuality;
            RectangleF rect = new RectangleF(0.5f, 0.5f, Math.Max(0f, Width - 1f), Math.Max(0f, Height - 1f));
            Color fill = FillColor;
            if (!Enabled) { fill = ControlPaint.Light(FillColor, 0.45f); }
            else if (press) { fill = PressFillColor; }
            else if (hover) { fill = HoverFillColor; }
            int radius = Math.Min(CornerRadius, Math.Min(Width, Height) / 2);
            Rectangle ir = Rectangle.Round(rect);
            using (GraphicsPath path = RoundHelper.Rounded(ir, radius))
            using (SolidBrush brush = new SolidBrush(fill)) { g.FillPath(brush, path); }
            using (GraphicsPath path = RoundHelper.Rounded(ir, radius))
            using (Pen pen = new Pen(EdgeColor, 1f)) { g.DrawPath(pen, path); }
            Color textColor = Enabled ? ForeColor : ControlPaint.Light(ForeColor, 0.4f);
            g.TextRenderingHint = System.Drawing.Text.TextRenderingHint.ClearTypeGridFit;
            using (StringFormat sf = new StringFormat()) {
                sf.Alignment = StringAlignment.Center;
                sf.LineAlignment = StringAlignment.Center;
                sf.Trimming = StringTrimming.EllipsisCharacter;
                sf.FormatFlags = StringFormatFlags.NoWrap;
                using (SolidBrush textBrush = new SolidBrush(textColor)) {
                    g.DrawString(Text ?? string.Empty, Font, textBrush, ClientRectangle, sf);
                }
            }
            if (Focused && ShowFocusCues) {
                Rectangle fr = new Rectangle(3, 3, Math.Max(0, Width - 6), Math.Max(0, Height - 6));
                ControlPaint.DrawFocusRectangle(g, fr);
            }
        }
    }

    public class RoundedPanel : Panel {
        public int CornerRadius { get; set; }
        public Color FillColor { get; set; }
        public Color EdgeColor { get; set; }
        public RoundedPanel() {
            CornerRadius = 8;
            FillColor = Color.White;
            EdgeColor = Color.FromArgb(229, 231, 235);
            SetStyle(ControlStyles.AllPaintingInWmPaint | ControlStyles.UserPaint | ControlStyles.OptimizedDoubleBuffer | ControlStyles.ResizeRedraw, true);
        }
        protected override void OnPaintBackground(PaintEventArgs e) {
        }
        // Region clip keeps docked children inside the rounded silhouette (crisp corners, no bleed).
        protected override void OnSizeChanged(EventArgs e) {
            base.OnSizeChanged(e);
            if (Width > 0 && Height > 0) {
                int radius = Math.Min(CornerRadius, Math.Min(Width, Height) / 2);
                using (GraphicsPath path = RoundHelper.Rounded(new Rectangle(0, 0, Width, Height), radius)) {
                    Region = new Region(path);
                }
            }
            Invalidate();
        }
        protected override void OnPaint(PaintEventArgs e) {
            Graphics g = e.Graphics;
            Color back = (Parent != null) ? Parent.BackColor : SystemColors.Control;
            g.Clear(back);
            g.SmoothingMode = SmoothingMode.AntiAlias;
            g.PixelOffsetMode = PixelOffsetMode.HighQuality;
            RectangleF rect = new RectangleF(0.5f, 0.5f, Math.Max(0f, Width - 1f), Math.Max(0f, Height - 1f));
            int radius = Math.Min(CornerRadius, Math.Min(Width, Height) / 2);
            Rectangle ir = Rectangle.Round(rect);
            using (GraphicsPath path = RoundHelper.Rounded(ir, radius))
            using (SolidBrush brush = new SolidBrush(FillColor)) { g.FillPath(brush, path); }
            using (GraphicsPath path = RoundHelper.Rounded(ir, radius))
            using (Pen pen = new Pen(EdgeColor, 1f)) { g.DrawPath(pen, path); }
        }
    }
}
'@
        Add-Type -TypeDefinition $uiTypeSource -ReferencedAssemblies $uiAsmRefs
    }

    $gateBg = [System.Drawing.Color]::FromArgb(247, 248, 250)
    $gateInk = [System.Drawing.Color]::FromArgb(31, 41, 55)
    $gateMuted = [System.Drawing.Color]::FromArgb(107, 114, 128)
    $gateAccent = [System.Drawing.Color]::FromArgb(37, 99, 235)
    $gateAccentHover = [System.Drawing.Color]::FromArgb(29, 78, 216)

    $form = New-Object System.Windows.Forms.Form
    $form.Text = '项目系统 — 需要设置'
    # Same manual-DPI approach as the home window: real DeviceDpi, pixel metrics, no stretching.
    $null = $form.Handle
    $gs = 1.0
    try { $gs = $form.DeviceDpi / 96.0 } catch { $gs = 1.0 }
    if ($gs -le 0) { $gs = 1.0 }
    $gsc = { param([double]$v) [int][Math]::Round($v * $gs) }.GetNewClosure()
    $newGateFont = {
        param([double]$Px, [bool]$Bold = $false)
        $style = if ($Bold) { [System.Drawing.FontStyle]::Bold } else { [System.Drawing.FontStyle]::Regular }
        New-Object System.Drawing.Font('Microsoft YaHei UI', [float]($Px * $gs), $style, [System.Drawing.GraphicsUnit]::Pixel)
    }.GetNewClosure()
    $form.Size = New-Object System.Drawing.Size((& $gsc 620), (& $gsc $(if ($hasLegacyCandidate) { 500 } else { 420 })))
    $form.StartPosition = 'CenterScreen'
    $form.FormBorderStyle = 'FixedDialog'
    $form.MaximizeBox = $false
    $form.MinimizeBox = $true
    $form.BackColor = $gateBg
    $form.Font = & $newGateFont 12
    $form.AutoScaleMode = [System.Windows.Forms.AutoScaleMode]::None
    $gw = $form.ClientSize.Width

    $gateHeader = New-Object System.Windows.Forms.Panel
    $gateHeader.Location = New-Object System.Drawing.Point(0, 0)
    $gateHeader.Size = New-Object System.Drawing.Size($gw, (& $gsc 72))
    $gateHeader.BackColor = [System.Drawing.Color]::White
    $form.Controls.Add($gateHeader)

    $heading = New-Object System.Windows.Forms.Label
    $heading.Location = New-Object System.Drawing.Point((& $gsc 24), (& $gsc 12))
    $heading.AutoSize = $true
    $heading.MaximumSize = New-Object System.Drawing.Size(($gw - (& $gsc 48)), 0)
    $heading.Font = & $newGateFont 16 $true
    $heading.ForeColor = $gateInk
    $heading.BackColor = [System.Drawing.Color]::White
    $heading.Text = if ($State.Mode -eq 'FirstRun') { '首次使用：请先完成项目库设置' } else { '项目库设置需要诊断和修复' }
    $gateHeader.Controls.Add($heading)

    $gateSub = New-Object System.Windows.Forms.Label
    $gateSub.Location = New-Object System.Drawing.Point((& $gsc 24), (& $gsc 42))
    $gateSub.AutoSize = $true
    $gateSub.MaximumSize = New-Object System.Drawing.Size(($gw - (& $gsc 48)), 0)
    $gateSub.Font = & $newGateFont 11
    $gateSub.ForeColor = $gateMuted
    $gateSub.BackColor = [System.Drawing.Color]::White
    $gateSub.Text = if ($State.Mode -eq 'FirstRun') { '设置完成前不会写入任何配置；检测到旧配置时也只在你确认后导入。' } else { '修复完成前结构操作保持停用；项目文件不受影响。' }
    $gateHeader.Controls.Add($gateSub)

    # Diagnostic card is form background art (same overlap-safety reason as the home actions card);
    # lblStateDiagnostic must stay a form-level child for the legacy non-recursive lookup.
    $diagCardRect = New-Object System.Drawing.Rectangle((& $gsc 24), (& $gsc 88), ($gw - (& $gsc 48)), (& $gsc $(if ($hasLegacyCandidate) { 250 } else { 190 })))
    $form.Add_Paint({
            param($sender, $e)
            $g = $e.Graphics
            $g.SmoothingMode = [System.Drawing.Drawing2D.SmoothingMode]::AntiAlias
            $g.PixelOffsetMode = [System.Drawing.Drawing2D.PixelOffsetMode]::HighQuality
            $d = [Math]::Max(4, [int](16 * $gs))
            $r = $diagCardRect
            $path = New-Object System.Drawing.Drawing2D.GraphicsPath
            $path.AddArc($r.X, $r.Y, $d, $d, 180, 90)
            $path.AddArc(($r.Right - $d), $r.Y, $d, $d, 270, 90)
            $path.AddArc(($r.Right - $d), ($r.Bottom - $d), $d, $d, 0, 90)
            $path.AddArc($r.X, ($r.Bottom - $d), $d, $d, 90, 90)
            $path.CloseFigure()
            $fill = New-Object System.Drawing.SolidBrush([System.Drawing.Color]::White)
            $g.FillPath($fill, $path)
            $fill.Dispose()
            $pen = New-Object System.Drawing.Pen([System.Drawing.Color]::FromArgb(219, 223, 230), 1)
            $g.DrawPath($pen, $path)
            $pen.Dispose()
            $path.Dispose()
        }.GetNewClosure())

    $diagnostic = New-Object System.Windows.Forms.Label
    $diagnostic.Name = 'lblStateDiagnostic'
    # Form-level (not card child): Verify uses non-recursive $form.Controls lookup by Name.
    $diagnostic.Location = New-Object System.Drawing.Point((& $gsc 38), (& $gsc 100))
    $diagnostic.Size = New-Object System.Drawing.Size(($gw - (& $gsc 76)), (& $gsc $(if ($hasLegacyCandidate) { 226 } else { 166 })))
    $diagnostic.BackColor = [System.Drawing.Color]::White
    $diagnostic.ForeColor = $gateInk
    $problemLines = @((Get-LauncherStateProblemSummary -Problems @($State.Problems)) | ForEach-Object { "• $_" })
    $diagnosticParts = @(
        [string]$State.UserMessage,
        "设置文件：$SettingsPath",
        '',
        '诊断原因：',
        ($problemLines -join "`r`n"),
        '',
        "下一步：$([string]$State.NextStep)"
    )
    if ($hasLegacyCandidate) {
        $diagnosticParts += @(
            '',
            '检测到旧版 config.json 中的项目根目录候选（不会自动选用）：',
            [string]$LegacyCandidateInfo.Candidate
        )
    }
    $diagnostic.Text = $diagnosticParts -join "`r`n"
    $form.Controls.Add($diagnostic)

    $routeButton = New-Object ProjectSystemUi.RoundedButton
    $routeButton.Name = 'btnSetupRoute'
    $routeButton.Location = New-Object System.Drawing.Point((& $gsc 24), (& $gsc $(if ($hasLegacyCandidate) { 356 } else { 296 })))
    $routeButton.Size = New-Object System.Drawing.Size((& $gsc 260), (& $gsc 40))
    $routeButton.Text = if ($State.Mode -eq 'FirstRun') { '开始设置项目库' } else { '诊断并修复项目库设置' }
    $routeButton.CornerRadius = & $gsc 6
    $routeButton.FillColor = $gateAccent
    $routeButton.HoverFillColor = $gateAccentHover
    $routeButton.PressFillColor = [System.Drawing.Color]::FromArgb(30, 64, 175)
    $routeButton.EdgeColor = $gateAccent
    $routeButton.ForeColor = [System.Drawing.Color]::White
    $routeButton.Font = $form.Font
    $routeButton.Cursor = [System.Windows.Forms.Cursors]::Hand
    $form.Controls.Add($routeButton)

    $routeHandler = {
        try {
            $installerPath = Join-Path $ProgramRoot 'Install-ProjectSystem.ps1'
            if (-not (Test-Path -LiteralPath $installerPath)) {
                throw "找不到安装脚本：$installerPath"
            }
            $pwshPath = (Get-Command pwsh.exe -ErrorAction Stop).Source
            $installerArguments = '-NoProfile -File "{0}" -SettingsPath "{1}"' -f $installerPath, $SettingsPath
            Start-Process -FilePath $pwshPath -ArgumentList $installerArguments -WorkingDirectory $ProgramRoot -ErrorAction Stop
            $form.Close()
        }
        catch {
            $diagnostic.Text = "无法打开设置工具：$($_.Exception.Message)`r`n`r`n未修改项目根目录或设置文件。"
        }
    }.GetNewClosure()
    $routeButton.Add_Click($routeHandler)

    if ($hasLegacyCandidate) {
        $importButton = New-Object ProjectSystemUi.RoundedButton
        $importButton.Name = 'btnImportLegacy'
        $importButton.Location = New-Object System.Drawing.Point((& $gsc 300), (& $gsc 356))
        $importButton.Size = New-Object System.Drawing.Size((& $gsc 284), (& $gsc 40))
        $importButton.Text = '确认导入旧配置中的项目根'
        $importButton.CornerRadius = & $gsc 6
        $importButton.FillColor = [System.Drawing.Color]::White
        $importButton.HoverFillColor = [System.Drawing.Color]::FromArgb(243, 246, 255)
        $importButton.PressFillColor = [System.Drawing.Color]::FromArgb(226, 236, 253)
        $importButton.EdgeColor = [System.Drawing.Color]::FromArgb(208, 213, 219)
        $importButton.ForeColor = $gateInk
        $importButton.Font = $form.Font
        $importButton.Cursor = [System.Windows.Forms.Cursors]::Hand
        $form.Controls.Add($importButton)
        $importHandler = {
            try {
                $result = Import-ProjectSystemLegacyRoot `
                    -LegacyConfigPath ([string]$LegacyCandidateInfo.ConfigPath) `
                    -ProjectRoot ([string]$LegacyCandidateInfo.Candidate) `
                    -SettingsPath $SettingsPath `
                    -Confirmed
                if ($result.State.Mode -ne 'Ready') {
                    throw "导入后状态为 $($result.State.Mode)：$(@($result.State.Problems) -join ' | ')"
                }
                [System.Windows.Forms.MessageBox]::Show(
                    "已确认导入旧配置候选并完成设置。`n`n项目库：$($result.State.ProjectRoot)`n`n旧 config.json 未被删除。",
                    '导入完成',
                    [System.Windows.Forms.MessageBoxButtons]::OK,
                    [System.Windows.Forms.MessageBoxIcon]::Information
                ) | Out-Null
                $form.Close()
            }
            catch {
                $diagnostic.Text = "导入失败：$($_.Exception.Message)`r`n`r`n未写入设置文件，旧配置字节保持不变。"
            }
        }.GetNewClosure()
        $importButton.Add_Click($importHandler)
    }

    return $form
}

function Assert-LauncherStructureReady {
    param(
        [Parameter(Mandatory)][string]$SettingsPath,
        [Parameter(Mandatory)][string]$ExpectedRoot
    )

    $state = Get-ProjectSystemState -SettingsPath $SettingsPath
    if ($state.Mode -ne 'Ready') {
        throw "项目库当前不可用（$($state.Mode)）：$(@($state.Problems) -join ' | ')。结构操作已取消，未改动任何文件。"
    }
    $expected = [IO.Path]::GetFullPath($ExpectedRoot).TrimEnd('\', '/')
    $actual = [IO.Path]::GetFullPath([string]$state.ProjectRoot).TrimEnd('\', '/')
    if (-not $actual.Equals($expected, [StringComparison]::OrdinalIgnoreCase)) {
        throw "设置中的项目根目录已变化。`n当前：$actual`n界面：$expected`n`n结构操作已取消，未改动任何文件。请重新打开应用。"
    }
    return $state
}

function New-LauncherRenameDialog {
    param(
        [Parameter(Mandatory)][string]$InitialName,
        [double]$DpiScale = 1.0
    )

    if ($DpiScale -le 0) { $DpiScale = 1.0 }
    $sc = { param([double]$Value) [int][Math]::Round($Value * $DpiScale) }.GetNewClosure()

    $dialog = New-Object System.Windows.Forms.Form
    $dialog.Name = 'renameDialog'
    $dialog.Text = '改名'
    $dialog.FormBorderStyle = 'FixedDialog'
    $dialog.MaximizeBox = $false
    $dialog.MinimizeBox = $false
    $dialog.ShowInTaskbar = $false
    $dialog.StartPosition = 'CenterParent'
    $dialog.AutoScaleMode = [System.Windows.Forms.AutoScaleMode]::None
    $dialog.ClientSize = New-Object System.Drawing.Size((& $sc 440), (& $sc 164))
    $dialog.Font = New-Object System.Drawing.Font(
        'Microsoft YaHei UI',
        [float](12 * $DpiScale),
        [System.Drawing.FontStyle]::Regular,
        [System.Drawing.GraphicsUnit]::Pixel
    )

    $pad = & $sc 20
    $label = New-Object System.Windows.Forms.Label
    $label.Name = 'lblRenamePrompt'
    $label.Text = '新的显示名称：'
    $label.AutoSize = $true
    $label.Location = New-Object System.Drawing.Point($pad, (& $sc 16))
    $dialog.Controls.Add($label)

    $input = New-Object System.Windows.Forms.TextBox
    $input.Name = 'txtRename'
    $input.Text = $InitialName
    $input.MaxLength = 80
    $input.SetBounds($pad, (& $sc 46), ($dialog.ClientSize.Width - 2 * $pad), (& $sc 28))
    $dialog.Controls.Add($input)

    $buttonHeight = & $sc 32
    $buttonGap = & $sc 8
    $buttonPad = & $sc 24
    $minimumButtonWidth = & $sc 88
    $okWidth = [Math]::Max($minimumButtonWidth, ([System.Windows.Forms.TextRenderer]::MeasureText('确定', $dialog.Font).Width + $buttonPad))
    $cancelWidth = [Math]::Max($minimumButtonWidth, ([System.Windows.Forms.TextRenderer]::MeasureText('取消', $dialog.Font).Width + $buttonPad))
    $buttonsY = $dialog.ClientSize.Height - $pad - $buttonHeight

    $cancel = New-Object System.Windows.Forms.Button
    $cancel.Name = 'btnRenameCancel'
    $cancel.Text = '取消'
    $cancel.DialogResult = [System.Windows.Forms.DialogResult]::Cancel
    $cancel.SetBounds(($dialog.ClientSize.Width - $pad - $cancelWidth), $buttonsY, $cancelWidth, $buttonHeight)
    $dialog.Controls.Add($cancel)

    $ok = New-Object System.Windows.Forms.Button
    $ok.Name = 'btnRenameOk'
    $ok.Text = '确定'
    $ok.DialogResult = [System.Windows.Forms.DialogResult]::OK
    $ok.SetBounds(($cancel.Left - $buttonGap - $okWidth), $buttonsY, $okWidth, $buttonHeight)
    $dialog.Controls.Add($ok)

    $dialog.AcceptButton = $ok
    $dialog.CancelButton = $cancel
    $dialog.Add_Shown({ $input.SelectAll(); $input.Focus() | Out-Null }.GetNewClosure())
    return $dialog
}

function Invoke-LauncherBusyAction {
    param(
        [Parameter(Mandatory)][System.Windows.Forms.Form]$Form,
        [Parameter(Mandatory)][System.Windows.Forms.Label]$StatusLabel,
        [Parameter(Mandatory)][System.Windows.Forms.Control]$Button,
        [Parameter(Mandatory)][scriptblock]$SetStatus,
        [Parameter(Mandatory)][string]$StatusText,
        [Parameter(Mandatory)][scriptblock]$Action
    )

    $wasEnabled = $Button.Enabled
    $previousUseWaitCursor = $Form.UseWaitCursor
    $previousCursor = $Form.Cursor
    try {
        & $SetStatus $StatusText 'info'
        $Button.Enabled = $false
        $Form.UseWaitCursor = $true
        $Form.Cursor = [System.Windows.Forms.Cursors]::WaitCursor
        # Paint the feedback synchronously before the file scan starts, without pumping messages/re-entering handlers.
        $StatusLabel.Refresh()
        $Button.Refresh()
        $Form.Update()
        return & $Action
    }
    finally {
        $Form.UseWaitCursor = $previousUseWaitCursor
        $Form.Cursor = $previousCursor
        $Button.Enabled = $wasEnabled
        $Button.Refresh()
    }
}

function Get-LauncherUpdateAvailableChoices {
    return @('稍后', '查看发布说明', '下载并更新')
}

function Convert-LauncherUpdateCheckStatusToUi {
    param([Parameter(Mandatory)][string]$Status)
    switch ($Status) {
        'UpToDate' { return [pscustomobject]@{ Kind = 'Info'; Text = '已是最新版本。'; ShowChoices = $false } }
        'UpdateAvailable' { return [pscustomobject]@{ Kind = 'Choice'; Text = '发现新版本。'; ShowChoices = $true; Choices = @(Get-LauncherUpdateAvailableChoices) } }
        'NetworkFailure' { return [pscustomobject]@{ Kind = 'Error'; Text = '检查更新失败：网络不可用。'; ShowChoices = $false } }
        'RateLimited' { return [pscustomobject]@{ Kind = 'Error'; Text = '检查更新失败：GitHub 接口限流。'; ShowChoices = $false } }
        'InstallUnverifiable' { return [pscustomobject]@{ Kind = 'Error'; Text = '当前运行目录不是可验证的正式安装，无法在线更新；源码工作区请安装正式 Release 后再试。'; ShowChoices = $false } }
        'Incompatible' { return [pscustomobject]@{ Kind = 'Error'; Text = '发现的版本与当前安装不兼容。'; ShowChoices = $false } }
        default { return [pscustomobject]@{ Kind = 'Error'; Text = "检查更新失败：$Status"; ShowChoices = $false } }
    }
}

function New-LauncherUpdateAvailablePrompt {
    param(
        [string]$Title = '检查更新',
        [string]$Body = '发现新版本。'
    )
    $dialog = New-Object System.Windows.Forms.Form
    $dialog.Text = $Title
    $dialog.FormBorderStyle = 'FixedDialog'
    $dialog.StartPosition = 'CenterParent'
    $dialog.ClientSize = New-Object System.Drawing.Size(420, 160)
    $dialog.MinimizeBox = $false
    $dialog.MaximizeBox = $false
    $dialog.ShowInTaskbar = $false

    $label = New-Object System.Windows.Forms.Label
    $label.Text = $Body
    $label.SetBounds(16, 16, 388, 56)
    $dialog.Controls.Add($label)

    $choices = @(Get-LauncherUpdateAvailableChoices)
    $btnLater = New-Object System.Windows.Forms.Button
    $btnLater.Name = 'btnUpdateLater'
    $btnLater.Text = $choices[0]
    $btnLater.DialogResult = [System.Windows.Forms.DialogResult]::Cancel
    $btnLater.SetBounds(16, 96, 120, 32)
    $dialog.Controls.Add($btnLater)

    $btnNotes = New-Object System.Windows.Forms.Button
    $btnNotes.Name = 'btnUpdateNotes'
    $btnNotes.Text = $choices[1]
    $btnNotes.DialogResult = [System.Windows.Forms.DialogResult]::Ignore
    $btnNotes.SetBounds(150, 96, 120, 32)
    $dialog.Controls.Add($btnNotes)

    $btnUpdate = New-Object System.Windows.Forms.Button
    $btnUpdate.Name = 'btnUpdateNow'
    $btnUpdate.Text = $choices[2]
    $btnUpdate.DialogResult = [System.Windows.Forms.DialogResult]::Yes
    $btnUpdate.SetBounds(284, 96, 120, 32)
    $dialog.Controls.Add($btnUpdate)

    $dialog.CancelButton = $btnLater
    return $dialog
}

function Start-LauncherPwshProcess {
    param(
        [Parameter(Mandatory)]
        [AllowEmptyCollection()]
        [string[]]$ArgumentList,
        [switch]$Wait,
        [switch]$RedirectStandardOutput
    )
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = (Get-Command pwsh.exe -ErrorAction Stop).Source
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.RedirectStandardOutput = [bool]$RedirectStandardOutput
    $psi.RedirectStandardError = [bool]$RedirectStandardOutput
    foreach ($arg in @($ArgumentList)) {
        [void]$psi.ArgumentList.Add([string]$arg)
    }
    $proc = [System.Diagnostics.Process]::Start($psi)
    if ($null -eq $proc) {
        throw 'Failed to start pwsh.'
    }
    if ($Wait) {
        $proc.WaitForExit()
    }
    return $proc
}

function New-LauncherUpdateHandshakePath {
    $temp = [IO.Path]::GetTempPath()
    $name = 'ProjectSystem-handshake-' + [guid]::NewGuid().ToString('N') + '.json'
    return [IO.Path]::GetFullPath((Join-Path $temp $name))
}

function Start-LauncherFormalUpdateProcess {
    param(
        [Parameter(Mandatory)][string]$MaintenancePath,
        [Parameter(Mandatory)][string]$ProgramRoot,
        [Parameter(Mandatory)][string]$SettingsPath,
        [string]$ReleaseId = '',
        [string]$Tag = '',
        [string]$AssetId = '',
        [string]$Digest = '',
        [string]$FixtureRoot = '',
        [int]$WaitForPid = 0,
        [string]$HandshakePath = ''
    )
    if ([string]::IsNullOrWhiteSpace($HandshakePath)) {
        $HandshakePath = New-LauncherUpdateHandshakePath
    }
    $args = [System.Collections.Generic.List[string]]::new()
    foreach ($item in @(
            '-NoProfile', '-File', $MaintenancePath,
            '-Action', 'Update',
            '-ProgramRoot', $ProgramRoot,
            '-SettingsPath', $SettingsPath,
            '-ConfirmUpdate',
            '-ShowProgress',
            '-RestartHome',
            '-HandshakePath', $HandshakePath
        )) { [void]$args.Add($item) }
    if ($WaitForPid -gt 0) { [void]$args.Add('-WaitForPid'); [void]$args.Add([string]$WaitForPid) }
    if (-not [string]::IsNullOrWhiteSpace($ReleaseId)) { [void]$args.Add('-ExpectedReleaseId'); [void]$args.Add($ReleaseId) }
    if (-not [string]::IsNullOrWhiteSpace($Tag)) { [void]$args.Add('-ExpectedTag'); [void]$args.Add($Tag) }
    if (-not [string]::IsNullOrWhiteSpace($AssetId)) { [void]$args.Add('-ExpectedAssetId'); [void]$args.Add($AssetId) }
    if (-not [string]::IsNullOrWhiteSpace($Digest)) { [void]$args.Add('-ExpectedDigest'); [void]$args.Add($Digest) }
    if (-not [string]::IsNullOrWhiteSpace($FixtureRoot)) { [void]$args.Add('-FixtureRoot'); [void]$args.Add($FixtureRoot) }
    [void]$args.Add('-Json')
    $proc = Start-LauncherPwshProcess -ArgumentList @($args.ToArray())
    return [pscustomobject]@{
        Process        = $proc
        HandshakePath  = $HandshakePath
    }
}

function Read-LauncherUpdateHandshake {
    param([Parameter(Mandatory)][string]$Path)
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) {
        return $null
    }
    return (Get-Content -LiteralPath $Path -Raw -Encoding UTF8 | ConvertFrom-Json)
}

function Remove-LauncherUpdateHandshake {
    param([AllowEmptyString()][string]$Path)
    if ([string]::IsNullOrWhiteSpace($Path)) { return }
    try {
        $full = [IO.Path]::GetFullPath($Path)
        $temp = [IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd('\', '/')
        $leaf = Split-Path -Leaf $full
        if (-not $full.StartsWith($temp + [IO.Path]::DirectorySeparatorChar, [StringComparison]::OrdinalIgnoreCase)) {
            return
        }
        if (-not ($leaf.StartsWith('ProjectSystem-handshake-', [StringComparison]::OrdinalIgnoreCase) -and $leaf.EndsWith('.json', [StringComparison]::OrdinalIgnoreCase))) {
            return
        }
        if ([IO.File]::Exists($full)) {
            [IO.File]::Delete($full)
        }
    }
    catch {
    }
}

function Convert-LauncherUpdateChoiceResult {
    param($DialogResult)
    switch ($DialogResult) {
        ([System.Windows.Forms.DialogResult]::Yes) { return 'Update' }
        ([System.Windows.Forms.DialogResult]::Ignore) { return 'Notes' }
        default { return 'Later' }
    }
}

function Convert-LauncherUpdateCheckJson {
    param([AllowNull()][AllowEmptyString()][string]$Json)
    if ([string]::IsNullOrWhiteSpace($Json)) {
        throw 'Update check produced no JSON.'
    }
    $trimmed = $Json.Trim()
    $start = $trimmed.IndexOf('{')
    $end = $trimmed.LastIndexOf('}')
    if ($start -lt 0 -or $end -lt $start) {
        throw "Update check output is not JSON: $trimmed"
    }
    return ($trimmed.Substring($start, $end - $start + 1) | ConvertFrom-Json)
}

function New-LauncherForm {
    param(
        [string]$Root,
        [Parameter(Mandatory)][string]$SettingsPath,
        [string]$MaintenancePath = '',
        [ValidateRange(1, 3600)][int]$UpdateCheckTimeoutSeconds = 45,
        [ValidateRange(1, 3600)][int]$UpdateHandshakeTimeoutSeconds = 30,
        [scriptblock]$UpdateChoiceProvider = $null
    )

    # --- Modern custom-drawn controls (compiled once per process; guard keeps AST-extracted test contexts safe) ---
    if (-not ('ProjectSystemUi.RoundedButton' -as [type])) {
        $uiAsmRefs = @(
            [System.Windows.Forms.Control].Assembly.Location
            [System.Drawing.Graphics].Assembly.Location
            [System.Drawing.Color].Assembly.Location
            [System.ComponentModel.Component].Assembly.Location
        )
        $uiTypeSource = @'
using System;
using System.Drawing;
using System.Drawing.Drawing2D;
using System.Windows.Forms;

namespace ProjectSystemUi {
    public static class RoundHelper {
        public static GraphicsPath Rounded(Rectangle r, int radius) {
            GraphicsPath p = new GraphicsPath();
            int d = radius * 2;
            if (radius <= 0 || r.Width < d || r.Height < d) { p.AddRectangle(r); return p; }
            p.AddArc(r.X, r.Y, d, d, 180, 90);
            p.AddArc(r.Right - d, r.Y, d, d, 270, 90);
            p.AddArc(r.Right - d, r.Bottom - d, d, d, 0, 90);
            p.AddArc(r.X, r.Bottom - d, d, d, 90, 90);
            p.CloseFigure();
            return p;
        }
    }

    public sealed class ProjectListItem {
        public string Label { get; private set; }
        public string Key { get; private set; }
        public object Record { get; private set; }
        public bool IsArchived { get; private set; }

        public ProjectListItem(string label, string key, object record, bool isArchived) {
            Label = label ?? string.Empty;
            Key = key ?? string.Empty;
            Record = record;
            IsArchived = isArchived;
        }

        public override string ToString() { return Label; }
    }

    public sealed class ProjectListBox : ListBox {
        private SolidBrush backgroundBrush;
        private SolidBrush activeTextBrush;
        private SolidBrush archivedTextBrush;
        private SolidBrush selectionFillBrush;
        private SolidBrush selectionTextBrush;
        private StringFormat textFormat;
        private float scaleFactor = 1f;

        public Color ActiveTextColor { get; set; }
        public Color ArchivedTextColor { get; set; }
        public Color SelectionFillColor { get; set; }
        public Color SelectionTextColor { get; set; }
        public float ScaleFactor {
            get { return scaleFactor; }
            set { scaleFactor = value > 0f ? value : 1f; }
        }

        public ProjectListBox() {
            DrawMode = DrawMode.OwnerDrawFixed;
            IntegralHeight = false;
            ActiveTextColor = Color.FromArgb(17, 24, 39);
            ArchivedTextColor = Color.FromArgb(107, 114, 128);
            SelectionFillColor = Color.FromArgb(227, 235, 253);
            SelectionTextColor = Color.FromArgb(30, 64, 175);
            textFormat = new StringFormat();
            textFormat.Alignment = StringAlignment.Near;
            textFormat.LineAlignment = StringAlignment.Center;
            textFormat.Trimming = StringTrimming.EllipsisCharacter;
            textFormat.FormatFlags = StringFormatFlags.NoWrap;
            SetStyle(ControlStyles.AllPaintingInWmPaint | ControlStyles.OptimizedDoubleBuffer | ControlStyles.ResizeRedraw, true);
            DoubleBuffered = true;
        }

        private static void ReplaceBrush(ref SolidBrush brush, Color color) {
            if (brush != null && brush.Color == color) { return; }
            if (brush != null) { brush.Dispose(); }
            brush = new SolidBrush(color);
        }

        private void EnsureBrushes() {
            ReplaceBrush(ref backgroundBrush, BackColor);
            ReplaceBrush(ref activeTextBrush, ActiveTextColor);
            ReplaceBrush(ref archivedTextBrush, ArchivedTextColor);
            ReplaceBrush(ref selectionFillBrush, SelectionFillColor);
            ReplaceBrush(ref selectionTextBrush, SelectionTextColor);
        }

        public void DrawProjectItem(Graphics graphics, Rectangle bounds, int index, DrawItemState state) {
            if (graphics == null) { throw new ArgumentNullException("graphics"); }
            if (index < 0 || index >= Items.Count) { return; }

            EnsureBrushes();
            graphics.SmoothingMode = SmoothingMode.AntiAlias;
            graphics.PixelOffsetMode = PixelOffsetMode.HighQuality;
            graphics.TextRenderingHint = System.Drawing.Text.TextRenderingHint.ClearTypeGridFit;
            graphics.FillRectangle(backgroundBrush, bounds);

            ProjectListItem item = Items[index] as ProjectListItem;
            string text = item != null ? item.Label : Convert.ToString(Items[index]);
            bool selected = (state & DrawItemState.Selected) == DrawItemState.Selected;
            SolidBrush textBrush = (item != null && item.IsArchived) ? archivedTextBrush : activeTextBrush;

            if (selected) {
                int insetX = Math.Max(2, (int)(6f * scaleFactor));
                int insetY = Math.Max(1, (int)(3f * scaleFactor));
                Rectangle row = new Rectangle(
                    bounds.X + insetX,
                    bounds.Y + insetY,
                    Math.Max(0, bounds.Width - (2 * insetX) - 1),
                    Math.Max(0, bounds.Height - (2 * insetY) - 1));
                int radius = Math.Max(2, (int)(6f * scaleFactor));
                if (row.Width > 0 && row.Height > 0) {
                    using (GraphicsPath path = RoundHelper.Rounded(row, Math.Min(radius, Math.Min(row.Width, row.Height) / 2))) {
                        graphics.FillPath(selectionFillBrush, path);
                    }
                }
                textBrush = selectionTextBrush;
            }

            int textLeft = Math.Max(1, (int)(14f * scaleFactor));
            int textRight = Math.Max(1, (int)(20f * scaleFactor));
            Rectangle textBounds = new Rectangle(
                bounds.X + textLeft,
                bounds.Y,
                Math.Max(0, bounds.Width - textRight),
                bounds.Height);
            graphics.DrawString(text ?? string.Empty, Font, textBrush, textBounds, textFormat);
        }

        protected override void OnDrawItem(DrawItemEventArgs e) {
            DrawProjectItem(e.Graphics, e.Bounds, e.Index, e.State);
        }

        protected override void Dispose(bool disposing) {
            if (disposing) {
                if (backgroundBrush != null) { backgroundBrush.Dispose(); backgroundBrush = null; }
                if (activeTextBrush != null) { activeTextBrush.Dispose(); activeTextBrush = null; }
                if (archivedTextBrush != null) { archivedTextBrush.Dispose(); archivedTextBrush = null; }
                if (selectionFillBrush != null) { selectionFillBrush.Dispose(); selectionFillBrush = null; }
                if (selectionTextBrush != null) { selectionTextBrush.Dispose(); selectionTextBrush = null; }
                if (textFormat != null) { textFormat.Dispose(); textFormat = null; }
            }
            base.Dispose(disposing);
        }
    }

    public class RoundedButton : Button {
        public int CornerRadius { get; set; }
        public Color FillColor { get; set; }
        public Color HoverFillColor { get; set; }
        public Color PressFillColor { get; set; }
        public Color EdgeColor { get; set; }
        private bool hover;
        private bool press;
        public RoundedButton() {
            CornerRadius = 6;
            FillColor = Color.White;
            HoverFillColor = Color.FromArgb(243, 246, 255);
            PressFillColor = Color.FromArgb(226, 236, 253);
            EdgeColor = Color.FromArgb(208, 213, 219);
            FlatStyle = FlatStyle.Flat;
            FlatAppearance.BorderSize = 0;
            SetStyle(ControlStyles.AllPaintingInWmPaint | ControlStyles.UserPaint | ControlStyles.OptimizedDoubleBuffer | ControlStyles.ResizeRedraw, true);
            UseCompatibleTextRendering = false;
        }
        protected override void OnMouseEnter(EventArgs e) { hover = true; Invalidate(); base.OnMouseEnter(e); }
        protected override void OnMouseLeave(EventArgs e) { hover = false; Invalidate(); base.OnMouseLeave(e); }
        protected override void OnMouseDown(MouseEventArgs e) { press = true; Invalidate(); base.OnMouseDown(e); }
        protected override void OnMouseUp(MouseEventArgs e) { press = false; Invalidate(); base.OnMouseUp(e); }
        protected override void OnPaint(PaintEventArgs e) {
            Graphics g = e.Graphics;
            Color back = (Parent != null) ? Parent.BackColor : SystemColors.Control;
            g.Clear(back);
            g.SmoothingMode = SmoothingMode.AntiAlias;
            g.PixelOffsetMode = PixelOffsetMode.HighQuality;
            RectangleF rect = new RectangleF(0.5f, 0.5f, Math.Max(0f, Width - 1f), Math.Max(0f, Height - 1f));
            Color fill = FillColor;
            if (!Enabled) { fill = ControlPaint.Light(FillColor, 0.45f); }
            else if (press) { fill = PressFillColor; }
            else if (hover) { fill = HoverFillColor; }
            int radius = Math.Min(CornerRadius, Math.Min(Width, Height) / 2);
            Rectangle ir = Rectangle.Round(rect);
            using (GraphicsPath path = RoundHelper.Rounded(ir, radius))
            using (SolidBrush brush = new SolidBrush(fill)) { g.FillPath(brush, path); }
            using (GraphicsPath path = RoundHelper.Rounded(ir, radius))
            using (Pen pen = new Pen(EdgeColor, 1f)) { g.DrawPath(pen, path); }
            Color textColor = Enabled ? ForeColor : ControlPaint.Light(ForeColor, 0.4f);
            g.TextRenderingHint = System.Drawing.Text.TextRenderingHint.ClearTypeGridFit;
            using (StringFormat sf = new StringFormat()) {
                sf.Alignment = StringAlignment.Center;
                sf.LineAlignment = StringAlignment.Center;
                sf.Trimming = StringTrimming.EllipsisCharacter;
                sf.FormatFlags = StringFormatFlags.NoWrap;
                using (SolidBrush textBrush = new SolidBrush(textColor)) {
                    g.DrawString(Text ?? string.Empty, Font, textBrush, ClientRectangle, sf);
                }
            }
            if (Focused && ShowFocusCues) {
                Rectangle fr = new Rectangle(3, 3, Math.Max(0, Width - 6), Math.Max(0, Height - 6));
                ControlPaint.DrawFocusRectangle(g, fr);
            }
        }
    }

    public class RoundedPanel : Panel {
        public int CornerRadius { get; set; }
        public Color FillColor { get; set; }
        public Color EdgeColor { get; set; }
        public RoundedPanel() {
            CornerRadius = 8;
            FillColor = Color.White;
            EdgeColor = Color.FromArgb(229, 231, 235);
            SetStyle(ControlStyles.AllPaintingInWmPaint | ControlStyles.UserPaint | ControlStyles.OptimizedDoubleBuffer | ControlStyles.ResizeRedraw, true);
        }
        protected override void OnPaintBackground(PaintEventArgs e) {
        }
        // Region clip keeps docked children inside the rounded silhouette (crisp corners, no bleed).
        protected override void OnSizeChanged(EventArgs e) {
            base.OnSizeChanged(e);
            if (Width > 0 && Height > 0) {
                int radius = Math.Min(CornerRadius, Math.Min(Width, Height) / 2);
                using (GraphicsPath path = RoundHelper.Rounded(new Rectangle(0, 0, Width, Height), radius)) {
                    Region = new Region(path);
                }
            }
            Invalidate();
        }
        protected override void OnPaint(PaintEventArgs e) {
            Graphics g = e.Graphics;
            Color back = (Parent != null) ? Parent.BackColor : SystemColors.Control;
            g.Clear(back);
            g.SmoothingMode = SmoothingMode.AntiAlias;
            g.PixelOffsetMode = PixelOffsetMode.HighQuality;
            RectangleF rect = new RectangleF(0.5f, 0.5f, Math.Max(0f, Width - 1f), Math.Max(0f, Height - 1f));
            int radius = Math.Min(CornerRadius, Math.Min(Width, Height) / 2);
            Rectangle ir = Rectangle.Round(rect);
            using (GraphicsPath path = RoundHelper.Rounded(ir, radius))
            using (SolidBrush brush = new SolidBrush(FillColor)) { g.FillPath(brush, path); }
            using (GraphicsPath path = RoundHelper.Rounded(ir, radius))
            using (Pen pen = new Pen(EdgeColor, 1f)) { g.DrawPath(pen, path); }
        }
    }
}
'@
        Add-Type -TypeDefinition $uiTypeSource -ReferencedAssemblies $uiAsmRefs
    }

    # --- Design tokens (kept inside the function: verification extracts New-LauncherForm standalone) ---
    $uiBg = [System.Drawing.Color]::FromArgb(247, 248, 250)
    $uiCard = [System.Drawing.Color]::White
    $uiInk = [System.Drawing.Color]::FromArgb(17, 24, 39)
    $uiMuted = [System.Drawing.Color]::FromArgb(107, 114, 128)
    $uiAccent = [System.Drawing.Color]::FromArgb(37, 99, 235)
    $uiAccentHover = [System.Drawing.Color]::FromArgb(29, 78, 216)
    $uiAccentPress = [System.Drawing.Color]::FromArgb(30, 64, 175)
    $uiBtnBorder = [System.Drawing.Color]::FromArgb(208, 213, 219)
    $uiBtnHover = [System.Drawing.Color]::FromArgb(243, 246, 255)
    $uiBtnPress = [System.Drawing.Color]::FromArgb(226, 236, 253)
    $uiSelFill = [System.Drawing.Color]::FromArgb(227, 235, 253)
    $uiSelInk = [System.Drawing.Color]::FromArgb(30, 64, 175)

    # Fonts are created after the form exists (see below): sizes are in pixels × manual DPI scale,
    # so text and layout scale evenly on high-DPI screens instead of bitmap-stretching.

    $newFlatButton = {
        param(
            [Parameter(Mandatory)][string]$Text,
            [Parameter(Mandatory)][string]$Name,
            [Parameter(Mandatory)][int]$X,
            [Parameter(Mandatory)][int]$Y,
            [Parameter(Mandatory)][int]$Width,
            [int]$Height = 32,
            [bool]$Primary = $false,
            [string]$Anchor = 'Top, Left'
        )
        $b = New-Object ProjectSystemUi.RoundedButton
        $b.Name = $Name
        $b.Text = $Text
        $b.Location = New-Object System.Drawing.Point($X, $Y)
        $b.Size = New-Object System.Drawing.Size($Width, $Height)
        $b.CornerRadius = 6
        $b.Cursor = [System.Windows.Forms.Cursors]::Hand
        $b.Anchor = $Anchor
        $b.Font = $fontBase
        if ($Primary) {
            $b.FillColor = $uiAccent
            $b.HoverFillColor = $uiAccentHover
            $b.PressFillColor = $uiAccentPress
            $b.EdgeColor = $uiAccent
            $b.ForeColor = [System.Drawing.Color]::White
        }
        else {
            $b.FillColor = $uiCard
            $b.HoverFillColor = $uiBtnHover
            $b.PressFillColor = $uiBtnPress
            $b.EdgeColor = $uiBtnBorder
            $b.ForeColor = $uiInk
        }
        return $b
    }.GetNewClosure()

    $form = New-Object System.Windows.Forms.Form
    $form.Text = '项目系统 — 项目主页'
    # Manual DPI scale: force the handle so DeviceDpi is real, then size everything in pixels.
    # PerMonitorV2 (set at startup) + pixel metrics = native sharp rendering, no bitmap stretch.
    $null = $form.Handle
    $dpiScale = 1.0
    try { $dpiScale = $form.DeviceDpi / 96.0 } catch { $dpiScale = 1.0 }
    if ($dpiScale -le 0) { $dpiScale = 1.0 }
    $form.Size = New-Object System.Drawing.Size([int](1040 * $dpiScale), [int](720 * $dpiScale))
    $form.MinimumSize = New-Object System.Drawing.Size([int](960 * $dpiScale), [int](640 * $dpiScale))
    $form.StartPosition = 'CenterScreen'
    $form.FormBorderStyle = 'Sizable'
    $form.MaximizeBox = $true
    $form.MinimizeBox = $true
    $form.BackColor = $uiBg
    # None + manual pixel scaling: AutoScaleMode.Dpi would double-apply on top of our own metrics.
    $form.AutoScaleMode = [System.Windows.Forms.AutoScaleMode]::None
    $form.GetType().GetProperty('DoubleBuffered', [Reflection.BindingFlags]'Instance, NonPublic').SetValue($form, $true, $null)
    $form.Name = 'homeView'

    $newUiFont = {
        param([double]$Px, [bool]$Bold = $false)
        $style = if ($Bold) { [System.Drawing.FontStyle]::Bold } else { [System.Drawing.FontStyle]::Regular }
        New-Object System.Drawing.Font('Microsoft YaHei UI', [float]($Px * $dpiScale), $style, [System.Drawing.GraphicsUnit]::Pixel)
    }.GetNewClosure()
    $fontBase = & $newUiFont 12
    $fontList = & $newUiFont 13.5
    $fontTitle = & $newUiFont 19 $true
    $fontSection = & $newUiFont 13 $true
    $fontSmall = & $newUiFont 12
    $form.Font = $fontBase

    # --- Header ---
    $pnlHeader = New-Object System.Windows.Forms.Panel
    $pnlHeader.BackColor = $uiCard
    $form.Controls.Add($pnlHeader)

    $lblAppTitle = New-Object System.Windows.Forms.Label
    $lblAppTitle.Text = '项目系统'
    $lblAppTitle.AutoSize = $true
    $lblAppTitle.Font = $fontTitle
    $lblAppTitle.ForeColor = $uiInk
    $lblAppTitle.BackColor = $uiCard
    $pnlHeader.Controls.Add($lblAppTitle)

    $lblAppSub = New-Object System.Windows.Forms.Label
    $lblAppSub.Text = '项目主页 · 搜索、打开、安全整理你的项目'
    $lblAppSub.AutoSize = $true
    $lblAppSub.Font = $fontSmall
    $lblAppSub.ForeColor = $uiMuted
    $lblAppSub.BackColor = $uiCard
    $pnlHeader.Controls.Add($lblAppSub)

    $btnRefresh = & $newFlatButton '刷新' 'btnRefresh' 0 0 90 32 $false 'Top, Left'
    $pnlHeader.Controls.Add($btnRefresh)

    $btnInbox = & $newFlatButton '收件箱' 'btnInbox' 0 0 90 32 $false 'Top, Left'
    $pnlHeader.Controls.Add($btnInbox)

    $btnCheckUpdate = & $newFlatButton '检查更新' 'btnCheckUpdate' 0 0 108 32 $false 'Top, Left'
    $pnlHeader.Controls.Add($btnCheckUpdate)

    $lblUpdateStatus = New-Object System.Windows.Forms.Label
    $lblUpdateStatus.Name = 'lblUpdateStatus'
    $lblUpdateStatus.Text = ''
    $lblUpdateStatus.AutoSize = $true
    $lblUpdateStatus.Font = $fontSmall
    $lblUpdateStatus.ForeColor = $uiMuted
    $lblUpdateStatus.BackColor = $uiCard
    $pnlHeader.Controls.Add($lblUpdateStatus)

    $pnlHeaderRule = New-Object System.Windows.Forms.Panel
    $pnlHeaderRule.Height = 1
    $pnlHeaderRule.BackColor = [System.Drawing.Color]::FromArgb(219, 223, 230)
    $form.Controls.Add($pnlHeaderRule)

    # --- Search row ---
    $lblSearch = New-Object System.Windows.Forms.Label
    $lblSearch.Text = '搜索'
    $lblSearch.AutoSize = $true
    $lblSearch.ForeColor = $uiMuted
    $lblSearch.BackColor = $uiBg
    $form.Controls.Add($lblSearch)

    $fldSearch = New-Object ProjectSystemUi.RoundedPanel
    $fldSearch.CornerRadius = 6
    $fldSearch.FillColor = $uiCard
    $fldSearch.EdgeColor = $uiBtnBorder
    $form.Controls.Add($fldSearch)

    $txtSearch = New-Object System.Windows.Forms.TextBox
    $txtSearch.Name = 'txtSearch'
    $txtSearch.BorderStyle = 'None'
    $txtSearch.Font = $fontList
    $txtSearch.BackColor = $uiCard
    $fldSearch.Controls.Add($txtSearch)

    $lblYear = New-Object System.Windows.Forms.Label
    $lblYear.Text = '归档年份'
    $lblYear.AutoSize = $true
    $lblYear.ForeColor = $uiMuted
    $lblYear.BackColor = $uiBg
    $form.Controls.Add($lblYear)

    $cmbArchiveYear = New-Object System.Windows.Forms.ComboBox
    $cmbArchiveYear.Name = 'cmbArchiveYear'
    $cmbArchiveYear.DropDownStyle = 'DropDownList'
    $cmbArchiveYear.FlatStyle = 'Flat'
    $cmbArchiveYear.BackColor = $uiCard
    $cmbArchiveYear.Width = 120
    [void]$cmbArchiveYear.Items.Add('全部年份')
    $cmbArchiveYear.SelectedIndex = 0
    $form.Controls.Add($cmbArchiveYear)

    # --- List card ---
    $pnlListCard = New-Object ProjectSystemUi.RoundedPanel
    $pnlListCard.CornerRadius = 8
    $pnlListCard.FillColor = $uiCard
    $pnlListCard.EdgeColor = [System.Drawing.Color]::FromArgb(219, 223, 230)
    $form.Controls.Add($pnlListCard)

    $lstProjects = New-Object ProjectSystemUi.ProjectListBox
    $lstProjects.Name = 'lstProjects'
    $lstProjects.Dock = 'Fill'
    $lstProjects.BorderStyle = 'None'
    $lstProjects.Font = $fontList
    $lstProjects.BackColor = $uiCard
    $lstProjects.ForeColor = $uiInk
    $lstProjects.DisplayMember = 'Label'
    $lstProjects.ItemHeight = [int](32 * $dpiScale)
    $lstProjects.ScaleFactor = [float]$dpiScale
    $lstProjects.ActiveTextColor = $uiInk
    $lstProjects.ArchivedTextColor = $uiMuted
    $lstProjects.SelectionFillColor = $uiSelFill
    $lstProjects.SelectionTextColor = $uiSelInk
    $pnlListCard.Controls.Add($lstProjects)

    $lblListTitle = New-Object System.Windows.Forms.Label
    $lblListTitle.Text = '项目列表（双击或回车打开）'
    $lblListTitle.Dock = 'Top'
    $lblListTitle.Height = 34
    $lblListTitle.TextAlign = 'MiddleLeft'
    $lblListTitle.Padding = New-Object System.Windows.Forms.Padding(12, 0, 0, 0)
    $lblListTitle.Font = $fontSection
    $lblListTitle.ForeColor = $uiInk
    $lblListTitle.BackColor = $uiCard
    $pnlListCard.Controls.Add($lblListTitle)

    # --- Details card ---
    $pnlDetails = New-Object ProjectSystemUi.RoundedPanel
    $pnlDetails.Name = 'pnlDetails'
    $pnlDetails.CornerRadius = 8
    $pnlDetails.FillColor = $uiCard
    $pnlDetails.EdgeColor = [System.Drawing.Color]::FromArgb(219, 223, 230)
    $form.Controls.Add($pnlDetails)

    $lblDetails = New-Object System.Windows.Forms.Label
    $lblDetails.Name = 'lblDetails'
    $lblDetails.Dock = 'Fill'
    $lblDetails.Padding = New-Object System.Windows.Forms.Padding(14, 8, 14, 10)
    $lblDetails.ForeColor = $uiInk
    $lblDetails.BackColor = $uiCard
    $lblDetails.Font = $fontBase
    $lblDetails.Text = '选择项目查看详情'
    $pnlDetails.Controls.Add($lblDetails)

    $lblDetailsTitle = New-Object System.Windows.Forms.Label
    $lblDetailsTitle.Text = '项目详情'
    $lblDetailsTitle.Dock = 'Top'
    $lblDetailsTitle.Height = 34
    $lblDetailsTitle.TextAlign = 'MiddleLeft'
    $lblDetailsTitle.Padding = New-Object System.Windows.Forms.Padding(12, 0, 0, 0)
    $lblDetailsTitle.Font = $fontSection
    $lblDetailsTitle.ForeColor = $uiInk
    $lblDetailsTitle.BackColor = $uiCard
    $pnlDetails.Controls.Add($lblDetailsTitle)

    # Backing card for the action grid is BACKGROUND ART on the form, not a sibling control:
    # overlapping siblings in WinForms repaint unpredictably (DPI/timing decide who covers whom),
    # while form background always paints before children. btnArchive/btnRestore must remain
    # form-level children for the legacy non-recursive lookup, so a real Panel cannot sit behind them.
    $bgArt = @{ ActionsCard = [System.Drawing.Rectangle]::Empty }
    $form.Add_Paint({
            param($sender, $e)
            $r = $bgArt.ActionsCard
            if ($r.Width -le 0 -or $r.Height -le 0) { return }
            $g = $e.Graphics
            $g.SmoothingMode = [System.Drawing.Drawing2D.SmoothingMode]::AntiAlias
            $g.PixelOffsetMode = [System.Drawing.Drawing2D.PixelOffsetMode]::HighQuality
            $d = [Math]::Max(4, [int](16 * $dpiScale))
            $path = New-Object System.Drawing.Drawing2D.GraphicsPath
            $path.AddArc($r.X, $r.Y, $d, $d, 180, 90)
            $path.AddArc(($r.Right - $d), $r.Y, $d, $d, 270, 90)
            $path.AddArc(($r.Right - $d), ($r.Bottom - $d), $d, $d, 0, 90)
            $path.AddArc($r.X, ($r.Bottom - $d), $d, $d, 90, 90)
            $path.CloseFigure()
            $fill = New-Object System.Drawing.SolidBrush($uiCard)
            $g.FillPath($fill, $path)
            $fill.Dispose()
            $pen = New-Object System.Drawing.Pen([System.Drawing.Color]::FromArgb(219, 223, 230), 1)
            $g.DrawPath($pen, $path)
            $pen.Dispose()
            $path.Dispose()
        }.GetNewClosure())

    # --- Actions (must stay form children for legacy lookup) ---
    $lblActions = New-Object System.Windows.Forms.Label
    $lblActions.Text = '选中项目操作'
    $lblActions.AutoSize = $true
    $lblActions.Font = $fontSmall
    $lblActions.ForeColor = $uiMuted
    $lblActions.BackColor = $uiCard
    $form.Controls.Add($lblActions)

    $btnOpen = & $newFlatButton '打开' 'btnOpen' 0 0 84 32 $true 'Top, Left'
    $form.Controls.Add($btnOpen)
    $btnRename = & $newFlatButton '改名' 'btnRename' 0 0 84 32 $false 'Top, Left'
    $form.Controls.Add($btnRename)
    $btnArchive = & $newFlatButton '归档' 'btnArchive' 0 0 84 32 $false 'Top, Left'
    $form.Controls.Add($btnArchive)
    $btnRestore = & $newFlatButton '恢复' 'btnRestore' 0 0 84 32 $false 'Top, Left'
    $form.Controls.Add($btnRestore)
    $btnPin = & $newFlatButton '置顶' 'btnPin' 0 0 84 32 $false 'Top, Left'
    $form.Controls.Add($btnPin)
    $btnRepair = & $newFlatButton '修复身份' 'btnRepair' 0 0 84 32 $false 'Top, Left'
    $form.Controls.Add($btnRepair)
    $btnTemplate = & $newFlatButton '应用模板' 'btnTemplate' 0 0 84 32 $false 'Top, Left'
    $form.Controls.Add($btnTemplate)
    $btnUndo = & $newFlatButton '撤销上次' 'btnUndo' 0 0 84 32 $false 'Top, Left'
    $form.Controls.Add($btnUndo)

    # --- Create bar ---
    $pnlCreate = New-Object ProjectSystemUi.RoundedPanel
    $pnlCreate.CornerRadius = 8
    $pnlCreate.FillColor = $uiCard
    $pnlCreate.EdgeColor = [System.Drawing.Color]::FromArgb(219, 223, 230)
    $form.Controls.Add($pnlCreate)

    $lblCreateTitle = New-Object System.Windows.Forms.Label
    $lblCreateTitle.Text = '新建项目'
    $lblCreateTitle.AutoSize = $true
    $lblCreateTitle.Font = $fontSection
    $lblCreateTitle.ForeColor = $uiInk
    $lblCreateTitle.BackColor = $uiCard
    $pnlCreate.Controls.Add($lblCreateTitle)

    $fldName = New-Object ProjectSystemUi.RoundedPanel
    $fldName.CornerRadius = 6
    $fldName.FillColor = $uiCard
    $fldName.EdgeColor = $uiBtnBorder
    $pnlCreate.Controls.Add($fldName)

    $txtName = New-Object System.Windows.Forms.TextBox
    $txtName.BorderStyle = 'None'
    $txtName.Font = $fontList
    $txtName.BackColor = $uiCard
    $txtName.MaxLength = 80
    $txtName.Name = 'txtName'
    $fldName.Controls.Add($txtName)

    $lblCreateHint = New-Object System.Windows.Forms.Label
    $lblCreateHint.Text = '输入名称后回车即可创建'
    $lblCreateHint.AutoSize = $true
    $lblCreateHint.Font = $fontSmall
    $lblCreateHint.ForeColor = $uiMuted
    $lblCreateHint.BackColor = $uiCard
    $pnlCreate.Controls.Add($lblCreateHint)

    $lblType = New-Object System.Windows.Forms.Label
    $lblType.Text = '模板（可选）'
    $lblType.AutoSize = $true
    $lblType.Font = $fontSmall
    $lblType.ForeColor = $uiMuted
    $lblType.BackColor = $uiCard
    $pnlCreate.Controls.Add($lblType)

    $cmbType = New-Object System.Windows.Forms.ComboBox
    $cmbType.DropDownStyle = 'DropDownList'
    $cmbType.FlatStyle = 'Flat'
    $cmbType.BackColor = $uiCard
    $cmbType.Name = 'cmbType'
    $cmbType.Width = 110
    $noTemplateLabel = '不使用模板'
    [void]$cmbType.Items.Add($noTemplateLabel)
    $cmbType.SelectedIndex = 0
    $pnlCreate.Controls.Add($cmbType)

    $btnCreate = & $newFlatButton '创建并打开' 'btnCreate' 0 0 116 34 $true 'Top, Left'
    $pnlCreate.Controls.Add($btnCreate)

    # Legacy combo mirrors (hidden; form-level for tests)
    $cmbActive = New-Object System.Windows.Forms.ComboBox
    $cmbActive.Name = 'cmbActive'
    $cmbActive.DropDownStyle = 'DropDownList'
    $cmbActive.Visible = $false
    $form.Controls.Add($cmbActive)

    $cmbArchived = New-Object System.Windows.Forms.ComboBox
    $cmbArchived.Name = 'cmbArchived'
    $cmbArchived.DropDownStyle = 'DropDownList'
    $cmbArchived.Visible = $false
    $form.Controls.Add($cmbArchived)

    $pnlStatusRule = New-Object System.Windows.Forms.Panel
    $pnlStatusRule.Height = 1
    $pnlStatusRule.BackColor = $uiBtnBorder
    $form.Controls.Add($pnlStatusRule)

    $lblStatus = New-Object System.Windows.Forms.Label
    $lblStatus.Text = '就绪。列表来自核心目录；结构操作会先预览再确认。'
    $lblStatus.ForeColor = $uiMuted
    $lblStatus.Name = 'lblStatus'
    $lblStatus.BackColor = $uiBg
    $form.Controls.Add($lblStatus)

    # Reflow all regions from ClientSize — windowed and maximized share one path.
    # Reference sizes are 96-DPI pixels; everything multiplies by the manual scale.
    $layoutHome = {
        $s = $dpiScale
        $sc = { param([double]$v) [int][Math]::Round($v * $s) }.GetNewClosure()
        $pad = & $sc 20
        $gap = & $sc 12
        $cw = [Math]::Max((& $sc 640), $form.ClientSize.Width)
        $ch = [Math]::Max((& $sc 520), $form.ClientSize.Height)

        $headerH = & $sc 64
        $pnlHeader.SetBounds(0, 0, $cw, $headerH)
        $lblAppTitle.Location = New-Object System.Drawing.Point((& $sc 20), (& $sc 8))
        $lblAppSub.Location = New-Object System.Drawing.Point((& $sc 22), (& $sc 40))
        $hdrBtnW = & $sc 90
        $hdrBtnH = & $sc 32
        $hdrCheckW = [Math]::Max((& $sc 108), ([System.Windows.Forms.TextRenderer]::MeasureText($btnCheckUpdate.Text, $fontBase).Width + (& $sc 24)))
        $btnInbox.SetBounds(($cw - $pad - $hdrBtnW), [int](($headerH - $hdrBtnH) / 2), $hdrBtnW, $hdrBtnH)
        $btnRefresh.SetBounds(($btnInbox.Left - (& $sc 8) - $hdrBtnW), [int](($headerH - $hdrBtnH) / 2), $hdrBtnW, $hdrBtnH)
        $btnCheckUpdate.SetBounds(($btnRefresh.Left - (& $sc 8) - $hdrCheckW), [int](($headerH - $hdrBtnH) / 2), $hdrCheckW, $hdrBtnH)
        if (-not [string]::IsNullOrWhiteSpace($lblUpdateStatus.Text)) {
            $lblUpdateStatus.Location = New-Object System.Drawing.Point(
                [Math]::Max((& $sc 160), ($btnCheckUpdate.Left - (& $sc 12) - $lblUpdateStatus.PreferredWidth)),
                [int](($headerH - $lblUpdateStatus.PreferredHeight) / 2)
            )
        }
        $pnlHeaderRule.SetBounds(0, $headerH, $cw, 1)

        $searchY = $headerH + (& $sc 14)
        $fieldH = & $sc 32
        $lblSearch.Location = New-Object System.Drawing.Point($pad, ($searchY + [int](($fieldH - $lblSearch.PreferredHeight) / 2)))
        $yearComboW = & $sc 120
        $yearBlockW = $lblYear.PreferredWidth + (& $sc 8) + $yearComboW
        $searchFieldX = $lblSearch.Right + (& $sc 8)
        $searchFieldW = [Math]::Max((& $sc 160), ($cw - $pad - $yearBlockW - $gap - $searchFieldX))
        $fldSearch.SetBounds($searchFieldX, $searchY, $searchFieldW, $fieldH)
        $txtSearch.SetBounds((& $sc 10), [int](($fieldH - $txtSearch.PreferredHeight) / 2), [Math]::Max((& $sc 40), ($searchFieldW - (& $sc 20))), $txtSearch.PreferredHeight)
        $yearX = $fldSearch.Right + $gap
        $lblYear.Location = New-Object System.Drawing.Point($yearX, ($searchY + [int](($fieldH - $lblYear.PreferredHeight) / 2)))
        $cmbArchiveYear.SetBounds(($lblYear.Right + (& $sc 8)), ($searchY + [int](($fieldH - $cmbArchiveYear.PreferredHeight) / 2)), $yearComboW, $cmbArchiveYear.PreferredHeight)

        $createH = & $sc 64
        $statusH = & $sc 52
        $bottomStack = $createH + (& $sc 8) + 1 + (& $sc 6) + $statusH + $pad
        $mainTop = $searchY + $fieldH + (& $sc 14)
        $mainH = [Math]::Max((& $sc 200), ($ch - $mainTop - $bottomStack))

        $rightW = & $sc 360
        $rightX = $cw - $pad - $rightW
        $listW = [Math]::Max((& $sc 280), ($rightX - $gap - $pad))
        $pnlListCard.SetBounds($pad, $mainTop, $listW, $mainH)

        # Details card: fixed content height (no dead stretch). Action grid gets its own card.
        $detailsH = & $sc 210
        $pnlDetails.SetBounds($rightX, $mainTop, $rightW, $detailsH)

        $btnH = & $sc 32
        $bgap = & $sc 8
        $actCardPad = & $sc 12
        # Button width: never narrower than the widest label at the current scale.
        $bw = & $sc 78
        foreach ($bb in @($btnOpen, $btnRename, $btnArchive, $btnRestore, $btnPin, $btnRepair, $btnTemplate, $btnUndo)) {
            $needW = [System.Windows.Forms.TextRenderer]::MeasureText($bb.Text, $fontBase).Width + (& $sc 26)
            $bw = [Math]::Max($bw, $needW)
        }
        $bw = [Math]::Min($bw, [int](($rightW - 2 * $actCardPad - 3 * $bgap) / 4))
        $actLabelH = & $sc 22
        $actCardH = $actCardPad + $actLabelH + (& $sc 4) + $btnH + $bgap + $btnH + $actCardPad
        $actCardY = $mainTop + $detailsH + $gap
        $bgArt.ActionsCard = New-Object System.Drawing.Rectangle($rightX, $actCardY, $rightW, $actCardH)
        $lblActions.Location = New-Object System.Drawing.Point(($rightX + $actCardPad), ($actCardY + [int]($actCardPad * 0.7)))
        $row1Y = $actCardY + $actCardPad + $actLabelH + (& $sc 4)
        $row2Y = $row1Y + $btnH + $bgap
        $xs = @(
            ($rightX + $actCardPad)
            ($rightX + $actCardPad + $bw + $bgap)
            ($rightX + $actCardPad + 2 * ($bw + $bgap))
            ($rightX + $actCardPad + 3 * ($bw + $bgap))
        )
        $btnOpen.SetBounds($xs[0], $row1Y, $bw, $btnH)
        $btnRename.SetBounds($xs[1], $row1Y, $bw, $btnH)
        $btnArchive.SetBounds($xs[2], $row1Y, $bw, $btnH)
        $btnRestore.SetBounds($xs[3], $row1Y, $bw, $btnH)
        $btnPin.SetBounds($xs[0], $row2Y, $bw, $btnH)
        $btnRepair.SetBounds($xs[1], $row2Y, $bw, $btnH)
        $btnTemplate.SetBounds($xs[2], $row2Y, $bw, $btnH)
        $btnUndo.SetBounds($xs[3], $row2Y, $bw, $btnH)

        $createY = $ch - $pad - $statusH - (& $sc 6) - 1 - (& $sc 8) - $createH
        $pnlCreate.SetBounds($pad, $createY, ($cw - 2 * $pad), $createH)

        # Create bar: title → name (flexes) → hint (always visible) → type → primary button.
        $btnCreateW = [Math]::Max((& $sc 116), ([System.Windows.Forms.TextRenderer]::MeasureText($btnCreate.Text, $fontBase).Width + (& $sc 28)))
        $btnCreate.SetBounds(($pnlCreate.Width - (& $sc 14) - $btnCreateW), [int](($createH - (& $sc 34)) / 2), $btnCreateW, (& $sc 34))
        $cx = & $sc 14
        $lblCreateTitle.Location = New-Object System.Drawing.Point($cx, [int](($createH - $lblCreateTitle.PreferredHeight) / 2))
        $cx = $lblCreateTitle.Right + (& $sc 10)
        $typeComboW = & $sc 110
        $reserveRight = ($pnlCreate.Width - $btnCreate.Left) + $typeComboW + (& $sc 6) + $lblType.PreferredWidth + (& $sc 12) + $lblCreateHint.PreferredWidth + (& $sc 10)
        $nameW = [Math]::Max((& $sc 120), ($pnlCreate.Width - $cx - $reserveRight))
        $fldName.SetBounds($cx, [int](($createH - (& $sc 32)) / 2), $nameW, (& $sc 32))
        $txtName.SetBounds((& $sc 10), [int](((& $sc 32) - $txtName.PreferredHeight) / 2), [Math]::Max((& $sc 40), ($nameW - (& $sc 20))), $txtName.PreferredHeight)
        $cx = $fldName.Right + (& $sc 10)
        $lblCreateHint.Location = New-Object System.Drawing.Point($cx, [int](($createH - $lblCreateHint.PreferredHeight) / 2))
        $cx = $lblCreateHint.Right + (& $sc 12)
        $lblType.Location = New-Object System.Drawing.Point($cx, [int](($createH - $lblType.PreferredHeight) / 2))
        $cmbType.SetBounds(($lblType.Right + (& $sc 6)), [int](($createH - $cmbType.PreferredHeight) / 2), $typeComboW, $cmbType.PreferredHeight)

        $pnlStatusRule.SetBounds($pad, ($createY + $createH + (& $sc 8)), ($cw - 2 * $pad), 1)
        $lblStatus.SetBounds($pad, ($createY + $createH + (& $sc 8) + 1 + (& $sc 6)), ($cw - 2 * $pad), $statusH)
    }.GetNewClosure()

    $form.Add_Load({ & $layoutHome }.GetNewClosure())
    $form.Add_Resize({ & $layoutHome; $form.Invalidate() }.GetNewClosure())
    $form.Add_Shown({ $txtSearch.Focus() | Out-Null }.GetNewClosure())
    & $layoutHome
    # Reentrancy guard: year/search handlers must not recurse when refresh mutates combos.
    $refreshState = @{ Busy = $false }

    $setStatus = {
        param([string]$Text, [string]$Kind = 'info')
        $lblStatus.Text = $Text
        switch ($Kind) {
            'ok' { $lblStatus.ForeColor = [System.Drawing.Color]::FromArgb(21, 127, 61) }
            'err' { $lblStatus.ForeColor = [System.Drawing.Color]::FromArgb(180, 35, 24) }
            default { $lblStatus.ForeColor = $uiMuted }
        }
    }.GetNewClosure()

    $getRecordKey = {
        param($Record)
        if ($null -eq $Record) { return $null }
        if (-not [string]::IsNullOrWhiteSpace([string]$Record.ProjectId)) {
            return 'id:' + ([string]$Record.ProjectId).ToLowerInvariant()
        }
        if (-not [string]::IsNullOrWhiteSpace([string]$Record.Path)) {
            return 'path:' + [IO.Path]::GetFullPath([string]$Record.Path).TrimEnd('\', '/')
        }
        return $null
    }.GetNewClosure()

    $getSelectedRecord = {
        $item = $lstProjects.SelectedItem
        if ($null -eq $item) { return $null }
        return $item.Record
    }.GetNewClosure()

    $updateDetails = {
        $rec = & $getSelectedRecord
        $labelsChanged = $false
        if ($null -eq $rec) {
            $lblDetails.Text = '选择项目查看详情'
            foreach ($button in @($btnOpen, $btnRename, $btnArchive, $btnRestore, $btnPin, $btnRepair, $btnTemplate)) {
                $button.Enabled = $false
            }
            # Restore default labels; no new controls — reuse existing button slots.
            if ($btnRepair.Text -ne '修复身份') { $btnRepair.Text = '修复身份'; $labelsChanged = $true }
            if ($btnPin.Text -ne '置顶') { $btnPin.Text = '置顶'; $labelsChanged = $true }
            if ($labelsChanged) { & $layoutHome }
            return
        }
        $statusZh = switch ([string]$rec.Status) {
            'Active' { '进行中' }
            'Archive' { '已归档' }
            default { [string]$rec.Status }
        }
        $identityZh = switch ([string]$rec.IdentityState) {
            'Registered' { '已登记' }
            'Unregistered' { '尚未登记' }
            'Damaged' { '身份损坏' }
            'DuplicateId' { '身份冲突' }
            'FutureSchema' { '需要更新程序' }
            default { [string]$rec.IdentityState }
        }
        $mutableZh = if ($rec.IsMutable) { '是' } else { '否' }
        $pinnedZh = if ($rec.IsPinned) { '是' } else { '否' }
        $isRegisteredMutable = (
            [string]$rec.IdentityState -eq 'Registered' -and
            [bool]$rec.IsMutable -and
            -not [string]::IsNullOrWhiteSpace([string]$rec.ProjectId)
        )
        $isActive = [string]$rec.Status -eq 'Active'
        $isArchive = [string]$rec.Status -eq 'Archive'
        $selectedTemplate = [string]$cmbType.SelectedItem
        $hasConcreteTemplate = -not [string]::IsNullOrWhiteSpace($selectedTemplate) -and $selectedTemplate -ne $noTemplateLabel
        $btnOpen.Enabled = $true
        $btnRename.Enabled = $isRegisteredMutable
        $btnArchive.Enabled = $isRegisteredMutable -and $isActive
        $btnRestore.Enabled = $isRegisteredMutable -and $isArchive
        $btnPin.Enabled = $isRegisteredMutable -and $isActive
        $btnTemplate.Enabled = $isRegisteredMutable -and $hasConcreteTemplate
        $btnRepair.Enabled = (
            [string]$rec.IdentityState -eq 'Unregistered' -or
            ([string]$rec.IdentityState -eq 'Damaged' -and -not [string]::IsNullOrWhiteSpace([string]$rec.ProjectId))
        )
        $detailLines = [System.Collections.Generic.List[string]]::new()
        $detailLines.Add("名称：$($rec.DisplayName)")
        $detailLines.Add("状态：$statusZh")
        $detailLines.Add("身份：$identityZh")
        $detailLines.Add("可改结构：$mutableZh")
        $detailLines.Add("文件夹：$($rec.PhysicalName)")
        $detailLines.Add("路径：$($rec.Path)")
        $detailLines.Add("置顶：$pinnedZh")
        # Unregistered: same button grid slot becomes「确认登记」(no extra chrome).
        $wantRepairLabel = if ([string]$rec.IdentityState -eq 'Unregistered') { '确认登记' } else { '修复身份' }
        if ($btnRepair.Text -ne $wantRepairLabel) {
            $btnRepair.Text = $wantRepairLabel
            $labelsChanged = $true
        }
        # Pin toggle label (registered only meaningful; still show 置顶 when unregistered).
        $wantPinLabel = if (
            (-not [string]::IsNullOrWhiteSpace([string]$rec.ProjectId)) -and
            [string]$rec.IdentityState -eq 'Registered' -and
            [bool]$rec.IsPinned
        ) { '取消置顶' } else { '置顶' }
        if ($btnPin.Text -ne $wantPinLabel) {
            $btnPin.Text = $wantPinLabel
            $labelsChanged = $true
        }
        if ($labelsChanged) { & $layoutHome }
        if ([string]$rec.IdentityState -eq 'Unregistered') {
            $detailLines.Add('提示：点右侧「确认登记」写入身份（会先预览）')
        }
        $lblDetails.Text = $detailLines -join "`n"
    }.GetNewClosure()

    $updateTemplateList = {
        $previousSelection = [string]$cmbType.SelectedItem
        $catalog = @(Get-ProjectSystemTemplateCatalog -SettingsPath $SettingsPath)
        $templateNames = [System.Collections.Generic.List[string]]::new()
        $seenTemplateNames = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
        foreach ($template in $catalog) {
            $name = [string]$template.Name
            if (
                [string]::IsNullOrWhiteSpace($name) -or
                $name.Equals($noTemplateLabel, [StringComparison]::OrdinalIgnoreCase) -or
                -not [bool]$template.IsEnabled -or
                -not $seenTemplateNames.Add($name)
            ) {
                continue
            }
            $templateNames.Add($name)
        }

        $cmbType.BeginUpdate()
        try {
            $cmbType.Items.Clear()
            [void]$cmbType.Items.Add($noTemplateLabel)
            foreach ($name in $templateNames) {
                [void]$cmbType.Items.Add($name)
            }

            $selectedIndex = 0
            if (
                -not [string]::IsNullOrWhiteSpace($previousSelection) -and
                -not $previousSelection.Equals($noTemplateLabel, [StringComparison]::OrdinalIgnoreCase)
            ) {
                for ($i = 1; $i -lt $cmbType.Items.Count; $i++) {
                    if ([string]$cmbType.Items[$i] -eq $previousSelection) {
                        $selectedIndex = $i
                        break
                    }
                }
            }
            $cmbType.SelectedIndex = $selectedIndex
        }
        finally {
            $cmbType.EndUpdate()
        }
    }.GetNewClosure()

    $updateAllLists = {
        param(
            [AllowNull()][string]$PreferredKey = $null,
            [switch]$RefreshTemplates
        )
        if ($refreshState.Busy) { return }
        $refreshState.Busy = $true
        if ([string]::IsNullOrWhiteSpace($PreferredKey) -and $null -ne $lstProjects.SelectedItem) {
            $PreferredKey = [string]$lstProjects.SelectedItem.Key
        }
        $lstProjects.Items.Clear()
        $cmbActive.Items.Clear()
        $cmbArchived.Items.Clear()
        try {
            $null = Assert-LauncherStructureReady -SettingsPath $SettingsPath -ExpectedRoot $Root
            if ($RefreshTemplates) {
                & $updateTemplateList
            }
            $query = [string]$txtSearch.Text
            $yearSel = [string]$cmbArchiveYear.SelectedItem
            $yearArg = $null
            if ($yearSel -match '^\d{4}$') { $yearArg = [int]$yearSel }

            $items = if ($null -ne $yearArg) {
                @(Get-ProjectSystemProjects -SettingsPath $SettingsPath -View Archive -ArchiveYear $yearArg -Query $query)
            }
            else {
                @(Get-ProjectSystemProjects -SettingsPath $SettingsPath -View All -Query $query)
            }

            # Refresh year dropdown from archive catalog (preserve selection when possible).
            $years = @(
                Get-ProjectSystemProjects -SettingsPath $SettingsPath -View Archive |
                    Where-Object { $null -ne $_.ArchiveYear } |
                    ForEach-Object { [int]$_.ArchiveYear } |
                    Sort-Object -Unique
            )
            $prevYear = [string]$cmbArchiveYear.SelectedItem
            $cmbArchiveYear.Items.Clear()
            [void]$cmbArchiveYear.Items.Add('全部年份')
            foreach ($y in $years) { [void]$cmbArchiveYear.Items.Add([string]$y) }
            $idx = 0
            if (-not [string]::IsNullOrWhiteSpace($prevYear)) {
                for ($i = 0; $i -lt $cmbArchiveYear.Items.Count; $i++) {
                    if ([string]$cmbArchiveYear.Items[$i] -eq $prevYear) { $idx = $i; break }
                }
            }
            $cmbArchiveYear.SelectedIndex = $idx

            # Confirmed product rule: physical folder names appear only for ambiguous duplicates.
            $nameCounts = @{}
            foreach ($p in $items) {
                $k = ([string]$p.DisplayName).ToLowerInvariant()
                $nameCounts[$k] = 1 + [int]$nameCounts[$k]
            }
            foreach ($p in $items) {
                $statusZh = switch ([string]$p.Status) {
                    'Active' { '进行中' }
                    'Archive' { '已归档' }
                    default { [string]$p.Status }
                }
                $k = ([string]$p.DisplayName).ToLowerInvariant()
                if ([int]$nameCounts[$k] -gt 1) {
                    $label = '{0} · {1} · {2}' -f $p.DisplayName, $statusZh, $p.PhysicalName
                }
                else {
                    $label = '{0} · {1}' -f $p.DisplayName, $statusZh
                }
                $item = [ProjectSystemUi.ProjectListItem]::new(
                    $label,
                    (& $getRecordKey $p),
                    $p,
                    ([string]$p.Status -eq 'Archive')
                )
                [void]$lstProjects.Items.Add($item)
                if ($p.Status -eq 'Active') {
                    [void]$cmbActive.Items.Add([string]$p.PhysicalName)
                }
                elseif ($p.Status -eq 'Archive') {
                    [void]$cmbArchived.Items.Add([string]$p.DisplayName)
                }
            }
            $restoredSelection = $false
            if (-not [string]::IsNullOrWhiteSpace($PreferredKey)) {
                for ($i = 0; $i -lt $lstProjects.Items.Count; $i++) {
                    if ([string]$lstProjects.Items[$i].Key -eq $PreferredKey) {
                        $lstProjects.SelectedIndex = $i
                        $restoredSelection = $true
                        break
                    }
                }
            }
            if (-not $restoredSelection -and $lstProjects.Items.Count -gt 0) { $lstProjects.SelectedIndex = 0 }
            if ($cmbActive.Items.Count -gt 0) { $cmbActive.SelectedIndex = 0 }
            if ($cmbArchived.Items.Count -gt 0) { $cmbArchived.SelectedIndex = 0 }
            & $updateDetails
        }
        catch {
            & $setStatus "刷新列表失败：$($_.Exception.Message)" 'err'
        }
        finally {
            $refreshState.Busy = $false
        }
    }.GetNewClosure()

    $confirmPreview = {
        param($Preview, [string]$Title)
        $changes = @($Preview.Changes) -join "`n"
        $block = @($Preview.BlockingReasons) -join "`n"
        $body = if ($Preview.CanProceed) {
            "来源：$($Preview.SourcePath)`n目标：$($Preview.TargetPath)`n`n变更：`n$changes`n`n确认执行？"
        }
        else {
            "无法继续：`n$block`n`n文件未动。"
        }
        if (-not $Preview.CanProceed) {
            [System.Windows.Forms.MessageBox]::Show($body, $Title, 'OK', 'Warning') | Out-Null
            return $false
        }
        $r = [System.Windows.Forms.MessageBox]::Show($body, $Title, 'YesNo', 'Question')
        return ($r -eq [System.Windows.Forms.DialogResult]::Yes)
    }.GetNewClosure()

    $btnRefresh.Add_Click({ & $updateAllLists -RefreshTemplates }.GetNewClosure())

    # These timers must be created in the form factory scope. A Timer created inside
    # a PowerShell event callback and then wired through another GetNewClosure loses
    # its effective callback lifetime after the outer callback returns.
    $updateCheckSession = @{
        CheckProcess       = $null
        CheckStarted       = $null
        MaintenancePath    = ''
        UpdateProcess      = $null
        HandshakePath      = ''
        HandshakeStarted   = $null
        AuthorizedToClose  = $false
    }
    $checkUpdateTimer = New-Object System.Windows.Forms.Timer
    $checkUpdateTimer.Interval = 200
    $updateHandshakeTimer = New-Object System.Windows.Forms.Timer
    $updateHandshakeTimer.Interval = 200

    $resolveMaintenancePath = {
        if (-not [string]::IsNullOrWhiteSpace($MaintenancePath)) {
            return [IO.Path]::GetFullPath($MaintenancePath)
        }
        $candidate = Join-Path $ProgramRoot 'ProjectSystem-Maintenance.ps1'
        if (Test-Path -LiteralPath $candidate -PathType Leaf) {
            return [IO.Path]::GetFullPath($candidate)
        }
        $candidate = Join-Path $PSScriptRoot 'ProjectSystem-Maintenance.ps1'
        if (Test-Path -LiteralPath $candidate -PathType Leaf) {
            return [IO.Path]::GetFullPath($candidate)
        }
        return ''
    }.GetNewClosure()

    $stopLauncherChildProcess = {
        param($Process, [bool]$KillIfRunning)
        if ($null -eq $Process) { return }
        try {
            if ($KillIfRunning -and -not $Process.HasExited) {
                $Process.Kill($true)
                [void]$Process.WaitForExit(5000)
            }
        }
        catch { }
        try { $Process.Dispose() } catch { }
    }.GetNewClosure()

    $resetCheckUi = {
        param([string]$Text)
        $lblUpdateStatus.Text = $Text
        $lblUpdateStatus.Visible = $true
        $btnCheckUpdate.Enabled = $true
        & $layoutHome
    }.GetNewClosure()

    $finishPendingUpdate = {
        param([string]$Text, [bool]$KillProcess)
        $updateHandshakeTimer.Stop()
        $handshakePath = [string]$updateCheckSession.HandshakePath
        if (-not [string]::IsNullOrWhiteSpace($handshakePath)) {
            Remove-LauncherUpdateHandshake -Path $handshakePath
        }
        $pendingProcess = $updateCheckSession.UpdateProcess
        $updateCheckSession.UpdateProcess = $null
        $updateCheckSession.HandshakePath = ''
        $updateCheckSession.HandshakeStarted = $null
        & $stopLauncherChildProcess $pendingProcess $KillProcess
        & $resetCheckUi $Text
    }.GetNewClosure()

    $checkUpdateTimer.add_Tick({
            try {
                $checkProcess = $updateCheckSession.CheckProcess
                if ($null -eq $checkProcess) {
                    $checkUpdateTimer.Stop()
                    return
                }

                if ($checkProcess.HasExited) {
                    $checkUpdateTimer.Stop()
                    $jsonText = $checkProcess.StandardOutput.ReadToEnd()
                    $errorText = $checkProcess.StandardError.ReadToEnd()
                    $updateCheckSession.CheckProcess = $null
                    & $stopLauncherChildProcess $checkProcess $false

                    try {
                        $payload = Convert-LauncherUpdateCheckJson -Json $jsonText
                        $ui = Convert-LauncherUpdateCheckStatusToUi -Status ([string]$payload.status)
                        $lblUpdateStatus.Text = [string]$ui.Text
                        if ([bool]$ui.ShowChoices) {
                            $choice = ''
                            if ($null -ne $UpdateChoiceProvider) {
                                $choice = [string](& $UpdateChoiceProvider $payload)
                            }
                            else {
                                $prompt = "发现新版本 $($payload.latestVersion)。`n当前版本：$($payload.installedVersion)"
                                $choiceDialog = New-LauncherUpdateAvailablePrompt -Body $prompt
                                try {
                                    $choice = Convert-LauncherUpdateChoiceResult -DialogResult $choiceDialog.ShowDialog($form)
                                }
                                finally {
                                    $choiceDialog.Dispose()
                                }
                            }

                            if ($choice -eq 'Update') {
                                $updateSession = Start-LauncherFormalUpdateProcess `
                                    -MaintenancePath ([string]$updateCheckSession.MaintenancePath) `
                                    -ProgramRoot $ProgramRoot `
                                    -SettingsPath $SettingsPath `
                                    -ReleaseId ([string]$payload.releaseId) `
                                    -Tag ([string]$payload.tag) `
                                    -AssetId ([string]$payload.assetId) `
                                    -Digest ([string]$payload.digest) `
                                    -WaitForPid $PID
                                $updateCheckSession.UpdateProcess = $updateSession.Process
                                $updateCheckSession.HandshakePath = $updateSession.HandshakePath
                                $updateCheckSession.HandshakeStarted = [datetime]::UtcNow
                                $updateHandshakeTimer.Start()
                                return
                            }
                            if ($choice -eq 'Notes' -and -not [string]::IsNullOrWhiteSpace([string]$payload.htmlUrl)) {
                                Start-Process -FilePath ([string]$payload.htmlUrl) | Out-Null
                            }
                        }
                        $btnCheckUpdate.Enabled = $true
                        & $layoutHome
                    }
                    catch {
                        $detail = $_.Exception.Message
                        if (-not [string]::IsNullOrWhiteSpace($errorText)) {
                            $detail = "$detail；$($errorText.Trim())"
                        }
                        & $resetCheckUi "检查更新失败：$detail"
                    }
                    return
                }

                $startedAt = $updateCheckSession.CheckStarted
                if ($null -ne $startedAt -and (([datetime]::UtcNow - [datetime]$startedAt).TotalSeconds -gt $UpdateCheckTimeoutSeconds)) {
                    $checkUpdateTimer.Stop()
                    $updateCheckSession.CheckProcess = $null
                    & $stopLauncherChildProcess $checkProcess $true
                    & $resetCheckUi '检查更新超时。'
                }
            }
            catch {
                $failedProcess = $updateCheckSession.CheckProcess
                $updateCheckSession.CheckProcess = $null
                $checkUpdateTimer.Stop()
                & $stopLauncherChildProcess $failedProcess $true
                & $resetCheckUi "检查更新失败：$($_.Exception.Message)"
            }
        }.GetNewClosure())

    $updateHandshakeTimer.add_Tick({
            try {
                $handshakeProcess = $updateCheckSession.UpdateProcess
                $handshakePath = [string]$updateCheckSession.HandshakePath
                $handshake = $null
                if (-not [string]::IsNullOrWhiteSpace($handshakePath)) {
                    $handshake = Read-LauncherUpdateHandshake -Path $handshakePath
                }

                if ($null -ne $handshake -and [bool]$handshake.ok) {
                    $updateHandshakeTimer.Stop()
                    Remove-LauncherUpdateHandshake -Path $handshakePath
                    $updateCheckSession.UpdateProcess = $null
                    $updateCheckSession.HandshakePath = ''
                    $updateCheckSession.HandshakeStarted = $null
                    $updateCheckSession.AuthorizedToClose = $true
                    & $stopLauncherChildProcess $handshakeProcess $false
                    $form.Close()
                    return
                }
                if ($null -ne $handshake -and -not [bool]$handshake.ok) {
                    & $finishPendingUpdate "无法开始更新：$($handshake.detail)" $true
                    return
                }
                if ($null -ne $handshakeProcess -and $handshakeProcess.HasExited) {
                    & $finishPendingUpdate '更新进程在取得资格前已退出。' $false
                    return
                }
                $handshakeStarted = $updateCheckSession.HandshakeStarted
                if ($null -ne $handshakeStarted -and (([datetime]::UtcNow - [datetime]$handshakeStarted).TotalSeconds -gt $UpdateHandshakeTimeoutSeconds)) {
                    & $finishPendingUpdate '更新启动超时，主界面保持打开。' $true
                }
            }
            catch {
                & $finishPendingUpdate "无法开始更新：$($_.Exception.Message)" $true
            }
        }.GetNewClosure())

    $btnCheckUpdate.Add_Click({
            if ($null -ne $updateCheckSession.CheckProcess -or $null -ne $updateCheckSession.UpdateProcess) {
                return
            }
            $btnCheckUpdate.Enabled = $false
            $lblUpdateStatus.Text = '正在检查更新…'
            $lblUpdateStatus.Visible = $true
            & $layoutHome

            try {
                $maintenance = [string](& $resolveMaintenancePath)
                if ([string]::IsNullOrWhiteSpace($maintenance) -or -not (Test-Path -LiteralPath $maintenance -PathType Leaf)) {
                    & $resetCheckUi '找不到维护脚本。'
                    return
                }

                $psi = New-Object System.Diagnostics.ProcessStartInfo
                $psi.FileName = (Get-Command pwsh.exe -ErrorAction Stop).Source
                $psi.UseShellExecute = $false
                $psi.CreateNoWindow = $true
                $psi.RedirectStandardOutput = $true
                $psi.RedirectStandardError = $true
                foreach ($argument in @(
                        '-NoProfile', '-File', $maintenance,
                        '-Action', 'Check',
                        '-ProgramRoot', $ProgramRoot,
                        '-SettingsPath', $SettingsPath,
                        '-Json', '-TimeoutSeconds', ([string]$UpdateCheckTimeoutSeconds)
                    )) {
                    [void]$psi.ArgumentList.Add([string]$argument)
                }

                $checkProcess = [System.Diagnostics.Process]::Start($psi)
                if ($null -eq $checkProcess) {
                    throw 'Failed to start update-check process.'
                }
                $updateCheckSession.CheckProcess = $checkProcess
                $updateCheckSession.CheckStarted = [datetime]::UtcNow
                $updateCheckSession.MaintenancePath = $maintenance
                $checkUpdateTimer.Start()
            }
            catch {
                $failedProcess = $updateCheckSession.CheckProcess
                $updateCheckSession.CheckProcess = $null
                & $stopLauncherChildProcess $failedProcess $true
                & $resetCheckUi "检查更新失败：$($_.Exception.Message)"
            }
        }.GetNewClosure())

    $form.add_FormClosing({
            $checkUpdateTimer.Stop()
            $checkProcess = $updateCheckSession.CheckProcess
            $updateCheckSession.CheckProcess = $null
            & $stopLauncherChildProcess $checkProcess $true

            if (-not [bool]$updateCheckSession.AuthorizedToClose) {
                $updateHandshakeTimer.Stop()
                $handshakePath = [string]$updateCheckSession.HandshakePath
                if (-not [string]::IsNullOrWhiteSpace($handshakePath)) {
                    Remove-LauncherUpdateHandshake -Path $handshakePath
                }
                $pendingProcess = $updateCheckSession.UpdateProcess
                $updateCheckSession.UpdateProcess = $null
                & $stopLauncherChildProcess $pendingProcess $true
            }
        }.GetNewClosure())
    $form.add_FormClosed({
            $checkUpdateTimer.Dispose()
            $updateHandshakeTimer.Dispose()
        }.GetNewClosure())
    $txtSearch.Add_TextChanged({ & $updateAllLists }.GetNewClosure())
    $cmbArchiveYear.Add_SelectedIndexChanged({ & $updateAllLists }.GetNewClosure())
    $lstProjects.Add_SelectedIndexChanged({ & $updateDetails }.GetNewClosure())
    $cmbType.Add_SelectedIndexChanged({ & $updateDetails }.GetNewClosure())
    # Enter in the name box creates directly (confirmed quick path); double-click / Enter opens the selected project.
    $txtName.Add_KeyDown({
            param($sender, $e)
            if ($e.KeyCode -eq [System.Windows.Forms.Keys]::Enter) {
                $e.SuppressKeyPress = $true
                $btnCreate.PerformClick()
            }
        }.GetNewClosure())
    $lstProjects.Add_DoubleClick({ $btnOpen.PerformClick() }.GetNewClosure())
    $lstProjects.Add_KeyDown({
            param($sender, $e)
            if ($e.KeyCode -eq [System.Windows.Forms.Keys]::Enter) {
                $e.SuppressKeyPress = $true
                $btnOpen.PerformClick()
            }
        }.GetNewClosure())

    $btnInbox.Add_Click({
            try {
                $state = Get-ProjectSystemState -SettingsPath $SettingsPath
                if (-not $state.Ok -or $state.Mode -ne 'Ready') { throw "未就绪：$($state.UserMessage)" }
                $inbox = Join-Path $state.ProjectRoot '00-Inbox'
                Open-ProjectFolder -Path $inbox
                & $setStatus "已打开收件箱：$inbox" 'ok'
            }
            catch {
                & $setStatus "打开收件箱失败：$($_.Exception.Message)" 'err'
            }
        }.GetNewClosure())

    $btnPin.Add_Click({
            try {
                $rec = & $getSelectedRecord
                if (
                    $null -eq $rec -or
                    [string]::IsNullOrWhiteSpace([string]$rec.ProjectId) -or
                    [string]$rec.IdentityState -ne 'Registered' -or
                    -not [bool]$rec.IsMutable -or
                    [string]$rec.Status -ne 'Active'
                ) {
                    & $setStatus '请选择已登记项目再置顶或取消置顶。' 'err'
                    return
                }
                $newPinned = -not [bool]$rec.IsPinned
                $null = Set-ProjectSystemProjectPreference -SettingsPath $SettingsPath -ProjectId ([guid]$rec.ProjectId) -IsPinned $newPinned
                & $updateAllLists
                if ($newPinned) {
                    & $setStatus '已置顶（仅本机偏好）。' 'ok'
                }
                else {
                    & $setStatus '已取消置顶（仅本机偏好）。' 'ok'
                }
            }
            catch {
                & $setStatus "置顶操作失败：$($_.Exception.Message)" 'err'
            }
        }.GetNewClosure())

    $btnOpen.Add_Click({
            try {
                $rec = & $getSelectedRecord
                if ($null -eq $rec) { & $setStatus '请先选择项目。' 'err'; return }
                if (-not [string]::IsNullOrWhiteSpace([string]$rec.ProjectId) -and $rec.IdentityState -eq 'Registered') {
                    $null = Open-ProjectSystemProject -SettingsPath $SettingsPath -ProjectId ([guid]$rec.ProjectId)
                }
                else {
                    $null = Open-ProjectSystemProject -SettingsPath $SettingsPath -Path $rec.Path
                }
                & $setStatus "已打开：$($rec.Path)" 'ok'
            }
            catch {
                & $setStatus "打开失败：$($_.Exception.Message)" 'err'
            }
        }.GetNewClosure())

    $btnCreate.Add_Click({
            try {
                $null = Assert-LauncherStructureReady -SettingsPath $SettingsPath -ExpectedRoot $Root
                $name = $txtName.Text
                $created = New-ProjectSystemProject -SettingsPath $SettingsPath -DisplayName $name
                $type = [string]$cmbType.SelectedItem
                if (-not [string]::IsNullOrWhiteSpace($type) -and $type -ne $noTemplateLabel) {
                    try {
                        $tplPrev = Get-ProjectSystemTemplatePreview -SettingsPath $SettingsPath -ProjectId ([guid]$created.ProjectId) -TemplateName $type
                        $null = Invoke-ProjectSystemTemplate -SettingsPath $SettingsPath -Preview $tplPrev -Confirmed
                    }
                    catch {
                        # Template optional; project already created.
                    }
                }
                $txtName.Text = ''
                & $updateAllLists
                try { Open-ProjectFolder -Path $created.Path } catch { }
                & $setStatus "已创建：$($created.DisplayName)" 'ok'
            }
            catch {
                & $setStatus "创建失败：$($_.Exception.Message)" 'err'
                [System.Windows.Forms.MessageBox]::Show("创建失败。`n`n$($_.Exception.Message)", '创建失败', 'OK', 'Warning') | Out-Null
            }
        }.GetNewClosure())

    $btnArchive.Add_Click({
            try {
                $rec = & $getSelectedRecord
                if ($null -eq $rec) {
                    & $setStatus '请选择可归档的项目。' 'err'
                    return
                }
                if (
                    [string]$rec.Status -ne 'Active' -or
                    [string]$rec.IdentityState -ne 'Registered' -or
                    -not [bool]$rec.IsMutable -or
                    [string]::IsNullOrWhiteSpace([string]$rec.ProjectId)
                ) {
                    & $setStatus '当前高亮项目不可归档；请确认它处于“进行中”且身份正常。文件未动。' 'err'
                    return
                }
                $plan = Invoke-LauncherBusyAction `
                    -Form $form `
                    -StatusLabel $lblStatus `
                    -Button $btnArchive `
                    -SetStatus $setStatus `
                    -StatusText '正在准备归档预览，请稍候……' `
                    -Action {
                        $null = Assert-LauncherStructureReady -SettingsPath $SettingsPath -ExpectedRoot $Root
                        Get-ProjectSystemOperationPreview -SettingsPath $SettingsPath -ProjectId ([guid]$rec.ProjectId) -Kind Archive -ArchiveYear ([datetime]::UtcNow.Year)
                    }
                if (-not (& $confirmPreview $plan '确认归档')) {
                    & $setStatus '已取消归档。文件未动。' 'info'
                    return
                }
                $result = Invoke-LauncherBusyAction `
                    -Form $form `
                    -StatusLabel $lblStatus `
                    -Button $btnArchive `
                    -SetStatus $setStatus `
                    -StatusText '正在归档并验证，请稍候……' `
                    -Action {
                        $null = Assert-LauncherStructureReady -SettingsPath $SettingsPath -ExpectedRoot $Root
                        Invoke-ProjectSystemOperation -SettingsPath $SettingsPath -Preview $plan -Confirmed
                    }
                & $setStatus $result.UserMessage 'ok'
                & $updateAllLists
            }
            catch {
                & $setStatus "归档失败：$($_.Exception.Message)" 'err'
            }
        }.GetNewClosure())

    $btnRestore.Add_Click({
            try {
                $null = Assert-LauncherStructureReady -SettingsPath $SettingsPath -ExpectedRoot $Root
                $rec = & $getSelectedRecord
                if ($null -eq $rec) {
                    & $setStatus '请先选择一个已完成的项目。' 'err'
                    return
                }
                if (
                    [string]$rec.Status -ne 'Archive' -or
                    [string]$rec.IdentityState -ne 'Registered' -or
                    -not [bool]$rec.IsMutable -or
                    [string]::IsNullOrWhiteSpace([string]$rec.ProjectId)
                ) {
                    & $setStatus '当前高亮项目不可恢复；请确认它已归档且身份正常。文件未动。' 'err'
                    return
                }
                $plan = Get-ProjectSystemOperationPreview -SettingsPath $SettingsPath -ProjectId ([guid]$rec.ProjectId) -Kind Restore
                if (-not (& $confirmPreview $plan '确认恢复')) {
                    & $setStatus '已取消恢复。文件未动。' 'info'
                    return
                }
                $null = Assert-LauncherStructureReady -SettingsPath $SettingsPath -ExpectedRoot $Root
                $result = Invoke-ProjectSystemOperation -SettingsPath $SettingsPath -Preview $plan -Confirmed
                & $setStatus $result.UserMessage 'ok'
                & $updateAllLists
            }
            catch {
                & $setStatus "恢复失败：$($_.Exception.Message)" 'err'
            }
        }.GetNewClosure())

    $btnRename.Add_Click({
            try {
                $rec = & $getSelectedRecord
                if (
                    $null -eq $rec -or
                    [string]::IsNullOrWhiteSpace([string]$rec.ProjectId) -or
                    [string]$rec.IdentityState -ne 'Registered' -or
                    -not [bool]$rec.IsMutable
                ) {
                    & $setStatus '请选择已登记项目再改名。' 'err'
                    return
                }
                $inputForm = New-LauncherRenameDialog -InitialName ([string]$rec.DisplayName) -DpiScale $dpiScale
                $inputBox = $inputForm.Controls['txtRename']
                $dr = $inputForm.ShowDialog($form)
                $input = $inputBox.Text
                $inputForm.Dispose()
                if ($dr -ne [System.Windows.Forms.DialogResult]::OK -or [string]::IsNullOrWhiteSpace($input)) {
                    & $setStatus '已取消改名。' 'info'
                    return
                }
                $plan = Get-ProjectSystemOperationPreview -SettingsPath $SettingsPath -ProjectId ([guid]$rec.ProjectId) -Kind Rename -DisplayName $input
                if (-not (& $confirmPreview $plan '确认改名')) { return }
                $null = Assert-LauncherStructureReady -SettingsPath $SettingsPath -ExpectedRoot $Root
                $null = Invoke-ProjectSystemOperation -SettingsPath $SettingsPath -Preview $plan -Confirmed
                & $updateAllLists
                & $setStatus '改名完成。' 'ok'
            }
            catch {
                & $setStatus "改名失败：$($_.Exception.Message)" 'err'
            }
        }.GetNewClosure())

    $btnRepair.Add_Click({
            try {
                $rec = & $getSelectedRecord
                if ($null -eq $rec) { & $setStatus '请选择项目。' 'err'; return }

                # Same control slot: Unregistered → confirm registration; otherwise identity repair.
                if ([string]$rec.IdentityState -eq 'Unregistered') {
                    $null = Assert-LauncherStructureReady -SettingsPath $SettingsPath -ExpectedRoot $Root
                    $preview = Get-ProjectSystemRegistrationPreview -SettingsPath $SettingsPath -Path ([string]$rec.Path)
                    if (-not $preview.Ok) {
                        $block = @($preview.Blockers) -join "`n"
                        [System.Windows.Forms.MessageBox]::Show(
                            "无法登记：`n$block`n`n未写入任何文件。",
                            '确认登记',
                            'OK',
                            'Warning'
                        ) | Out-Null
                        & $setStatus "登记被拒绝：$block" 'err'
                        return
                    }
                    $createdShow = try {
                        ([datetime]$preview.ProposedCreatedAt).ToLocalTime().ToString('yyyy-MM-dd HH:mm')
                    }
                    catch {
                        [string]$preview.ProposedCreatedAt
                    }
                    $files = @($preview.FilesToCreate) -join "`n"
                    $body = @(
                        '将为该普通文件夹写入最小身份文件（可撤销思路：仅新增 ProjectSystem.json，不移动文件夹）。'
                        ''
                        "路径：$($preview.Path)"
                        "显示名称：$($preview.DisplayName)"
                        "项目 ID：$($preview.ProposedProjectId)"
                        "创建时间（拟写入）：$createdShow"
                        ''
                        '将创建：'
                        $files
                        ''
                        '不会覆盖已有文件；含联接/符号链接的项目第一版不能登记。'
                        ''
                        '确认登记？'
                    ) -join "`n"
                    $r = [System.Windows.Forms.MessageBox]::Show($body, '确认登记', 'YesNo', 'Question')
                    if ($r -ne [System.Windows.Forms.DialogResult]::Yes) { return }
                    $null = Assert-LauncherStructureReady -SettingsPath $SettingsPath -ExpectedRoot $Root
                    $registered = Invoke-ProjectSystemRegistration `
                        -SettingsPath $SettingsPath `
                        -Path ([string]$preview.Path) `
                        -ProjectId ([guid]$preview.ProposedProjectId) `
                        -CreatedAt ([datetime]$preview.ProposedCreatedAt) `
                        -Confirmed
                    & $updateAllLists -PreferredKey (& $getRecordKey $registered)
                    & $setStatus "已登记：$($preview.DisplayName)" 'ok'
                    return
                }

                $id = $rec.ProjectId
                if ([string]::IsNullOrWhiteSpace([string]$id)) {
                    & $setStatus '无法修复：缺少 ProjectId。请从目录选择损坏项对应的已知 ID。' 'err'
                    return
                }
                $plan = Get-ProjectSystemIdentityRepairPreview -SettingsPath $SettingsPath -ProjectId ([guid]$id) -RepairKind RecreateIdentity
                $msg = if ($plan.CanProceed) {
                    "修复预览：`n$(@($plan.Changes) -join "`n")`n`n确认？"
                }
                else {
                    "无法修复：`n$(@($plan.BlockingReasons) -join "`n")"
                }
                if (-not $plan.CanProceed) {
                    [System.Windows.Forms.MessageBox]::Show($msg, '身份修复', 'OK', 'Warning') | Out-Null
                    return
                }
                $r = [System.Windows.Forms.MessageBox]::Show($msg, '身份修复', 'YesNo', 'Question')
                if ($r -ne [System.Windows.Forms.DialogResult]::Yes) { return }
                $null = Invoke-ProjectSystemIdentityRepair -SettingsPath $SettingsPath -Preview $plan -Confirmed
                & $updateAllLists
                & $setStatus '身份修复完成。' 'ok'
            }
            catch {
                & $setStatus "操作失败：$($_.Exception.Message)" 'err'
            }
        }.GetNewClosure())

    $btnTemplate.Add_Click({
            try {
                $rec = & $getSelectedRecord
                if ($null -eq $rec -or [string]::IsNullOrWhiteSpace([string]$rec.ProjectId)) {
                    & $setStatus '请选择已登记项目再应用模板。' 'err'
                    return
                }
                $type = [string]$cmbType.SelectedItem
                if ([string]::IsNullOrWhiteSpace($type) -or $type -eq $noTemplateLabel) {
                    & $setStatus '请先选择一个具体模板。' 'err'
                    return
                }
                $plan = Get-ProjectSystemTemplatePreview -SettingsPath $SettingsPath -ProjectId ([guid]$rec.ProjectId) -TemplateName $type
                $warn = @($plan.Warnings) -join "`n"
                $body = "模板：$type`n将创建目录 $($plan.CreateDirectories.Count) 个、文件 $($plan.CreateFiles.Count) 个；跳过 $($plan.Skipped.Count) 个。`n$warn`n`n确认应用？（不覆盖已有文件）"
                $r = [System.Windows.Forms.MessageBox]::Show($body, '应用模板', 'YesNo', 'Question')
                if ($r -ne [System.Windows.Forms.DialogResult]::Yes) { return }
                $null = Invoke-ProjectSystemTemplate -SettingsPath $SettingsPath -Preview $plan -Confirmed
                & $updateAllLists
                & $setStatus '模板已增量应用。' 'ok'
            }
            catch {
                & $setStatus "模板失败：$($_.Exception.Message)" 'err'
            }
        }.GetNewClosure())

    $btnUndo.Add_Click({
            try {
                $undo = Get-ProjectSystemUndoState -SettingsPath $SettingsPath
                if (-not $undo.CanProceed) {
                    [System.Windows.Forms.MessageBox]::Show("无法撤销：`n$(@($undo.BlockingReasons) -join "`n")", '撤销', 'OK', 'Warning') | Out-Null
                    return
                }
                $r = [System.Windows.Forms.MessageBox]::Show("撤销最近的 $($undo.Kind)？", '撤销', 'YesNo', 'Question')
                if ($r -ne [System.Windows.Forms.DialogResult]::Yes) { return }
                $null = Invoke-ProjectSystemUndo -SettingsPath $SettingsPath -Confirmed
                & $updateAllLists
                & $setStatus '已撤销上次操作。' 'ok'
            }
            catch {
                & $setStatus "撤销失败：$($_.Exception.Message)" 'err'
            }
        }.GetNewClosure())

    try {
        & $updateAllLists -RefreshTemplates
    }
    catch {
        & $setStatus "初始化失败：$($_.Exception.Message)" 'err'
    }

    return $form
}

function Get-LauncherControlByName {
    param(
        [Parameter(Mandatory)]$Root,
        [Parameter(Mandatory)][string]$Name
    )
    $stack = [System.Collections.Generic.Stack[object]]::new()
    $stack.Push($Root)
    while ($stack.Count -gt 0) {
        $c = $stack.Pop()
        if ($c -is [System.Windows.Forms.Control]) {
            if ([string]$c.Name -eq $Name) { return $c }
            foreach ($child in @($c.Controls)) { $stack.Push($child) }
        }
    }
    return $null
}

function Get-LauncherAllControls {
    param([Parameter(Mandatory)]$Root)
    $list = [System.Collections.Generic.List[object]]::new()
    $stack = [System.Collections.Generic.Stack[object]]::new()
    $stack.Push($Root)
    while ($stack.Count -gt 0) {
        $c = $stack.Pop()
        if ($c -is [System.Windows.Forms.Control]) {
            $list.Add($c)
            foreach ($child in @($c.Controls)) { $stack.Push($child) }
        }
    }
    return @($list.ToArray())
}

# --- SelfTest: construct only, no ShowDialog / Application.Run; never moves projects ---
if ($SelfTest) {
    try {
        Write-Output "STATE_MODE=$($projectState.Mode)"
        if ($projectState.Mode -eq 'Ready') {
            $form = New-LauncherForm -Root $ProjectsRoot -SettingsPath $SettingsPath
            $required = @(
                'txtName', 'cmbType', 'btnCreate',
                'cmbActive', 'btnArchive', 'btnRefresh',
                'cmbArchived', 'btnRestore',
                'lblStatus',
                'homeView', 'txtSearch', 'cmbArchiveYear', 'lstProjects', 'pnlDetails',
                'btnInbox', 'btnCheckUpdate', 'btnPin', 'btnOpen', 'btnRename', 'btnRepair', 'btnTemplate'
            )
            foreach ($n in $required) {
                $ctrl = Get-LauncherControlByName -Root $form -Name $n
                if (-not $ctrl) {
                    throw "缺少控件：$n"
                }
            }
            $allControls = @(Get-LauncherAllControls -Root $form)
            if ($allControls.Count -lt 12) {
                throw "控件数量异常：$($allControls.Count)"
            }
            $cmb = Get-LauncherControlByName -Root $form -Name 'cmbType'
            $actualTypes = @()
            foreach ($item in $cmb.Items) { $actualTypes += [string]$item }
            $typeList = ($actualTypes -join ',')
            Write-Output "TYPE_LIST=$typeList"
            $catalogTemplateNames = @(
                Get-ProjectSystemTemplateCatalog -SettingsPath $SettingsPath |
                    Where-Object {
                        [bool]$_.IsEnabled -and
                        -not [string]::IsNullOrWhiteSpace([string]$_.Name) -and
                        -not ([string]$_.Name).Equals('不使用模板', [StringComparison]::OrdinalIgnoreCase)
                    } |
                    ForEach-Object { [string]$_.Name }
            )
            $want = @('不使用模板') + $catalogTemplateNames
            if ($actualTypes.Count -ne $want.Count) {
                throw "类型下拉框数量应为 $($want.Count)，实际为 $($actualTypes.Count)：$typeList"
            }
            for ($i = 0; $i -lt $want.Count; $i++) {
                if ($actualTypes[$i] -ne $want[$i]) {
                    throw "类型下拉框顺序/内容不符：期望 $($want -join ',')，实际 $typeList"
                }
            }
            $dupes = $actualTypes | Group-Object | Where-Object { $_.Count -ne 1 }
            if ($dupes) {
                throw "类型下拉框有重复项：$typeList"
            }
            $btnR = Get-LauncherControlByName -Root $form -Name 'btnRestore'
            $cmbA = Get-LauncherControlByName -Root $form -Name 'cmbArchived'
            if (-not $btnR -or -not $cmbA) {
                throw '新增恢复控件未加载'
            }
            $list = Get-LauncherControlByName -Root $form -Name 'lstProjects'
            if ($list -isnot [ProjectSystemUi.ProjectListBox] -or $list.DrawMode -ne [System.Windows.Forms.DrawMode]::OwnerDrawFixed) {
                throw '项目列表必须使用编译后的 ProjectListBox 所有者绘制控件'
            }
            Write-Output 'HOME_COMPILED_LIST_OK=1'
            if ($list.Items.Count -gt 0) {
                foreach ($item in @($list.Items)) {
                    if (
                        $item -isnot [ProjectSystemUi.ProjectListItem] -or
                        $null -eq $item.Record -or
                        [string]::IsNullOrWhiteSpace([string]$item.Key) -or
                        [string]::IsNullOrWhiteSpace([string]$item.Label)
                    ) {
                        throw '可见列表项必须直接携带 Label、稳定 Key 和 ProjectRecord'
                    }
                }
                Write-Output 'HOME_SELECTION_MODEL_OK=1'
            }

            $activeIndex = -1
            $archiveIndex = -1
            for ($i = 0; $i -lt $list.Items.Count; $i++) {
                if ([string]$list.Items[$i].Record.Status -eq 'Active' -and $activeIndex -lt 0) { $activeIndex = $i }
                if ([string]$list.Items[$i].Record.Status -eq 'Archive' -and $archiveIndex -lt 0) { $archiveIndex = $i }
            }
            if ($activeIndex -ge 0 -and $archiveIndex -ge 0) {
                $btnArchiveState = Get-LauncherControlByName -Root $form -Name 'btnArchive'
                $btnRestoreState = Get-LauncherControlByName -Root $form -Name 'btnRestore'
                $btnPinState = Get-LauncherControlByName -Root $form -Name 'btnPin'
                $btnTemplateState = Get-LauncherControlByName -Root $form -Name 'btnTemplate'
                $list.SelectedIndex = $activeIndex
                if (-not $btnArchiveState.Enabled -or $btnRestoreState.Enabled -or -not $btnPinState.Enabled) {
                    throw '进行中项目必须允许归档/置顶，并禁用恢复'
                }
                if ([string]$cmb.SelectedItem -ne '不使用模板' -or $btnTemplateState.Enabled) {
                    throw '模板必须默认不使用，且此时应用模板按钮必须禁用'
                }
                if ($catalogTemplateNames.Count -gt 0) {
                    $cmb.SelectedItem = $catalogTemplateNames[0]
                    if (-not $btnTemplateState.Enabled) {
                        throw '选择具体模板后，已登记可变项目必须允许应用模板'
                    }
                    $cmb.SelectedItem = '不使用模板'
                    if ($btnTemplateState.Enabled) {
                        throw '切回不使用模板后，应用模板按钮必须立即禁用'
                    }
                }
                Write-Output 'HOME_TEMPLATE_OPTIONAL_OK=1'
                $list.SelectedIndex = $archiveIndex
                if ($btnArchiveState.Enabled -or -not $btnRestoreState.Enabled -or $btnPinState.Enabled) {
                    throw '已归档项目必须允许恢复，并禁用归档/置顶'
                }
                Write-Output 'HOME_ACTION_STATE_OK=1'
            }

            $renameDialog = New-LauncherRenameDialog -InitialName 'DPI 名称测试' -DpiScale 2.0
            try {
                $renameControls = @(Get-LauncherAllControls -Root $renameDialog | Where-Object { $_ -ne $renameDialog })
                foreach ($control in $renameControls) {
                    if ($control.Left -lt 0 -or $control.Top -lt 0 -or $control.Right -gt $renameDialog.ClientSize.Width -or $control.Bottom -gt $renameDialog.ClientSize.Height) {
                        throw "改名窗口控件越界：$($control.Name) bounds=$($control.Bounds) client=$($renameDialog.ClientSize)"
                    }
                }
                $renameOk = Get-LauncherControlByName -Root $renameDialog -Name 'btnRenameOk'
                $renameCancel = Get-LauncherControlByName -Root $renameDialog -Name 'btnRenameCancel'
                if ($renameOk.Bounds.IntersectsWith($renameCancel.Bounds)) { throw '改名窗口确定/取消按钮重叠' }
            }
            finally {
                $renameDialog.Dispose()
            }
            Write-Output 'RENAME_LAYOUT_OK=1'
            Write-Output 'RESTORE_CONTROLS_OK=1'
            Write-Output 'READY_PROJECT_CONTROLS_OK=1'
            Write-Output 'HOME_CONTROLS_OK=1'
        }
        else {
            # Only FirstRun may read/show legacy config candidates. Blocked stays diagnostic-only.
            $legacyInfo = $null
            if ($projectState.Mode -eq 'FirstRun') {
                $legacyInfo = Get-LauncherLegacyConfigCandidate -ProgramRoot $ProgramRoot
            }
            $form = New-LauncherStateGateForm -State $projectState -SettingsPath $SettingsPath -LegacyCandidateInfo $legacyInfo
            # Tree walk: diagnostic may live inside the card panel.
            $routeButton = Get-LauncherControlByName -Root $form -Name 'btnSetupRoute'
            $diagnostic = Get-LauncherControlByName -Root $form -Name 'lblStateDiagnostic'
            $importButton = Get-LauncherControlByName -Root $form -Name 'btnImportLegacy'
            $buttons = @(Get-LauncherAllControls -Root $form | Where-Object { $_ -is [System.Windows.Forms.Button] })
            $projectControls = @('txtName', 'cmbType', 'btnCreate', 'cmbActive', 'btnArchive', 'btnRefresh', 'cmbArchived', 'btnRestore')
            foreach ($name in $projectControls) {
                if (Get-LauncherControlByName -Root $form -Name $name) {
                    throw "非就绪状态不应显示项目控件：$name"
                }
            }
            $expectedButtonCount = if ($null -ne $importButton) { 2 } else { 1 }
            if ($null -eq $routeButton -or $null -eq $diagnostic -or $buttons.Count -ne $expectedButtonCount) {
                throw "非就绪状态按钮布局异常：route=$([bool]$routeButton) import=$([bool]$importButton) count=$($buttons.Count)"
            }
            if ($projectState.Mode -eq 'FirstRun') {
                if ($routeButton.Text -notmatch '设置') {
                    throw "首次使用路线应为设置：$($routeButton.Text)"
                }
                Write-Output 'FIRST_RUN_SETUP_ROUTE_OK=1'
                if ($null -ne $legacyInfo -and -not [string]::IsNullOrWhiteSpace([string]$legacyInfo.Candidate)) {
                    if ($null -eq $importButton) {
                        throw '检测到旧配置候选时必须显示确认导入按钮'
                    }
                    if ($diagnostic.Text -notmatch [regex]::Escape([string]$legacyInfo.Candidate)) {
                        throw '首次使用必须展示旧配置 ProjectsRoot 候选'
                    }
                    Write-Output 'LEGACY_CANDIDATE_SHOWN=1'
                    Write-Output ("LEGACY_CANDIDATE={0}" -f [IO.Path]::GetFullPath([string]$legacyInfo.Candidate))
                    # SelfTest never clicks import; absence of settings after load proves zero write.
                    if (Test-Path -LiteralPath $SettingsPath) {
                        throw 'SelfTest FirstRun must not create settings without confirmation'
                    }
                    Write-Output 'LEGACY_UNCONFIRMED_ZERO_WRITE=1'
                }
            }
            elseif ($projectState.Mode -eq 'Blocked') {
                if ($null -ne $importButton) {
                    throw '阻塞状态不得显示旧配置导入按钮'
                }
                if ($routeButton.Text -notmatch '修复|诊断') {
                    throw "阻塞状态路线应为诊断或修复：$($routeButton.Text)"
                }
                if ($diagnostic.Text -notmatch [regex]::Escape([string]$projectState.UserMessage)) {
                    throw '阻塞状态必须显示诊断信息'
                }
                if ($diagnostic.Text -notmatch [regex]::Escape([string]$projectState.SettingsPath)) {
                    throw '阻塞状态必须显示精确设置文件路径'
                }
                $problemSummaries = @(Get-LauncherStateProblemSummary -Problems @($projectState.Problems))
                foreach ($problemSummary in $problemSummaries) {
                    if ($diagnostic.Text -notmatch [regex]::Escape($problemSummary)) {
                        throw "阻塞状态必须显示整理后的诊断原因：$problemSummary"
                    }
                }
                Write-Output "BLOCKED_SETTINGS_PATH=$([string]$projectState.SettingsPath)"
                Write-Output "BLOCKED_PROBLEMS=$($problemSummaries -join ' | ')"
                Write-Output 'BLOCKED_DIAGNOSTIC_ROUTE_OK=1'
                Write-Output 'BLOCKED_NO_LEGACY_IMPORT=1'
            }
            else {
                throw "未知的项目系统状态：$($projectState.Mode)"
            }
        }
        $form.Dispose()
        Write-Output 'GUI_LOAD_OK=1'
        exit 0
    }
    catch {
        Write-Output 'GUI_LOAD_OK=0'
        Write-Output $_.Exception.Message
        exit 1
    }
}

# --- Normal GUI ---
try {
    $form = if ($projectState.Mode -eq 'Ready') {
        New-LauncherForm -Root $ProjectsRoot -SettingsPath $SettingsPath
    }
    else {
        $legacyInfo = $null
        if ($projectState.Mode -eq 'FirstRun') {
            $legacyInfo = Get-LauncherLegacyConfigCandidate -ProgramRoot $ProgramRoot
        }
        New-LauncherStateGateForm -State $projectState -SettingsPath $SettingsPath -LegacyCandidateInfo $legacyInfo
    }
    [void]$form.ShowDialog()
    $form.Dispose()
    exit 0
}
catch {
    try {
        [System.Windows.Forms.MessageBox]::Show(
            "启动失败：`n$($_.Exception.Message)`n`n文件未被改动。可尝试重新运行安装脚本。",
            '项目系统',
            [System.Windows.Forms.MessageBoxButtons]::OK,
            [System.Windows.Forms.MessageBoxIcon]::Error
        ) | Out-Null
    }
    catch {
        Write-Error $_.Exception.Message
    }
    exit 1
}
