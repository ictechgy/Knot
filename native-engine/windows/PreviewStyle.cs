// SPDX-License-Identifier: GPL-3.0-only
using System;
using System.Drawing;
using System.Drawing.Drawing2D;
using System.Windows.Forms;

namespace Knot.NativePreview
{
    // Paint the actual packaged icon through GDI+ instead of converting its
    // PNG-compressed ICO frame to a PictureBox bitmap. Used by production too.
    internal sealed class KnotBrandMark : Control
    {
        private readonly Icon icon;
        internal int DrawCalls { get; private set; }
        internal KnotBrandMark(Icon source)
        {
            icon = source == null ? null : (Icon)source.Clone();
            SetStyle(ControlStyles.UserPaint | ControlStyles.AllPaintingInWmPaint |
                ControlStyles.OptimizedDoubleBuffer | ControlStyles.SupportsTransparentBackColor, true);
            BackColor = Color.Transparent; TabStop = false;
            AccessibleRole = AccessibleRole.Graphic; AccessibleName = "Knot 로고";
        }
        protected override void OnPaint(PaintEventArgs e)
        {
            base.OnPaint(e);
            if (icon == null || Width < 1 || Height < 1) return;
            int edge = Math.Min(Width, Height);
            e.Graphics.DrawIcon(icon, new Rectangle((Width - edge) / 2, (Height - edge) / 2, edge, edge));
            ++DrawCalls;
        }
        protected override void Dispose(bool disposing)
        {
            base.Dispose(disposing);
            if (disposing && icon != null) icon.Dispose();
        }
    }

    internal static class PreviewStyle
    {
        // Stage Gallery (A) Vermilion + Graphite palette matching Concept A ribbon mark.
        internal static Color Canvas { get { return SystemInformation.HighContrast ? SystemColors.Window : Color.FromArgb(244, 245, 247); } }
        internal static Color Rail { get { return SystemInformation.HighContrast ? SystemColors.Control : Color.FromArgb(234, 236, 239); } }
        internal static Color Surface { get { return SystemColors.Window; } }
        internal static Color Ink { get { return SystemInformation.HighContrast ? SystemColors.WindowText : Color.FromArgb(17, 19, 24); } }
        internal static Color Muted { get { return SystemInformation.HighContrast ? SystemColors.WindowText : Color.FromArgb(92, 100, 114); } }
        internal static Color Border { get { return SystemInformation.HighContrast ? SystemColors.WindowText : Color.FromArgb(224, 227, 233); } }
        internal static Color Accent { get { return SystemInformation.HighContrast ? SystemColors.Highlight : Color.FromArgb(210, 48, 12); } }
        internal static Color AccentWash { get { return SystemInformation.HighContrast ? SystemColors.Control : Color.FromArgb(252, 236, 232); } }
        internal static Color Danger { get { return SystemInformation.HighContrast ? SystemColors.WindowText : Color.FromArgb(185, 28, 28); } }
        internal static Color Warning { get { return SystemInformation.HighContrast ? SystemColors.WindowText : Color.FromArgb(180, 83, 9); } }
        internal static Font Type(float size, FontStyle weight, float scale) { return new Font("Segoe UI", size * scale, weight, GraphicsUnit.Point); }
        internal static GraphicsPath Rounded(Rectangle bounds, int radius)
        {
            GraphicsPath path = new GraphicsPath();
            int d = Math.Min(radius * 2, Math.Min(bounds.Width, bounds.Height));
            if (d < 2) { path.AddRectangle(bounds); return path; }
            path.AddArc(bounds.Left, bounds.Top, d, d, 180, 90);
            path.AddArc(bounds.Right - d, bounds.Top, d, d, 270, 90);
            path.AddArc(bounds.Right - d, bounds.Bottom - d, d, d, 0, 90);
            path.AddArc(bounds.Left, bounds.Bottom - d, d, d, 90, 90);
            path.CloseFigure(); return path;
        }
    }

