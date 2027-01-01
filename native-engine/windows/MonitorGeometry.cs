// SPDX-License-Identifier: GPL-3.0-only
using System;
using System.Drawing;
using System.Drawing.Drawing2D;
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

    /// Option C Command Hub: Windows 11 Quick-Settings-style floating tray flyout.
    internal sealed class HostTrayFlyout : Form
    {
        private readonly Label statusLabel, codeLabel;
        private readonly PreviewButton primaryButton, filesTile, audioTile, devicesTile, openTile;
        private readonly LinkLabel exitLink;
        private readonly Panel codePlaque;
        private bool currentRunPresent;
        private readonly Action onStart, onStop;

        internal HostTrayFlyout(Action onOpen, Action onStartAction, Action onStopAction, Action onManageDevices, Action onToggleFiles, Action onToggleAudio, Action onExit)
        {
            onStart = onStartAction;
            onStop = onStopAction;
            FormBorderStyle = FormBorderStyle.None;
            ShowInTaskbar = false;
            TopMost = true;
            StartPosition = FormStartPosition.Manual;
            BackColor = PreviewStyle.Surface;
            Padding = new Padding(16);
            Width = 340;
            AutoSize = true;
            AutoSizeMode = AutoSizeMode.GrowAndShrink;
            SetStyle(ControlStyles.UserPaint | ControlStyles.AllPaintingInWmPaint | ControlStyles.OptimizedDoubleBuffer, true);
            Font = PreviewStyle.Type(9.5f, FontStyle.Regular, 1f);

            TableLayoutPanel root = new TableLayoutPanel { ColumnCount = 1, Dock = DockStyle.Top, AutoSize = true, AutoSizeMode = AutoSizeMode.GrowAndShrink, BackColor = PreviewStyle.Surface, Margin = Padding.Empty };
            root.ColumnStyles.Add(new ColumnStyle(SizeType.Percent, 100));

            TableLayoutPanel header = new TableLayoutPanel { ColumnCount = 2, Dock = DockStyle.Top, AutoSize = true, BackColor = PreviewStyle.Surface, Margin = new Padding(0, 0, 0, 12) };
            header.ColumnStyles.Add(new ColumnStyle(SizeType.Percent, 100));
            header.ColumnStyles.Add(new ColumnStyle(SizeType.AutoSize));
            Label brand = new Label { Text = "Knot", AutoSize = true, Font = PreviewStyle.Type(12f, FontStyle.Bold, 1f), ForeColor = PreviewStyle.Ink, Margin = new Padding(0, 0, 0, 2) };
            statusLabel = new Label { Text = "공유 꺼짐", AutoSize = true, Font = PreviewStyle.Type(9f, FontStyle.Bold, 1f), ForeColor = PreviewStyle.Muted, Margin = Padding.Empty };
            TableLayoutPanel titleCol = new TableLayoutPanel { ColumnCount = 1, AutoSize = true, BackColor = PreviewStyle.Surface, Margin = Padding.Empty };
            titleCol.Controls.Add(brand); titleCol.Controls.Add(statusLabel);
            header.Controls.Add(titleCol, 0, 0);
            PreviewButton headerOpen = new PreviewButton("창 열기", PreviewButtonKind.Secondary, 1f) { MinimumSize = new Size(0, 32), Padding = new Padding(10, 5, 10, 5), Margin = Padding.Empty };
            headerOpen.Font = PreviewStyle.Type(8.5f, FontStyle.Bold, 1f);
            headerOpen.Click += delegate { Hide(); if (onOpen != null) onOpen(); };
            header.Controls.Add(headerOpen, 1, 0);
            root.Controls.Add(header);

            codePlaque = new Panel { Dock = DockStyle.Top, Height = 56, BackColor = PreviewStyle.Canvas, Margin = new Padding(0, 0, 0, 12), Visible = false };
            codeLabel = new Label { Dock = DockStyle.Fill, TextAlign = ContentAlignment.MiddleCenter, Font = new Font("Consolas", 18f, FontStyle.Bold), ForeColor = PreviewStyle.Ink, BackColor = PreviewStyle.Canvas };
            codePlaque.Controls.Add(codeLabel);
            root.Controls.Add(codePlaque);

            primaryButton = new PreviewButton("화면 공유 시작", PreviewButtonKind.Primary, 1f) { Dock = DockStyle.Top, MinimumSize = new Size(0, 40), Margin = new Padding(0, 0, 0, 12) };
            primaryButton.Font = PreviewStyle.Type(10f, FontStyle.Bold, 1f);
            primaryButton.Click += delegate { if (currentRunPresent) { if (onStop != null) onStop(); } else { if (onStart != null) onStart(); } };
            root.Controls.Add(primaryButton);

            TableLayoutPanel grid = new TableLayoutPanel { ColumnCount = 2, RowCount = 2, Dock = DockStyle.Top, AutoSize = true, BackColor = PreviewStyle.Surface, Margin = new Padding(0, 0, 0, 10) };
            grid.ColumnStyles.Add(new ColumnStyle(SizeType.Percent, 50));
            grid.ColumnStyles.Add(new ColumnStyle(SizeType.Percent, 50));
            filesTile = MakeTile("파일 공유 · 켜짐");
            filesTile.Margin = new Padding(0, 0, 6, 8);
            filesTile.Click += delegate { if (onToggleFiles != null) onToggleFiles(); };
            audioTile = MakeTile("재생 소리 · 꺼짐");
            audioTile.Margin = new Padding(6, 0, 0, 8);
            audioTile.Click += delegate { if (onToggleAudio != null) onToggleAudio(); };
            devicesTile = MakeTile("등록한 Mac");
            devicesTile.Margin = new Padding(0, 0, 6, 0);
            devicesTile.Click += delegate { Hide(); if (onManageDevices != null) onManageDevices(); };
            openTile = MakeTile("전체 화면 설정");
            openTile.Margin = new Padding(6, 0, 0, 0);
            openTile.Click += delegate { Hide(); if (onOpen != null) onOpen(); };
            grid.Controls.Add(filesTile, 0, 0); grid.Controls.Add(audioTile, 1, 0);
            grid.Controls.Add(devicesTile, 0, 1); grid.Controls.Add(openTile, 1, 1);
            root.Controls.Add(grid);

            TableLayoutPanel footer = new TableLayoutPanel { ColumnCount = 2, Dock = DockStyle.Top, AutoSize = true, BackColor = PreviewStyle.Surface, Margin = new Padding(0, 2, 0, 0) };
            footer.ColumnStyles.Add(new ColumnStyle(SizeType.Percent, 100));
            footer.ColumnStyles.Add(new ColumnStyle(SizeType.AutoSize));
            Label hint = new Label { Text = "트레이에서 바로 제어", AutoSize = true, Font = PreviewStyle.Type(8.5f, FontStyle.Regular, 1f), ForeColor = PreviewStyle.Muted, Margin = new Padding(0, 2, 0, 0) };
            exitLink = new LinkLabel { Text = "종료", AutoSize = true, Font = PreviewStyle.Type(8.5f, FontStyle.Regular, 1f), LinkColor = PreviewStyle.Muted, ActiveLinkColor = PreviewStyle.Danger, LinkBehavior = LinkBehavior.HoverUnderline };
            exitLink.Click += delegate { Hide(); if (onExit != null) onExit(); };
            footer.Controls.Add(hint, 0, 0); footer.Controls.Add(exitLink, 1, 0);
            root.Controls.Add(footer);

            Controls.Add(root);
            Deactivate += delegate { Hide(); };
        }

        private static PreviewButton MakeTile(string text)
        {
            PreviewButton tile = new PreviewButton(text, PreviewButtonKind.Navigation, 1f) { Dock = DockStyle.Fill, MinimumSize = new Size(0, 38), Padding = new Padding(8, 6, 8, 6) };
            tile.Font = PreviewStyle.Type(8.5f, FontStyle.Bold, 1f);
            return tile;
        }

        internal void UpdateState(HostViewPhase phase, bool runPresent, string enrollmentCode, bool filesAllowed, bool audioAllowed)
        {
            currentRunPresent = runPresent;
            statusLabel.Text = phase == HostViewPhase.Sharing ? "● Mac 연결됨"
                : phase == HostViewPhase.RegisteredWaiting ? "● 등록된 Mac 대기"
                : phase == HostViewPhase.Invitation ? "● 8자리 번호 대기"
                : runPresent ? "● 연결 준비 중" : "○ 공유 꺼짐";
            statusLabel.ForeColor = phase == HostViewPhase.Sharing || phase == HostViewPhase.RegisteredWaiting || phase == HostViewPhase.Invitation ? PreviewStyle.Accent : PreviewStyle.Muted;
            bool showCode = phase == HostViewPhase.Invitation && enrollmentCode != null && enrollmentCode.Length == 8;
            codePlaque.Visible = showCode;
            if (showCode) codeLabel.Text = enrollmentCode.Substring(0, 4) + " " + enrollmentCode.Substring(4, 4);
            primaryButton.Text = runPresent ? "공유 중지" : "화면 공유 시작";
            primaryButton.Kind = runPresent ? PreviewButtonKind.Danger : PreviewButtonKind.Primary;
            primaryButton.Invalidate();
            filesTile.Text = filesAllowed ? "파일 공유 · 켜짐" : "파일 공유 · 꺼짐";
            filesTile.Selected = filesAllowed; filesTile.Enabled = !runPresent; filesTile.Invalidate();
            audioTile.Text = audioAllowed ? "재생 소리 · 켜짐" : "재생 소리 · 꺼짐";
            audioTile.Selected = audioAllowed; audioTile.Enabled = !runPresent; audioTile.Invalidate();
        }

        internal void ToggleNearTray()
        {
            if (Visible) { Hide(); return; }
            PerformLayout();
            Rectangle area = Screen.PrimaryScreen != null ? Screen.PrimaryScreen.WorkingArea : new Rectangle(0, 0, 1280, 720);
            int x = Math.Max(area.Left + 12, area.Right - Width - 12);
            int y = Math.Max(area.Top + 12, area.Bottom - Height - 12);
            Location = new Point(x, y);
            Show();
            Activate();
        }

        protected override void OnPaint(PaintEventArgs e)
        {
            base.OnPaint(e);
            using (Pen border = new Pen(PreviewStyle.Border, 1f))
                e.Graphics.DrawRectangle(border, 0, 0, Math.Max(1, Width - 1), Math.Max(1, Height - 1));
        }
    }
}
