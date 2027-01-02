// SPDX-License-Identifier: GPL-3.0-only
using System;
using System.Drawing;
using System.Drawing.Drawing2D;
using System.Drawing.Imaging;
using System.Windows.Forms;

namespace Knot.NativePreview
{
    // Every part shares one fitted design space. Client pixels already reflect
    // WinForms layout/DPI; a second Graphics.Dpi multiplier would distort it.
    internal struct MonitorGeometry
    {
        internal readonly RectangleF Screen, Logo;
        internal readonly PointF StemTop, StemBottom, BaseLeft, BaseRight;
        internal readonly float Unit;

        private MonitorGeometry(float x, float y, float unit)
        {
            Unit = unit;
            Screen = new RectangleF(x + 8 * unit, y + 4 * unit, 118 * unit, 72 * unit);
            float centerX = Screen.Left + Screen.Width / 2, centerY = Screen.Top + Screen.Height / 2;
            Logo = new RectangleF(centerX - 19 * unit, centerY - 19 * unit, 38 * unit, 38 * unit);
            StemTop = new PointF(centerX, Screen.Bottom);
            StemBottom = new PointF(centerX, Screen.Bottom + 12 * unit);
            BaseLeft = new PointF(centerX - 18 * unit, StemBottom.Y);
            BaseRight = new PointF(centerX + 18 * unit, StemBottom.Y);
        }

        internal static bool TryFit(Size client, out MonitorGeometry geometry)
        {
            geometry = default(MonitorGeometry);
            if (client.Width < 16 || client.Height < 12) return false;
            float unit = Math.Min(client.Width / 134f, client.Height / 92f);
            geometry = new MonitorGeometry((client.Width - 134 * unit) / 2,
                (client.Height - 92 * unit) / 2, unit);
            return true;
        }

        internal RectangleF Pane(int column, int row)
        {
            if (column < 0 || column > 1 || row < 0 || row > 1) throw new ArgumentOutOfRangeException();
            return new RectangleF(Logo.Left + column * 21 * Unit, Logo.Top + row * 21 * Unit,
                17 * Unit, 17 * Unit);
        }
    }

    /// Windows 11 Fluent 2 pill toggle switch inheriting CheckBox state & accessibility.
    internal sealed class FluentToggleSwitch : CheckBox
    {
        private readonly float layoutScale;
        private bool hovered;
        private string cachedText; private Font cachedFont; private Size cachedSize;

        internal FluentToggleSwitch(float scale)
        {
            layoutScale = scale > 0f ? scale : 1f;
            AutoSize = true;
            UseMnemonic = false;
            Cursor = Cursors.Hand;
            SetStyle(ControlStyles.UserPaint | ControlStyles.AllPaintingInWmPaint | ControlStyles.OptimizedDoubleBuffer, true);
        }

        public override Size GetPreferredSize(Size proposedSize)
        {
            if (cachedText == Text && ReferenceEquals(cachedFont, Font) && cachedSize.Width > 0) return cachedSize;
            float s = layoutScale;
            int trackW = (int)Math.Round(38 * s);
            int trackH = (int)Math.Round(20 * s);
            int gap = (int)Math.Round(10 * s);
            Size text = TextRenderer.MeasureText(Text.Length == 0 ? " " : Text, Font, Size.Empty, TextFormatFlags.SingleLine | TextFormatFlags.NoPrefix);
            cachedText = Text; cachedFont = Font;
            cachedSize = new Size(trackW + gap + text.Width + (int)Math.Round(6 * s), Math.Max(trackH, text.Height) + (int)Math.Round(6 * s));
            return cachedSize;
        }

        protected override void OnMouseEnter(EventArgs e) { hovered = true; Invalidate(); base.OnMouseEnter(e); }
        protected override void OnMouseLeave(EventArgs e) { hovered = false; Invalidate(); base.OnMouseLeave(e); }