    // The trust block has a known two-child geometry. Do not ask nested
    // AutoSize/percent tables to discover the native edit control's height.
    internal sealed class PreviewTrustPanel : Panel
    {
        private readonly Label title;
        private readonly TextBox pin;
        private bool arranging;
        private int gap, minimumPinHeight, pinPadding;
        internal PreviewTrustPanel(Label heading, TextBox fingerprint)
        {
            title = heading; pin = fingerprint;
            AutoSize = false; BackColor = PreviewStyle.Surface;
            title.AutoSize = false; title.Dock = pin.Dock = DockStyle.None;
            pin.AutoSize = false; title.Anchor = pin.Anchor = AnchorStyles.Top | AnchorStyles.Left | AnchorStyles.Right;
            title.MaximumSize = Size.Empty;
            Controls.Add(title); Controls.Add(pin);
            AccessibleRole = AccessibleRole.Grouping;
            AccessibleName = "현재 연결의 인증서 지문";
        }
        internal void SetMetrics(int titleGap, int minimumHeight, int padding)
        {
            gap = titleGap; minimumPinHeight = minimumHeight; pinPadding = padding;
            PerformLayout();
        }
        internal int RequiredPinHeight
        {
            get
            {
                int width = Math.Max(1, ClientSize.Width - pinPadding);
                int textWidth = TextRenderer.MeasureText(pin.Text.Length == 0 ? "0" : pin.Text, pin.Font, Size.Empty,
                    TextFormatFlags.SingleLine | TextFormatFlags.NoPadding).Width;
                int lines = Math.Max(1, (textWidth + width - 1) / width);
                int lineHeight = TextRenderer.MeasureText("Ag", pin.Font, Size.Empty, TextFormatFlags.SingleLine | TextFormatFlags.NoPadding).Height;
                return Math.Max(minimumPinHeight, lines * lineHeight + pinPadding);
            }
        }
        public override Size GetPreferredSize(Size proposedSize)
        {
            return new Size(proposedSize.Width > 0 ? proposedSize.Width : Width, Height);
        }
        protected override void OnLayout(LayoutEventArgs e)
        {
            if (arranging) return;
            if (title == null || pin == null || !Visible || ClientSize.Width <= pinPadding) { base.OnLayout(e); return; }
            arranging = true;
            try
            {
                base.OnLayout(e);
                int width = Math.Max(1, ClientSize.Width);
                int titleHeight = TextRenderer.MeasureText(title.Text, title.Font, new Size(width, 32767),
                    TextFormatFlags.WordBreak | TextFormatFlags.NoPadding | TextFormatFlags.NoPrefix).Height;
                title.SetBounds(0, 0, width, titleHeight);
                int pinHeight = RequiredPinHeight;
                pin.SetBounds(0, titleHeight + gap, width, pinHeight);
                int height = titleHeight + gap + pinHeight;
                if (Height != height) Height = height;
            }
            finally { arranging = false; }
        }
    }

    internal sealed class PreviewCard : Panel
    {
        private readonly float layoutScale;
        internal readonly TableLayoutPanel Content = new TableLayoutPanel();
        internal PreviewCard(float scale)
        {
            layoutScale = scale;
            SetStyle(ControlStyles.UserPaint | ControlStyles.AllPaintingInWmPaint | ControlStyles.OptimizedDoubleBuffer | ControlStyles.SupportsTransparentBackColor, true);
            BackColor = Color.Transparent; AutoSize = true; AutoSizeMode = AutoSizeMode.GrowAndShrink;
            Padding = new Padding((int)Math.Round(24 * scale));
            Margin = new Padding(0, 0, 0, (int)Math.Round(16 * scale));
            Content.ColumnCount = 1; Content.ColumnStyles.Add(new ColumnStyle(SizeType.Percent, 100));
            Content.Dock = DockStyle.Top; Content.AutoSize = true; Content.AutoSizeMode = AutoSizeMode.GrowAndShrink;
            Content.BackColor = PreviewStyle.Surface; Content.Margin = Padding.Empty;
            Controls.Add(Content); AccessibleRole = AccessibleRole.Grouping;
        }
        protected override void OnPaint(PaintEventArgs e)
        {
            e.Graphics.SmoothingMode = SmoothingMode.AntiAlias;
            int r = (int)Math.Round(14 * layoutScale * e.Graphics.DpiX / 96);
            Rectangle shadowRect = new Rectangle(0, 1, Math.Max(1, Width - 1), Math.Max(1, Height - 2));
            Rectangle rectangle = new Rectangle(0, 0, Math.Max(1, Width - 1), Math.Max(1, Height - 2));
            if (!SystemInformation.HighContrast)
                using (GraphicsPath sp = PreviewStyle.Rounded(shadowRect, r))
                using (Pen shadow = new Pen(Color.FromArgb(18, 15, 23, 42), 1.5f))
                    e.Graphics.DrawPath(shadow, sp);
            using (GraphicsPath path = PreviewStyle.Rounded(rectangle, r))
            using (Brush fill = new SolidBrush(PreviewStyle.Surface))
            using (Pen border = new Pen(PreviewStyle.Border))
            { e.Graphics.FillPath(fill, path); e.Graphics.DrawPath(border, path); }
            base.OnPaint(e);
        }
    }