        protected override void OnPaint(PaintEventArgs e)
        {
            Color backdrop = PreviewStyle.Surface;
            for (Control ancestor = Parent; ancestor != null; ancestor = ancestor.Parent)
                if (ancestor.BackColor.A == 255) { backdrop = ancestor.BackColor; break; }
            using (Brush bg = new SolidBrush(backdrop)) e.Graphics.FillRectangle(bg, ClientRectangle);
            e.Graphics.SmoothingMode = SmoothingMode.AntiAlias;
            float s = layoutScale;
            int trackW = (int)Math.Round(38 * s);
            int trackH = (int)Math.Round(20 * s);
            int trackY = Math.Max(1, (Height - trackH) / 2);
            Rectangle track = new Rectangle(1, trackY, trackW, trackH);
            using (GraphicsPath pill = PreviewStyle.Rounded(track, trackH / 2))
            {
                if (Checked)
                {
                    Color fill = Enabled ? PreviewStyle.Accent : Color.FromArgb(226, 152, 134);
                    using (Brush b = new SolidBrush(fill)) e.Graphics.FillPath(b, pill);
                }
                else
                {
                    Color fill = !Enabled ? PreviewStyle.Rail : hovered ? PreviewStyle.AccentWash : PreviewStyle.Surface;
                    Color stroke = !Enabled ? PreviewStyle.Border : hovered ? PreviewStyle.Accent : Color.FromArgb(148, 163, 184);
                    using (Brush b = new SolidBrush(fill)) e.Graphics.FillPath(b, pill);
                    using (Pen p = new Pen(stroke, Math.Max(1f, 1.3f * s))) e.Graphics.DrawPath(p, pill);
                }
            }
            int thumbSize = Checked ? (int)Math.Round(14 * s) : (int)Math.Round(12 * s);
            int pad = (trackH - thumbSize) / 2;
            int thumbX = Checked ? track.Right - pad - thumbSize : track.Left + pad;
            int thumbY = track.Top + pad;
            Color thumbColor = Checked ? Color.White : Enabled ? Color.FromArgb(71, 85, 105) : Color.FromArgb(148, 163, 184);
            using (Brush tb = new SolidBrush(thumbColor)) e.Graphics.FillEllipse(tb, thumbX, thumbY, thumbSize, thumbSize);
            int textX = track.Right + (int)Math.Round(10 * s);
            Rectangle textRect = new Rectangle(textX, 0, Math.Max(1, Width - textX), Height);
            Color fg = Enabled ? (ForeColor == SystemColors.ControlText ? PreviewStyle.Ink : ForeColor) : SystemColors.GrayText;
            TextRenderer.DrawText(e.Graphics, Text, Font, textRect, fg, TextFormatFlags.Left | TextFormatFlags.VerticalCenter | TextFormatFlags.SingleLine | TextFormatFlags.NoPrefix);
            if (Focused && ShowFocusCues) ControlPaint.DrawFocusRectangle(e.Graphics, Rectangle.Inflate(ClientRectangle, -1, -1));
        }
    }

    /// Windows 11 Fluent 2 rounded dropdown with clean vector chevron (paints in WM_PAINT & DrawToBitmap WM_PRINT).
    internal sealed class FluentComboBox : ComboBox
    {
        private readonly float layoutScale;
        internal FluentComboBox(float scale)
        {
            layoutScale = scale > 0f ? scale : 1f;
            DropDownStyle = ComboBoxStyle.DropDownList;
            DrawMode = DrawMode.OwnerDrawFixed;
            FlatStyle = FlatStyle.Flat;
            ItemHeight = (int)Math.Round(26 * layoutScale);
            BackColor = PreviewStyle.Surface;
            ForeColor = PreviewStyle.Ink;
        }

        protected override void OnDrawItem(DrawItemEventArgs e)
        {
            if (e.Index < 0) return;
            bool selected = (e.State & DrawItemState.Selected) != 0;
            Color bg = selected ? PreviewStyle.AccentWash : PreviewStyle.Surface;
            Color fg = Enabled ? PreviewStyle.Ink : SystemColors.GrayText;
            using (Brush b = new SolidBrush(bg)) e.Graphics.FillRectangle(b, e.Bounds);
            Rectangle pad = new Rectangle(e.Bounds.Left + (int)Math.Round(8 * layoutScale), e.Bounds.Top, Math.Max(1, e.Bounds.Width - (int)Math.Round(14 * layoutScale)), e.Bounds.Height);
            TextRenderer.DrawText(e.Graphics, GetItemText(Items[e.Index]), Font, pad, fg, TextFormatFlags.Left | TextFormatFlags.VerticalCenter | TextFormatFlags.SingleLine | TextFormatFlags.EndEllipsis | TextFormatFlags.NoPrefix);
        }

        protected override void WndProc(ref Message m)
        {
            base.WndProc(ref m);
            if (m.Msg == 0x000F && Visible && IsHandleCreated)
            {
                using (Graphics g = Graphics.FromHwnd(Handle)) PaintChrome(g);
            }
            else if (m.Msg == 0x0317 && m.WParam != IntPtr.Zero)
            {
                using (Graphics g = Graphics.FromHdc(m.WParam)) PaintChrome(g);
            }
        }

        private void PaintChrome(Graphics g)
        {
            if (SystemInformation.HighContrast || Width < 12 || Height < 12) return;
            Color backdrop = PreviewStyle.Surface;
            for (Control ancestor = Parent; ancestor != null; ancestor = ancestor.Parent)
                if (ancestor.BackColor.A == 255) { backdrop = ancestor.BackColor; break; }
            using (Brush outer = new SolidBrush(backdrop)) g.FillRectangle(outer, new Rectangle(0, 0, Width, Height));
            g.SmoothingMode = SmoothingMode.AntiAlias;
            Rectangle box = new Rectangle(0, 0, Width - 1, Height - 1);
            int radius = Math.Max(4, (int)Math.Round(8 * layoutScale));
            Color fill = Enabled ? PreviewStyle.Surface : PreviewStyle.Rail;
            Color border = Focused ? PreviewStyle.Accent : PreviewStyle.Border;
            using (GraphicsPath path = PreviewStyle.Rounded(box, radius))
            using (Brush bg = new SolidBrush(fill))
            using (Pen pen = new Pen(border, 1f))
            { g.FillPath(bg, path); g.DrawPath(pen, path); }
            int chevPad = (int)Math.Round(28 * layoutScale);
            int textPad = (int)Math.Round(10 * layoutScale);
            string label = SelectedItem != null ? GetItemText(SelectedItem) : "";
            Rectangle textRect = new Rectangle(textPad, 0, Math.Max(1, Width - textPad - chevPad), Height);
            TextRenderer.DrawText(g, label, Font, textRect, Enabled ? PreviewStyle.Ink : SystemColors.GrayText,
                TextFormatFlags.Left | TextFormatFlags.VerticalCenter | TextFormatFlags.SingleLine | TextFormatFlags.EndEllipsis | TextFormatFlags.NoPrefix);
            float cx = Width - (int)Math.Round(14 * layoutScale);
            float cy = Height / 2f;
            float sz = Math.Max(3f, 3.6f * layoutScale);
            using (Pen chev = new Pen(Enabled ? PreviewStyle.Muted : SystemColors.GrayText, Math.Max(1.2f, 1.4f * layoutScale)))
            {
                chev.StartCap = chev.EndCap = LineCap.Round; chev.LineJoin = LineJoin.Round;
                g.DrawLines(chev, new PointF[] { new PointF(cx - sz, cy - sz * 0.45f), new PointF(cx, cy + sz * 0.55f), new PointF(cx + sz, cy - sz * 0.45f) });
            }
        }
    }

    /// Rounded Fluent 2 capsule status badge for the top stage bar.
    internal sealed class FluentStatusPill : Label
    {
        private readonly float layoutScale;
        internal Color PillBackground = PreviewStyle.Rail;
        internal Color DotColor = PreviewStyle.Muted;
        private string cachedText; private Font cachedFont; private Size cachedSize;

        internal FluentStatusPill(float scale)
        {
            layoutScale = scale > 0f ? scale : 1f;
            AutoSize = true; UseMnemonic = false;
            SetStyle(ControlStyles.UserPaint | ControlStyles.AllPaintingInWmPaint | ControlStyles.OptimizedDoubleBuffer, true);
        }

        private string CleanText { get { return Text.TrimStart('●', '•', ' '); } }