    internal enum PreviewButtonKind { Primary, Secondary, Danger, Navigation }
    internal sealed class PreviewButton : Button
    {
        internal PreviewButtonKind Kind;
        internal bool Selected;
        private bool hovered;
        private readonly float layoutScale;
        internal PreviewButton(string text, PreviewButtonKind kind, float scale)
        {
            layoutScale = scale;
            Text = text; Kind = kind; UseMnemonic = false; AutoSize = true;
            AutoSizeMode = AutoSizeMode.GrowAndShrink; FlatStyle = FlatStyle.Flat;
            FlatAppearance.BorderSize = 0; Cursor = Cursors.Hand;
            // The form assigns and tracks the freshly allocated font so equal
            // values never cause disposal of a font still used by this button.
            Padding = new Padding((int)(18 * scale), (int)(10 * scale), (int)(18 * scale), (int)(10 * scale));
            MinimumSize = new Size(0, (int)(44 * scale));
            Margin = new Padding(0, 0, (int)(10 * scale), 0);
            BackColor = PreviewStyle.Surface; ForeColor = PreviewStyle.Ink;
            AccessibleName = text;
            SetStyle(ControlStyles.UserPaint | ControlStyles.AllPaintingInWmPaint | ControlStyles.OptimizedDoubleBuffer, true);
        }
        protected override void OnMouseEnter(EventArgs e) { hovered = true; Invalidate(); base.OnMouseEnter(e); }
        protected override void OnMouseLeave(EventArgs e) { hovered = false; Invalidate(); base.OnMouseLeave(e); }
        protected override void OnPaint(PaintEventArgs e)
        {
            DrawSurface(e.Graphics);
        }
        // ButtonBase is opaque: WM_PAINT can skip OnPaintBackground. Own the
        // complete client surface, including the pixels outside rounded corners.
        // Knot's solid panels may be separated by transparent layout wrappers.
        internal void DrawSurface(Graphics graphics)
        {
            Color backdrop = PreviewStyle.Canvas;
            for (Control ancestor = Parent; ancestor != null; ancestor = ancestor.Parent)
                if (ancestor.BackColor.A == 255) { backdrop = ancestor.BackColor; break; }
            // FillRectangle preserves a partial invalidation clip; Clear does not.
            using (Brush canvas = new SolidBrush(backdrop)) graphics.FillRectangle(canvas, ClientRectangle);
            Color background = Kind == PreviewButtonKind.Primary ? PreviewStyle.Accent : PreviewStyle.Surface;
            Color foreground = Kind == PreviewButtonKind.Primary ? SystemColors.HighlightText : Kind == PreviewButtonKind.Danger ? PreviewStyle.Danger : PreviewStyle.Ink;
            if (Kind == PreviewButtonKind.Navigation) { background = Selected ? PreviewStyle.AccentWash : PreviewStyle.Rail; foreground = Selected ? PreviewStyle.Accent : PreviewStyle.Muted; }
            if (!Enabled) { background = PreviewStyle.Rail; foreground = SystemColors.GrayText; }
            else if (hovered && Kind != PreviewButtonKind.Primary) background = PreviewStyle.AccentWash;
            graphics.SmoothingMode = SmoothingMode.AntiAlias;
            Rectangle rectangle = new Rectangle(0, 0, Math.Max(1, Width - 1), Math.Max(1, Height - 1));
            using (GraphicsPath path = PreviewStyle.Rounded(rectangle, (int)Math.Round(8 * layoutScale * graphics.DpiX / 96)))
            using (Brush fill = new SolidBrush(background))
            { graphics.FillPath(fill, path); if (Kind == PreviewButtonKind.Secondary || Kind == PreviewButtonKind.Danger) using (Pen pen = new Pen(PreviewStyle.Border)) graphics.DrawPath(pen, path); }
            TextRenderer.DrawText(graphics, Text, Font, ClientRectangle, foreground,
                TextFormatFlags.HorizontalCenter | TextFormatFlags.VerticalCenter | TextFormatFlags.NoPrefix | TextFormatFlags.SingleLine);
            if (Focused && ShowFocusCues) ControlPaint.DrawFocusRectangle(graphics, Rectangle.Inflate(ClientRectangle, -4, -4), foreground, background);
        }
    }