        public override Size GetPreferredSize(Size proposedSize)
        {
            string clean = CleanText;
            if (cachedText == clean && ReferenceEquals(cachedFont, Font) && cachedSize.Width > 0) return cachedSize;
            Size text = TextRenderer.MeasureText(clean.Length == 0 ? " " : clean, Font, Size.Empty, TextFormatFlags.SingleLine | TextFormatFlags.NoPrefix);
            cachedText = clean; cachedFont = Font;
            cachedSize = new Size(text.Width + (int)Math.Round(30 * layoutScale), text.Height + (int)Math.Round(10 * layoutScale));
            return cachedSize;
        }

        protected override void OnPaint(PaintEventArgs e)
        {
            Color backdrop = Parent != null && Parent.BackColor.A == 255 ? Parent.BackColor : PreviewStyle.Surface;
            using (Brush bg = new SolidBrush(backdrop)) e.Graphics.FillRectangle(bg, ClientRectangle);
            e.Graphics.SmoothingMode = SmoothingMode.AntiAlias;
            Rectangle rect = new Rectangle(0, 0, Math.Max(1, Width - 1), Math.Max(1, Height - 1));
            using (GraphicsPath pill = PreviewStyle.Rounded(rect, Math.Max(4, Height / 2)))
            using (Brush fill = new SolidBrush(PillBackground))
                e.Graphics.FillPath(fill, pill);
            int dot = Math.Max(5, (int)Math.Round(6.5f * layoutScale));
            int dotX = (int)Math.Round(9 * layoutScale);
            int dotY = (Height - dot) / 2;
            using (Brush db = new SolidBrush(DotColor)) e.Graphics.FillEllipse(db, dotX, dotY, dot, dot);
            int textX = dotX + dot + (int)Math.Round(6 * layoutScale);
            TextRenderer.DrawText(e.Graphics, CleanText, Font, new Rectangle(textX, 0, Math.Max(1, Width - textX - (int)Math.Round(6 * layoutScale)), Height),
                ForeColor, TextFormatFlags.Left | TextFormatFlags.VerticalCenter | TextFormatFlags.SingleLine | TextFormatFlags.NoPrefix);
        }
    }

    /// Rounded pill container grouping top-bar navigation tabs cleanly.
    internal sealed class FluentPillTrack : FlowLayoutPanel
    {
        private readonly float layoutScale;
        internal FluentPillTrack(float scale)
        {
            layoutScale = scale > 0f ? scale : 1f;
            AutoSize = true; WrapContents = false;
            BackColor = PreviewStyle.Rail;
            Padding = new Padding((int)Math.Round(3 * layoutScale));
            SetStyle(ControlStyles.UserPaint | ControlStyles.AllPaintingInWmPaint | ControlStyles.OptimizedDoubleBuffer, true);
        }

        protected override void OnPaint(PaintEventArgs e)
        {
            Color backdrop = Parent != null && Parent.BackColor.A == 255 ? Parent.BackColor : PreviewStyle.Surface;
            using (Brush bg = new SolidBrush(backdrop)) e.Graphics.FillRectangle(bg, ClientRectangle);
            e.Graphics.SmoothingMode = SmoothingMode.AntiAlias;
            Rectangle rect = new Rectangle(0, 0, Math.Max(1, Width - 1), Math.Max(1, Height - 1));
            using (GraphicsPath path = PreviewStyle.Rounded(rect, (int)Math.Round(11 * layoutScale)))
            using (Brush fill = new SolidBrush(PreviewStyle.Rail))
            using (Pen border = new Pen(PreviewStyle.Border))
            { e.Graphics.FillPath(fill, path); e.Graphics.DrawPath(border, path); }
        }
    }