    internal sealed class MonitorIllustration : Control
    {
        internal MonitorIllustration()
        {
            SetStyle(ControlStyles.UserPaint | ControlStyles.AllPaintingInWmPaint |
                ControlStyles.OptimizedDoubleBuffer | ControlStyles.ResizeRedraw, true);
            AccessibleRole = AccessibleRole.Graphic; AccessibleName = "Windows PC 화면 공유";
            TabStop = false;
        }
        protected override void OnPaint(PaintEventArgs e)
        {
            DrawIllustration(e.Graphics);
            base.OnPaint(e);
        }

        protected override void OnDpiChangedAfterParent(EventArgs e)
        {
            base.OnDpiChangedAfterParent(e);
            Invalidate();
        }

        // The synthetic fixture paints this same production path into fresh
        // bitmaps at several DPIs, without creating a host or reading a screen.
        internal void DrawIllustration(Graphics graphics)
        {
            MonitorGeometry geometry;
            if (!MonitorGeometry.TryFit(ClientSize, out geometry)) return;
            GraphicsState saved = graphics.Save();
            try
            {
                graphics.PageUnit = GraphicsUnit.Pixel;
                graphics.SmoothingMode = SmoothingMode.AntiAlias;
                // Stage Gallery (A): macOS-matching sapphire-indigo 16:9 workstation stage (pure pixel geometry for DPI identity)
                // framing a frosted dark-glass desktop card + centered MonitorGeometry with 4 Studio Teal panes.
                float u = geometry.Unit;
                float stroke = Math.Max(0.75f, 2f * u);
                if (!SystemInformation.HighContrast && ClientSize.Width >= 140 && ClientSize.Height >= 40)
                {
                    Rectangle stage = new Rectangle(0, 0, Math.Max(1, ClientSize.Width - 1), Math.Max(1, ClientSize.Height - 1));
                    int stageRadius = Math.Max(4, (int)Math.Round(Math.Min(14f, ClientSize.Height * 0.12f)));
                    using (GraphicsPath stagePath = PreviewStyle.Rounded(stage, stageRadius))
                    using (LinearGradientBrush bg = new LinearGradientBrush(stage, Color.FromArgb(45, 47, 55), Color.FromArgb(15, 16, 19), 38f))
                    using (Pen stageBorder = new Pen(Color.FromArgb(42, 255, 255, 255), 1f))
                    {
                        graphics.FillPath(bg, stagePath);
                        graphics.SetClip(stagePath, CombineMode.Intersect);
                        int glowW = Math.Max(60, (int)(ClientSize.Width * 0.65f));
                        int glowH = Math.Max(40, (int)(ClientSize.Height * 1.15f));
                        using (Brush glowA = new SolidBrush(Color.FromArgb(56, 255, 90, 46)))
                            graphics.FillEllipse(glowA, -glowW / 4, -glowH / 3, glowW, glowH);
                        using (Brush glowB = new SolidBrush(Color.FromArgb(36, 255, 184, 148)))
                            graphics.FillEllipse(glowB, ClientSize.Width - (int)(glowW * 0.72f), ClientSize.Height / 4, glowW, glowH);
                        int dockW = Math.Max(30, Math.Min(120, ClientSize.Width / 3));
                        int dockH = Math.Max(4, (int)Math.Round(ClientSize.Height * 0.045f));
                        Rectangle dock = new Rectangle((ClientSize.Width - dockW) / 2, ClientSize.Height - dockH - Math.Max(4, ClientSize.Height / 18), dockW, dockH);
                        using (GraphicsPath dockPath = PreviewStyle.Rounded(dock, Math.Max(2, dockH / 2)))
                        using (Brush dockBrush = new SolidBrush(Color.FromArgb(90, 244, 245, 247)))
                            graphics.FillPath(dockBrush, dockPath);
                        graphics.ResetClip();
                        graphics.DrawPath(stageBorder, stagePath);
                    }
                }
                Color screenFill = SystemInformation.HighContrast ? PreviewStyle.AccentWash : Color.FromArgb(24, 26, 31);
                Color frameStroke = SystemInformation.HighContrast ? PreviewStyle.Accent : Color.FromArgb(145, 244, 245, 247);
                using (GraphicsPath path = PreviewStyle.Rounded(Rectangle.Round(geometry.Screen), Math.Max(1, (int)Math.Round(7 * u))))
                using (Brush fill = new SolidBrush(screenFill))
                using (Pen border = new Pen(frameStroke, stroke))
                { graphics.FillPath(fill, path); graphics.DrawPath(border, path); }
                using (Pen pen = new Pen(frameStroke, stroke))
                {
                    graphics.DrawLine(pen, geometry.StemTop, geometry.StemBottom);
                    graphics.DrawLine(pen, geometry.BaseLeft, geometry.BaseRight);
                }
                RectangleF interior = geometry.Screen;
                interior.Inflate(-stroke, -stroke);
                graphics.SetClip(interior, CombineMode.Intersect);
                using (Brush pane = new SolidBrush(PreviewStyle.Accent))
                    for (int row = 0; row < 2; ++row)
                        for (int column = 0; column < 2; ++column)
                            graphics.FillRectangle(pane, geometry.Pane(column, row));
            }
            finally { graphics.Restore(saved); }
        }
    }

    /// Option C Command Hub Windows System Tray: left-click opens Quick-Settings flyout, right-click opens classic menu.
    internal sealed class HostTrayIcon : IDisposable
    {
        private readonly NotifyIcon notify;
        private readonly ContextMenuStrip menu;
        private readonly ToolStripMenuItem statusItem, toggleShareItem;
        private readonly HostTrayFlyout flyout;
        private bool disposed;

        internal HostTrayIcon(Icon icon, Action onOpen, Action onStart, Action onStop, Action onManageDevices, Action onToggleFiles, Action onToggleAudio, Action onExit, Action onRemote)
        {
            flyout = new HostTrayFlyout(onOpen, onStart, onStop, onManageDevices, onToggleFiles, onToggleAudio, onExit, onRemote);
            menu = new ContextMenuStrip();
            statusItem = new ToolStripMenuItem("Knot · 공유 꺼짐") { Enabled = false };
            ToolStripMenuItem openItem = new ToolStripMenuItem("Knot 열기");
            openItem.Click += delegate { if (onOpen != null) onOpen(); };
            toggleShareItem = new ToolStripMenuItem("화면 공유 시작");
            toggleShareItem.Click += delegate
            {
                if (toggleShareItem.Tag as string == "stop") { if (onStop != null) onStop(); }
                else { if (onStart != null) onStart(); }
            };
            ToolStripMenuItem devicesItem = new ToolStripMenuItem("등록한 Mac 관리");
            devicesItem.Click += delegate { if (onManageDevices != null) onManageDevices(); };
            ToolStripMenuItem remoteItem = new ToolStripMenuItem("원격 연결…");
            remoteItem.Click += delegate { if (onRemote != null) onRemote(); };
            ToolStripMenuItem exitItem = new ToolStripMenuItem("종료");
            exitItem.Click += delegate { if (onExit != null) onExit(); };
            menu.Items.AddRange(new ToolStripItem[] { statusItem, new ToolStripSeparator(), openItem, toggleShareItem, devicesItem, remoteItem, new ToolStripSeparator(), exitItem });
            notify = new NotifyIcon { Icon = icon, Text = "Knot · 공유 꺼짐", ContextMenuStrip = menu, Visible = icon != null };
            notify.MouseClick += delegate(object sender, MouseEventArgs e)
            {
                if (e.Button == MouseButtons.Left) flyout.ToggleNearTray();
            };
            notify.DoubleClick += delegate { flyout.Hide(); if (onOpen != null) onOpen(); };
        }