    /// Crisp rounded plaque for the 8-digit pairing number.
    internal sealed class FluentCodePlaque : Label
    {
        private readonly float layoutScale;
        internal FluentCodePlaque(float scale)
        {
            layoutScale = scale > 0f ? scale : 1f;
            AutoSize = false; TextAlign = ContentAlignment.MiddleCenter;
            BackColor = PreviewStyle.Canvas; ForeColor = PreviewStyle.Ink;
        }
        protected override void OnPaint(PaintEventArgs e)
        {
            if (SystemInformation.HighContrast) { base.OnPaint(e); return; }
            e.Graphics.SmoothingMode = SmoothingMode.AntiAlias;
            Rectangle r = new Rectangle(0, 0, Math.Max(1, Width - 1), Math.Max(1, Height - 1));
            using (Brush bg = new SolidBrush(PreviewStyle.Surface)) e.Graphics.FillRectangle(bg, ClientRectangle);
            using (GraphicsPath p = PreviewStyle.Rounded(r, (int)Math.Round(10 * layoutScale)))
            using (Brush fill = new SolidBrush(PreviewStyle.Canvas))
            using (Pen pen = new Pen(PreviewStyle.Border))
            { e.Graphics.FillPath(fill, p); e.Graphics.DrawPath(pen, p); }
            TextRenderer.DrawText(e.Graphics, Text, Font, ClientRectangle, ForeColor,
                TextFormatFlags.HorizontalCenter | TextFormatFlags.VerticalCenter | TextFormatFlags.NoPrefix | TextFormatFlags.SingleLine);
        }
    }

    internal static class FluentSplitLayout
    {
        internal static void Configure(TableLayoutPanel grid, bool twoColumns, float leftPct, Control first, Control second, Padding firstMargin, Padding secondMargin, bool hideFirstWhenSingle)
        {
            grid.SuspendLayout(); grid.Controls.Clear(); grid.ColumnStyles.Clear(); grid.RowStyles.Clear();
            grid.ColumnCount = twoColumns ? 2 : 1;
            grid.RowCount = twoColumns || hideFirstWhenSingle ? 1 : 2;
            grid.ColumnStyles.Add(new ColumnStyle(SizeType.Percent, twoColumns ? leftPct : 100f));
            if (twoColumns) grid.ColumnStyles.Add(new ColumnStyle(SizeType.Percent, 100f - leftPct));
            grid.RowStyles.Add(new RowStyle(SizeType.AutoSize));
            if (!twoColumns && !hideFirstWhenSingle) grid.RowStyles.Add(new RowStyle(SizeType.AutoSize));
            first.Margin = firstMargin; second.Margin = secondMargin;
            if (twoColumns) { grid.Controls.Add(first, 0, 0); grid.Controls.Add(second, 1, 0); }
            else if (hideFirstWhenSingle) grid.Controls.Add(second, 0, 0);
            else { grid.Controls.Add(first, 0, 0); grid.Controls.Add(second, 0, 1); }
            grid.ResumeLayout(true);
        }
    }

    /// Paints the newest remote picture, letterboxed, and hands the pointer and keys used on it to the session.
    internal sealed class RemoteViewerCanvas : Control
    {
        private readonly ViewerSessionController session; private readonly ViewerKeyboard keyboard;
        private Bitmap picture;
        internal RemoteViewerCanvas(ViewerSessionController session)
        {
            this.session = session; keyboard = new ViewerKeyboard(session.Key, session.Text);
            Dock = DockStyle.Fill; BackColor = Color.FromArgb(17, 19, 24); ImeMode = ImeMode.Disable; AccessibleName = "원격 화면"; DoubleBuffered = true;
            SetStyle(ControlStyles.Selectable | ControlStyles.Opaque | ControlStyles.ResizeRedraw, true);
        }
        private ViewerViewport View { get { return picture == null ? new ViewerViewport() : new ViewerViewport(ClientSize.Width, ClientSize.Height, picture.Width, picture.Height); } }
        internal void ShowLatest()
        {
            ViewerImage image = session.TakePicture(); if (image == null) return;
            if (picture == null || picture.Width != image.Width || picture.Height != image.Height) { Clear(); picture = new Bitmap(image.Width, image.Height, PixelFormat.Format32bppRgb); }
            BitmapData data = picture.LockBits(new Rectangle(0, 0, image.Width, image.Height), ImageLockMode.WriteOnly, PixelFormat.Format32bppRgb);
            try { image.CopyTo(data.Scan0, data.Stride); } finally { picture.UnlockBits(data); session.ReturnPicture(image); }
            Invalidate();
        }
        internal void Clear() { if (picture == null) return; picture.Dispose(); picture = null; Invalidate(); }
        protected override void OnPaint(PaintEventArgs e)
        {
            e.Graphics.Clear(BackColor); if (picture == null) return;
            ViewerViewport view = View; e.Graphics.CompositingMode = CompositingMode.SourceCopy; e.Graphics.PixelOffsetMode = PixelOffsetMode.Half;
            e.Graphics.InterpolationMode = view.Width == picture.Width ? InterpolationMode.NearestNeighbor : InterpolationMode.Bilinear;
            e.Graphics.DrawImage(picture, new Rectangle(view.Left, view.Top, view.Width, view.Height));
        }
        private void Press(MouseEventArgs e, int release)
        {
            int down = e.Button == MouseButtons.Left ? 1 : e.Button == MouseButtons.Right ? 3 : e.Button == MouseButtons.Middle ? 5 : 0;
            if (down != 0) session.Pointer((byte)(down + release), View, e.X, e.Y, false);
        }
        protected override void OnMouseDown(MouseEventArgs e) { Focus(); Press(e, 0); base.OnMouseDown(e); }
        protected override void OnMouseUp(MouseEventArgs e) { Press(e, 1); base.OnMouseUp(e); }
        protected override void OnMouseMove(MouseEventArgs e) { session.Pointer(0, View, e.X, e.Y, e.Button != MouseButtons.None); base.OnMouseMove(e); }
        protected override void OnMouseWheel(MouseEventArgs e) { session.Wheel(e.Delta, 0); base.OnMouseWheel(e); }
        protected override void OnKeyPress(KeyPressEventArgs e) { keyboard.Character(e.KeyChar); e.Handled = true; }
        protected override bool ProcessCmdKey(ref Message m, Keys keys) { return Forward(ref m) || base.ProcessCmdKey(ref m, keys); }
        protected override void WndProc(ref Message m)
        {
            if (m.Msg == 0x20E) { session.Wheel(0, (short)((m.WParam.ToInt64() >> 16) & 0xFFFF)); m.Result = IntPtr.Zero; } // WM_MOUSEHWHEEL
            else if (!Forward(ref m)) base.WndProc(ref m);
        }
        private bool Forward(ref Message m) { return session.Status.Phase == ViewerPhase.Streaming && keyboard.Message(m.Msg, m.WParam.ToInt64(), m.LParam.ToInt64()); }
        protected override void Dispose(bool disposing) { if (disposing) Clear(); base.Dispose(disposing); }
    }

    /// Option C Command Hub: Windows 11 Quick-Settings-style floating tray flyout.
    internal sealed class HostTrayFlyout : Form
    {
        private readonly Label statusLabel, codeLabel;
        private readonly PreviewButton primaryButton, filesTile, audioTile, devicesTile, openTile;
        private readonly Panel codePlaque;
        private bool currentRunPresent;
        private readonly Action onStart, onStop;