        internal void UpdateState(HostViewPhase phase, bool runPresent, string enrollmentCode, bool filesAllowed, bool audioAllowed)
        {
            if (disposed) return;
            string label = HostPresentationCopy.TrayLabel(phase, runPresent);
            statusItem.Text = label;
            notify.Text = label;
            toggleShareItem.Text = runPresent ? "공유 중지" : "화면 공유 시작";
            toggleShareItem.Tag = runPresent ? "stop" : "start";
            flyout.UpdateState(phase, runPresent, enrollmentCode, filesAllowed, audioAllowed);
        }

        public void Dispose()
        {
            if (disposed) return;
            disposed = true;
            try { flyout.Dispose(); } catch { }
            try { notify.Visible = false; notify.Dispose(); } catch { }
            try { menu.Dispose(); } catch { }
        }
    }

    /// The separate window that shows another PC. Everything but layout lives in ViewerSessionController.
    internal sealed class RemoteViewerForm : Form
    {
        private static RemoteViewerForm current;
        private readonly TextBox entry = new TextBox { Width = 230, AccessibleName = "8자리 번호 또는 초대 코드", Margin = new Padding(0, 8, 12, 0) };
        private readonly ComboBox host = new ComboBox { Width = 210, AccessibleName = "저장한 PC 또는 PC 주소", Margin = new Padding(0, 8, 12, 0) };
        private readonly CheckBox remember = new CheckBox { Text = "이 PC 기억", AutoSize = true, Margin = new Padding(0, 10, 12, 0) };
        private readonly PreviewButton connect = new PreviewButton("연결", PreviewButtonKind.Primary, 1f) { MinimumSize = new Size(0, 34), Padding = new Padding(14, 6, 14, 6), Margin = new Padding(0, 3, 12, 0) };
        private readonly FluentStatusPill pill = new FluentStatusPill(1f) { Margin = new Padding(0, 6, 0, 0) };
        private readonly ViewerSessionController session;
        private readonly RemoteViewerCanvas canvas;
        private ViewerPhase shown;

        internal static void Open(string viewerName, Icon icon)
        {
            if (current == null) { current = new RemoteViewerForm(viewerName, icon); current.FormClosed += delegate { current = null; }; current.Show(); }
            if (current.WindowState == FormWindowState.Minimized) current.WindowState = FormWindowState.Normal;
            current.Activate();
        }
        internal static void CloseOpen() { if (current != null) current.Close(); }
        private RemoteViewerForm(string viewerName, Icon icon)
        {
            session = new ViewerSessionController(viewerName, delegate { OnUi(Present); }, delegate { OnUi(canvas.ShowLatest); });
            canvas = new RemoteViewerCanvas(session);
            AutoScaleDimensions = new SizeF(96, 96); AutoScaleMode = AutoScaleMode.Dpi; Font = PreviewStyle.Type(9.5f, FontStyle.Regular, 1f);
            Text = "Knot 원격 연결"; ClientSize = new Size(1080, 680); MinimumSize = new Size(560, 400); StartPosition = FormStartPosition.CenterScreen; BackColor = PreviewStyle.Surface;
            if (icon != null) Icon = icon;
            FlowLayoutPanel bar = new FlowLayoutPanel { Dock = DockStyle.Top, AutoSize = true, Padding = new Padding(16, 6, 16, 8), BackColor = PreviewStyle.Surface };
            bar.Controls.AddRange(new Control[] { Caption("번호 또는 초대 코드"), entry, Caption("PC 주소 (선택)"), host, remember, connect, pill });
            Controls.Add(canvas); Controls.Add(bar); AcceptButton = connect;
            host.DropDown += delegate { host.Items.Clear(); host.Items.AddRange(session.SavedHosts()); };
            connect.Click += delegate { if (session.Status.Active) session.Disconnect(); else session.Connect(entry.Text, host.Text, host.SelectedItem as ViewerTrustedDevice, remember.Checked); };
            Deactivate += delegate { session.ReleaseAll(); };
            FormClosing += delegate { session.ReleaseAll(); session.Dispose(); };
            Present();
        }
        private static Label Caption(string text) { return new Label { Text = text, AutoSize = true, ForeColor = PreviewStyle.Muted, Margin = new Padding(0, 12, 6, 0) }; }
        private void OnUi(Action action) { if (!IsDisposed && IsHandleCreated) try { BeginInvoke(action); } catch (InvalidOperationException) { } }
        private void Present()
        {
            ViewerStatus status = session.Status; bool streaming = status.Phase == ViewerPhase.Streaming;
            pill.Text = status.Text; pill.ForeColor = pill.DotColor = status.Phase == ViewerPhase.Failed ? PreviewStyle.Warning : status.Active ? PreviewStyle.Accent : PreviewStyle.Muted;
            connect.Text = status.Active ? "연결 끊기" : "연결"; connect.Kind = status.Active ? PreviewButtonKind.Danger : PreviewButtonKind.Primary;
            entry.Enabled = host.Enabled = remember.Enabled = !status.Active; connect.Invalidate(); pill.Invalidate();
            if (streaming && shown != ViewerPhase.Streaming) { entry.Clear(); canvas.Focus(); } // The number is spent.
            if (!streaming) canvas.Clear();
            shown = status.Phase;
        }
    }

    internal static class RegisteredDevicesDialog
    {
        internal static void Show(IWin32Window owner, int width, int height, int buttonHeight, Func<bool> hasActiveRun, Action stopShare, Action clearShareRequested)
        {
            try
            {
                var devices = NativeTrustedDevices.List();
                if (devices.Count == 0)
                {
                    MessageBox.Show(owner, "등록한 Mac이 없어요. Mac에서 ‘내 PC로 등록’을 선택하고 번호로 연결하세요.", "내 기기");
                    return;
                }
                using (Form dialog = new Form { Text = "등록한 Mac", Width = width, Height = height, StartPosition = FormStartPosition.CenterParent })
                {
                    ListBox list = new ListBox { Dock = DockStyle.Fill };
                    System.Collections.Generic.List<string> ids = new System.Collections.Generic.List<string>();
                    foreach (System.Collections.Generic.KeyValuePair<string, string> item in devices) { ids.Add(item.Key); list.Items.Add(item.Value); }
                    Button remove = new Button { Text = "선택한 Mac 등록 해제", Dock = DockStyle.Bottom, Height = buttonHeight };
                    remove.Click += delegate
                    {
                        int selected = list.SelectedIndex; if (selected < 0) return;
                        // Owner intent revokes current capabilities even if the
                        // persistent deletion fails. Keep the row on failure.
                        bool hadRun = hasActiveRun();
                        clearShareRequested();
                        try { if (hadRun) stopShare(); NativeTrustedDevices.Revoke(ids[selected]); ids.RemoveAt(selected); list.Items.RemoveAt(selected); }
                        catch
                        {
                            MessageBox.Show(dialog, hadRun
                                ? "공유를 중지했지만 등록 기기를 변경하지 못했어요. 저장소 접근을 확인하고 다시 시도해주세요."
                                : "등록 기기를 변경하지 못했어요. 저장소 접근을 확인하고 다시 시도해주세요.", "내 기기");
                        }
                    };
                    dialog.Controls.Add(list); dialog.Controls.Add(remove); dialog.ShowDialog(owner);
                }
            }
            catch { MessageBox.Show(owner, "등록 기기를 읽거나 변경하지 못했어요.", "내 기기"); }
        }
    }
}