        internal HostTrayFlyout(Action onOpen, Action onStartAction, Action onStopAction, Action onManageDevices, Action onToggleFiles, Action onToggleAudio, Action onExit, Action onRemote)
        {
            onStart = onStartAction; onStop = onStopAction;
            FormBorderStyle = FormBorderStyle.None; ShowInTaskbar = false; TopMost = true;
            StartPosition = FormStartPosition.Manual; BackColor = PreviewStyle.Surface;
            Padding = new Padding(16); Width = 340; AutoSize = true; AutoSizeMode = AutoSizeMode.GrowAndShrink;
            SetStyle(ControlStyles.UserPaint | ControlStyles.AllPaintingInWmPaint | ControlStyles.OptimizedDoubleBuffer, true);
            Font = PreviewStyle.Type(9.5f, FontStyle.Regular, 1f);

            TableLayoutPanel root = new TableLayoutPanel { ColumnCount = 1, Dock = DockStyle.Top, AutoSize = true, AutoSizeMode = AutoSizeMode.GrowAndShrink, BackColor = PreviewStyle.Surface, Margin = Padding.Empty };
            root.ColumnStyles.Add(new ColumnStyle(SizeType.Percent, 100));

            TableLayoutPanel header = new TableLayoutPanel { ColumnCount = 2, Dock = DockStyle.Top, AutoSize = true, BackColor = PreviewStyle.Surface, Margin = new Padding(0, 0, 0, 12) };
            header.ColumnStyles.Add(new ColumnStyle(SizeType.Percent, 100)); header.ColumnStyles.Add(new ColumnStyle(SizeType.AutoSize));
            Label brand = new Label { Text = "Knot", AutoSize = true, Font = PreviewStyle.Type(12f, FontStyle.Bold, 1f), ForeColor = PreviewStyle.Ink, Margin = new Padding(0, 0, 0, 2) };
            statusLabel = new Label { Text = "공유 꺼짐", AutoSize = true, Font = PreviewStyle.Type(9f, FontStyle.Bold, 1f), ForeColor = PreviewStyle.Muted, Margin = Padding.Empty };
            TableLayoutPanel titleCol = new TableLayoutPanel { ColumnCount = 1, AutoSize = true, BackColor = PreviewStyle.Surface, Margin = Padding.Empty };
            titleCol.Controls.Add(brand); titleCol.Controls.Add(statusLabel);
            header.Controls.Add(titleCol, 0, 0);
            PreviewButton headerOpen = new PreviewButton("창 열기", PreviewButtonKind.Secondary, 1f) { MinimumSize = new Size(0, 32), Padding = new Padding(10, 5, 10, 5), Margin = Padding.Empty, Font = PreviewStyle.Type(8.5f, FontStyle.Bold, 1f) };
            headerOpen.Click += delegate { Hide(); if (onOpen != null) onOpen(); };
            header.Controls.Add(headerOpen, 1, 0); root.Controls.Add(header);

            codePlaque = new Panel { Dock = DockStyle.Top, Height = 54, BackColor = PreviewStyle.Canvas, Margin = new Padding(0, 0, 0, 12), Visible = false };
            codeLabel = new Label { Dock = DockStyle.Fill, TextAlign = ContentAlignment.MiddleCenter, Font = new Font("Consolas", 18f, FontStyle.Bold), ForeColor = PreviewStyle.Ink, BackColor = PreviewStyle.Canvas };
            codePlaque.Controls.Add(codeLabel); root.Controls.Add(codePlaque);

            primaryButton = new PreviewButton("화면 공유 시작", PreviewButtonKind.Primary, 1f) { Dock = DockStyle.Top, MinimumSize = new Size(0, 40), Margin = new Padding(0, 0, 0, 12), Font = PreviewStyle.Type(10f, FontStyle.Bold, 1f) };
            primaryButton.Click += delegate { if (currentRunPresent) { if (onStop != null) onStop(); } else { if (onStart != null) onStart(); } };
            root.Controls.Add(primaryButton);

            TableLayoutPanel grid = new TableLayoutPanel { ColumnCount = 2, RowCount = 3, Dock = DockStyle.Top, AutoSize = true, BackColor = PreviewStyle.Surface, Margin = new Padding(0, 0, 0, 10) };
            grid.ColumnStyles.Add(new ColumnStyle(SizeType.Percent, 50)); grid.ColumnStyles.Add(new ColumnStyle(SizeType.Percent, 50));
            filesTile = MakeTile("파일 공유 · 켜짐"); filesTile.Margin = new Padding(0, 0, 6, 8); filesTile.Click += delegate { if (onToggleFiles != null) onToggleFiles(); };
            audioTile = MakeTile("재생 소리 · 꺼짐"); audioTile.Margin = new Padding(6, 0, 0, 8); audioTile.Click += delegate { if (onToggleAudio != null) onToggleAudio(); };
            devicesTile = MakeTile("등록한 Mac"); devicesTile.Margin = new Padding(0, 0, 6, 0); devicesTile.Click += delegate { Hide(); if (onManageDevices != null) onManageDevices(); };
            openTile = MakeTile("전체 화면 설정"); openTile.Margin = new Padding(6, 0, 0, 0); openTile.Click += delegate { Hide(); if (onOpen != null) onOpen(); };
            grid.Controls.Add(filesTile, 0, 0); grid.Controls.Add(audioTile, 1, 0); grid.Controls.Add(devicesTile, 0, 1); grid.Controls.Add(openTile, 1, 1);
            PreviewButton remoteTile = MakeTile("원격 연결…"); remoteTile.Margin = new Padding(0, 8, 0, 0); remoteTile.Click += delegate { Hide(); if (onRemote != null) onRemote(); };
            grid.Controls.Add(remoteTile, 0, 2); grid.SetColumnSpan(remoteTile, 2); root.Controls.Add(grid);

            TableLayoutPanel footer = new TableLayoutPanel { ColumnCount = 2, Dock = DockStyle.Top, AutoSize = true, BackColor = PreviewStyle.Surface, Margin = new Padding(0, 2, 0, 0) };
            footer.ColumnStyles.Add(new ColumnStyle(SizeType.Percent, 100)); footer.ColumnStyles.Add(new ColumnStyle(SizeType.AutoSize));
            Label hint = new Label { Text = "트레이에서 바로 제어", AutoSize = true, Font = PreviewStyle.Type(8.5f, FontStyle.Regular, 1f), ForeColor = PreviewStyle.Muted, Margin = new Padding(0, 2, 0, 0) };
            LinkLabel exitLink = new LinkLabel { Text = "종료", AutoSize = true, Font = PreviewStyle.Type(8.5f, FontStyle.Regular, 1f), LinkColor = PreviewStyle.Muted, ActiveLinkColor = PreviewStyle.Danger, LinkBehavior = LinkBehavior.HoverUnderline };
            exitLink.Click += delegate { Hide(); if (onExit != null) onExit(); };
            footer.Controls.Add(hint, 0, 0); footer.Controls.Add(exitLink, 1, 0); root.Controls.Add(footer);
            Controls.Add(root); Deactivate += delegate { Hide(); };
        }

        private static PreviewButton MakeTile(string text)
        {
            return new PreviewButton(text, PreviewButtonKind.Navigation, 1f) { Dock = DockStyle.Fill, MinimumSize = new Size(0, 38), Padding = new Padding(8, 6, 8, 6), Font = PreviewStyle.Type(8.5f, FontStyle.Bold, 1f) };
        }

        internal void UpdateState(HostViewPhase phase, bool runPresent, string enrollmentCode, bool filesAllowed, bool audioAllowed)
        {
            currentRunPresent = runPresent;
            statusLabel.Text = HostPresentationCopy.FlyoutLabel(phase, runPresent);
            statusLabel.ForeColor = phase == HostViewPhase.Sharing || phase == HostViewPhase.RegisteredWaiting || phase == HostViewPhase.Invitation ? PreviewStyle.Accent : PreviewStyle.Muted;
            bool showCode = phase == HostViewPhase.Invitation && enrollmentCode != null && enrollmentCode.Length == 8;
            codePlaque.Visible = showCode;
            if (showCode) codeLabel.Text = enrollmentCode.Substring(0, 4) + " " + enrollmentCode.Substring(4, 4);
            primaryButton.Text = runPresent ? "공유 중지" : "화면 공유 시작";
            primaryButton.Kind = runPresent ? PreviewButtonKind.Danger : PreviewButtonKind.Primary; primaryButton.Invalidate();
            filesTile.Text = filesAllowed ? "파일 공유 · 켜짐" : "파일 공유 · 꺼짐"; filesTile.Selected = filesAllowed; filesTile.Enabled = !runPresent; filesTile.Invalidate();
            audioTile.Text = audioAllowed ? "재생 소리 · 켜짐" : "재생 소리 · 꺼짐"; audioTile.Selected = audioAllowed; audioTile.Enabled = !runPresent; audioTile.Invalidate();
        }

        internal void ToggleNearTray()
        {
            if (Visible) { Hide(); return; }
            PerformLayout();
            Rectangle area = Screen.PrimaryScreen != null ? Screen.PrimaryScreen.WorkingArea : new Rectangle(0, 0, 1280, 720);
            Location = new Point(Math.Max(area.Left + 12, area.Right - Width - 12), Math.Max(area.Top + 12, area.Bottom - Height - 12));
            Show(); Activate();
        }

        protected override void OnPaint(PaintEventArgs e)
        {
            base.OnPaint(e);
            using (Pen border = new Pen(PreviewStyle.Border, 1f)) e.Graphics.DrawRectangle(border, 0, 0, Math.Max(1, Width - 1), Math.Max(1, Height - 1));
        }
    }
}
