// SPDX-License-Identifier: GPL-3.0-only
using System;
using System.Collections.Generic;
using System.Drawing;
using System.Linq;
using System.Windows.Forms;

namespace Knot.NativePreview
{
    internal static class Program
    {
        [STAThread]
        private static void Main(string[] args)
        {
            if (NativeUpdateHandoff.TryRun(args)) return;
            Application.EnableVisualStyles();
            Application.SetCompatibleTextRenderingDefault(false);
            string refusal;
            using (IDisposable owner = HostStartup.AcquireOwner(out refusal))
            {
                if (owner == null) { MessageBox.Show(refusal, "Knot"); return; }
                Application.Run(new PreviewForm());
            }
        }
    }

    internal sealed partial class PreviewForm : Form
    {
        private NativeUpdates updates;
        private Label updateNotice;
        private PreviewButton updateAction;
        private readonly float scale;
        private readonly bool fixtureMode;
        private readonly string advertisedName;
        private readonly string buildVersion;
        private Label topBuildVersion;
        private readonly Action<string> fixtureTrace;
        private readonly FluentComboBox addresses, qualityProfiles;
        private readonly FluentToggleSwitch legacyMode, allowFiles, allowAudio;
        private readonly PreviewButton chooseFileFolder, openFileFolder;
        private readonly Label fileFolderValue, fileFolderHint;
        private string fileRootPath;
        private string fileRootName = "Knot Files";
        private readonly Label shareScope;
        private readonly FluentCodePlaque enrollmentCode;
        private readonly PreviewButton share, copy, stop, approve, decline, desktopNavigation, helpNavigation, networkDisclosure;
        private readonly TextBox status = new TextBox(), pin = new TextBox();
        private readonly FluentStatusPill badge;
        private readonly Label stateStep, stateTitle, stateDescription, hostIdentity, numberLifetime, requestName, requestAddress, requestWarning, networkValue, privacy, trustTitle;
        private readonly Panel scroll = new Panel();
        private readonly TableLayoutPanel body, helpBody, networkSettings, header, heroDetails, cardsGrid, rightStack;
        private readonly FlowLayoutPanel actions;
        private readonly PreviewCard taskCard, networkCard, qualityCard, filesCard;
        private readonly Panel main, footer;
        private readonly TableLayoutPanel requestPanel;
        private readonly PreviewTrustPanel trustPanel;
        private readonly MonitorIllustration illustration = new MonitorIllustration();
        private readonly List<Label> wrappingLabels = new List<Label>();
        private readonly Dictionary<Control, Font> ownedFonts = new Dictionary<Control, Font>();
        // Control.Visible includes ancestor visibility. Track the requested local
        // value so hidden pages do not repeatedly invalidate WinForms layout.
        private readonly Dictionary<Control, bool> localVisibility = new Dictionary<Control, bool>();
        private readonly HostSessionController session;
        private readonly HostShareChoices choices;
        private HostPowerMonitor powerMonitor; private HostTrayIcon trayIcon;
        private readonly Timer lifecycleTimer = new Timer();
        private Icon ownedIcon;
        private KnotBrandMark brandMark;
        // Only the test half of this form (tests/PreviewFormFixture.cs) sets these two.
        private HostViewSnapshot fixture = null;
        private string fixtureCode = "";
        private bool closing, helpVisible, networkExpanded, settingWrapWidths, responsiveLayout, compactMode, densityApplied, twoColumnApplied, twoColumnMode, heroSplitApplied, heroSplitMode;

        internal PreviewForm() : this(ShareLifecycle.PrivateAddresses(), false, null, 1f) { }

        // The separate fixture supplies fake adapters and omits action handlers.
        // Production Main cannot select fixture mode through arguments.
        internal PreviewForm(IEnumerable<AdapterChoice> adapters, bool visualFixture, Icon fixtureIcon, float layoutScale, Action<string> trace = null)
        {
            if (layoutScale < 1 || layoutScale > 2) throw new ArgumentException("Invalid fixture layout scale.");
            fixtureMode = visualFixture; scale = visualFixture ? layoutScale : 1f; fixtureTrace = visualFixture ? trace : null;
            session = new HostSessionController(OnUi, ApplyCurrentPresentation, ShowHelp, delegate(bool enabled) { if (enabled) lifecycleTimer.Start(); else lifecycleTimer.Stop(); }, delegate(bool awake) { if (powerMonitor != null) powerMonitor.SetKeepAwake(awake); }, new WindowsShellAdapters());
            advertisedName = PreviewCopy.DiscoveryName(visualFixture ? "작업용 Windows" : Environment.MachineName);
            choices = new HostShareChoices(advertisedName)
            {
                Adapter = delegate { return SelectedAdapter; }, LegacyMode = delegate { return legacyMode.Checked; }, Quality = delegate { return SelectedQuality; },
                AllowFiles = delegate { return allowFiles.Checked; }, FileRootPath = delegate { return fileRootPath; },
                RefreshAdapter = RefreshSelectedAdapter, PrepareAudio = PrepareAudioForStart
            };
            buildVersion = HostPresentationCopy.ReadBuildVersion(NativeUpdateConfiguration.Load);
            fileRootPath = visualFixture ? @"C:\Synthetic\Knot Files" : FileSharingOptions.DefaultRootPath;
            Text = "Knot Native Preview · " + (buildVersion ?? "빌드 정보 없음"); ClientSize = new Size(P(1040), P(740));
            MinimumSize = new Size(P(500), P(360)); StartPosition = FormStartPosition.CenterScreen;
            AutoScaleDimensions = new SizeF(96, 96); AutoScaleMode = visualFixture ? AutoScaleMode.None : AutoScaleMode.Dpi;
            SetOwnedFont(this, PreviewStyle.Type(10.5f, FontStyle.Regular, scale)); BackColor = PreviewStyle.Canvas;
            try
            {
                string installedIcon = System.IO.Path.Combine(AppDomain.CurrentDomain.BaseDirectory, "AppIcon.ico");
                ownedIcon = fixtureIcon != null ? (Icon)fixtureIcon.Clone() : System.IO.File.Exists(installedIcon) ? new Icon(installedIcon, 256, 256) : System.Drawing.Icon.ExtractAssociatedIcon(Application.ExecutablePath);
                if (ownedIcon != null) Icon = ownedIcon;
            }
            catch (ArgumentException) { } catch (System.Runtime.InteropServices.ExternalException) { } catch (NotSupportedException) { } catch (System.IO.FileNotFoundException) { }

            addresses = new FluentComboBox(scale); qualityProfiles = new FluentComboBox(scale);
            legacyMode = new FluentToggleSwitch(scale); allowFiles = new FluentToggleSwitch(scale); allowAudio = new FluentToggleSwitch(scale);
            enrollmentCode = new FluentCodePlaque(scale);
            share = ActionButton("화면 공유 시작", PreviewButtonKind.Primary);
            copy = ActionButton("연결 코드 복사", PreviewButtonKind.Primary);
            stop = ActionButton("공유 중지", PreviewButtonKind.Danger);
            approve = ActionButton("이 연결 허용", PreviewButtonKind.Primary);
            decline = ActionButton("거절", PreviewButtonKind.Secondary);
            desktopNavigation = ActionButton("이 PC 공유", PreviewButtonKind.Navigation);
            helpNavigation = ActionButton("연결 안내", PreviewButtonKind.Navigation);
            foreach (PreviewButton nav in new PreviewButton[] { desktopNavigation, helpNavigation }) { MakeSmall(nav, 9.5f, FontStyle.Bold, 14); nav.Margin = new Padding(0, 0, P(2), 0); }
            helpNavigation.Margin = Padding.Empty;
            networkDisclosure = ActionButton("연결 세부정보", PreviewButtonKind.Secondary);
            chooseFileFolder = ActionButton("폴더 변경", PreviewButtonKind.Secondary); openFileFolder = ActionButton("공유 폴더 열기", PreviewButtonKind.Secondary);
            foreach (PreviewButton button in new PreviewButton[] { networkDisclosure, chooseFileFolder, openFileFolder }) MakeSmall(button, 9, FontStyle.Regular, 10);

            main = new Panel { Dock = DockStyle.Fill, Margin = Padding.Empty, BackColor = PreviewStyle.Canvas };
            Controls.Add(main);
            badge = new FluentStatusPill(scale) { Text = "공유 전", ForeColor = PreviewStyle.Muted, Margin = new Padding(P(8), P(4), 0, 0) };
            SetOwnedFont(badge, PreviewStyle.Type(8.5f, FontStyle.Bold, scale));
            header = BuildTopBar();
            main.Controls.Add(header);

            footer = BuildFooter(); main.Controls.Add(footer);
            scroll.Dock = DockStyle.Fill; scroll.AutoScroll = true; scroll.BackColor = PreviewStyle.Canvas;
            main.Controls.Add(scroll); scroll.BringToFront();
            body = Column(); body.Padding = new Padding(P(26), P(14), P(26), P(12)); body.Dock = DockStyle.Top;
            scroll.Controls.Add(body);

            taskCard = new PreviewCard(scale); taskCard.Dock = DockStyle.Top; body.Controls.Add(taskCard);
            taskCard.Content.ColumnCount = 2; taskCard.Content.RowCount = 1; taskCard.Content.ColumnStyles.Clear(); taskCard.Content.RowStyles.Clear();
            taskCard.Content.ColumnStyles.Add(new ColumnStyle(SizeType.Percent, 42)); taskCard.Content.ColumnStyles.Add(new ColumnStyle(SizeType.Percent, 58));
            taskCard.Content.RowStyles.Add(new RowStyle(SizeType.AutoSize));
            illustration.Height = P(196); illustration.MinimumSize = new Size(0, P(196)); illustration.Dock = DockStyle.Fill;
            heroDetails = Column(); heroDetails.Dock = DockStyle.Top;
            stateStep = AddLabel(heroDetails, "01  화면 공유", 9, FontStyle.Bold, 6); stateStep.ForeColor = PreviewStyle.Accent;
            stateTitle = AddLabel(heroDetails, "Mac에서 이 화면을 사용하세요", 16, FontStyle.Bold, 6);
            stateDescription = AddLabel(heroDetails, "", 10f, FontStyle.Regular, 12);
            hostIdentity = AddLabel(heroDetails, "", 10.5f, FontStyle.Bold, 10);
            hostIdentity.AccessibleName = "Mac에서 선택할 이 Windows의 이름과 주소";

            enrollmentCode.Dock = DockStyle.Top; enrollmentCode.Height = P(58);
            enrollmentCode.Margin = new Padding(0, 0, 0, P(14));
            SetOwnedFont(enrollmentCode, new Font("Consolas", 28 * scale, FontStyle.Bold));
            enrollmentCode.AccessibleName = "8자리 일회용 연결번호";
            heroDetails.Controls.Add(enrollmentCode);
            numberLifetime = AddLabel(heroDetails, PreviewCopy.NumberLifetime, 9, FontStyle.Regular, 10);

            requestPanel = Column(); requestPanel.Dock = DockStyle.Top;
            requestName = AddLabel(requestPanel, "", 13, FontStyle.Bold, 4);
            requestAddress = AddLabel(requestPanel, "", 10.5f, FontStyle.Regular, 6);
            requestWarning = AddLabel(requestPanel, "Mac이 보낸 이름이에요. 아래 인증서 지문을 확인하세요.", 9, FontStyle.Regular, 14);
            heroDetails.Controls.Add(requestPanel);

            trustTitle = MakeLabel("인증서 지문 · Mac에 표시된 값과 비교해주세요", 9, FontStyle.Bold);
            wrappingLabels.Remove(trustTitle);
            pin.ReadOnly = true; pin.Multiline = true; pin.WordWrap = true; pin.BorderStyle = BorderStyle.None;
            SetOwnedFont(pin, new Font("Consolas", 10 * scale)); pin.BackColor = PreviewStyle.Surface; pin.ForeColor = PreviewStyle.Ink;
            pin.Height = P(43); pin.Margin = Padding.Empty;
            pin.AccessibleName = "현재 연결의 인증서 SHA-256 지문"; pin.ShortcutsEnabled = true;
            trustPanel = new PreviewTrustPanel(trustTitle, pin) { Dock = DockStyle.Top, Margin = new Padding(0, 0, 0, P(14)) };
            heroDetails.Controls.Add(trustPanel);

            shareScope = AddLabel(heroDetails, "", 8.5f, FontStyle.Regular, 14);
            shareScope.AccessibleName = "이번 공유의 화면 입력, 공유 폴더와 직접 끌어온 탐색기 항목 범위";

            actions = new FlowLayoutPanel { Dock = DockStyle.Top, AutoSize = true, WrapContents = true, Margin = Padding.Empty };
            actions.Controls.AddRange(new Control[] { share, copy, approve, decline });
            SetUpToggle(allowAudio, "재생 소리 포함 (마이크 제외)", "이번 화면 공유에 Windows 재생 소리 포함, 마이크는 제외", 9, FontStyle.Regular);
            allowAudio.Checked = false; allowAudio.Margin = new Padding(P(8), P(7), 0, 0);
            actions.Controls.Add(allowAudio);
            allowAudio.CheckedChanged += delegate { ApplyCurrentPresentation(); };
            heroDetails.Controls.Add(actions);
            taskCard.Content.Controls.Add(illustration, 0, 0); taskCard.Content.Controls.Add(heroDetails, 1, 0);

            cardsGrid = Column(); cardsGrid.Dock = DockStyle.Top; body.Controls.Add(cardsGrid);
            filesCard = new PreviewCard(scale); filesCard.Dock = DockStyle.Top;
            SetUpToggle(allowFiles, "파일 공유", "공유 폴더 송수신과 직접 끌어온 탐색기 항목 내보내기 허용", 10, FontStyle.Bold);
            allowFiles.Checked = true; allowFiles.Dock = DockStyle.Top; allowFiles.Margin = new Padding(0, 0, 0, P(8)); filesCard.Content.Controls.Add(allowFiles);
            fileFolderValue = AddLabel(filesCard.Content, fileRootPath, 9.5f, FontStyle.Regular, 10);
            fileFolderValue.AccessibleName = "Mac과 파일을 주고받을 Windows 공유 폴더";
            fileFolderHint = AddLabel(filesCard.Content, "", 9, FontStyle.Regular, 10); SetViewVisible(fileFolderHint, false);
            FlowLayoutPanel fileActions = new FlowLayoutPanel { Dock = DockStyle.Top, AutoSize = true, WrapContents = true, Margin = Padding.Empty };
            fileActions.Controls.AddRange(new Control[] { chooseFileFolder, openFileFolder }); filesCard.Content.Controls.Add(fileActions);

            rightStack = Column(); rightStack.Dock = DockStyle.Top;
            qualityCard = new PreviewCard(scale); qualityCard.Dock = DockStyle.Top; rightStack.Controls.Add(qualityCard);
            AddLabel(qualityCard.Content, "화질", 9, FontStyle.Bold, 8);
            SetUpSelector(qualityProfiles, "공유를 시작할 화면 화질");
            qualityProfiles.Items.AddRange(new object[] { MediaQualityProfile.Sharp4K, MediaQualityProfile.Smooth4K, MediaQualityProfile.Compatible1080 });
            qualityProfiles.SelectedIndex = 0; qualityCard.Content.Controls.Add(qualityProfiles);

            networkCard = new PreviewCard(scale); networkCard.Dock = DockStyle.Top; rightStack.Controls.Add(networkCard);
            TableLayoutPanel networkHeading = Column(); networkHeading.ColumnCount = 2; networkHeading.ColumnStyles.Clear();
            networkHeading.ColumnStyles.Add(new ColumnStyle(SizeType.Percent, 100)); networkHeading.ColumnStyles.Add(new ColumnStyle(SizeType.AutoSize));
            Label networkTitle = MakeLabel("연결 네트워크", 9, FontStyle.Bold); networkTitle.ForeColor = PreviewStyle.Muted;
            networkHeading.Controls.Add(networkTitle, 0, 0); networkHeading.Controls.Add(networkDisclosure, 1, 0);
            networkHeading.Dock = DockStyle.Top; networkCard.Content.Controls.Add(networkHeading);
            networkValue = MakeLabel("", 10.5f, FontStyle.Regular); networkValue.Margin = new Padding(0, P(4), 0, 0);
            networkCard.Content.Controls.Add(networkValue);
            networkSettings = Column(); networkSettings.Dock = DockStyle.Top; networkSettings.Margin = new Padding(0, P(14), 0, 0);
            networkSettings.Controls.Add(MakeLabel("같은 Wi-Fi 또는 Tailscale 경로를 선택하세요.", 9, FontStyle.Regular));
            SetUpSelector(addresses, "화면 공유에 사용할 네트워크"); addresses.Margin = new Padding(0, P(8), 0, 0);
            foreach (AdapterChoice choice in adapters) addresses.Items.Add(choice);
            if (addresses.Items.Count > 0) addresses.SelectedIndex = 0;
            networkSettings.Controls.Add(addresses);
            SetUpToggle(legacyMode, "고급: 긴 연결코드와 Windows 승인 사용", "기존 긴 연결코드 방식", 9, FontStyle.Regular);
            legacyMode.Dock = DockStyle.Top; legacyMode.Margin = new Padding(0, P(12), 0, 0); networkSettings.Controls.Add(legacyMode);
            SetViewVisible(networkSettings, false); networkCard.Content.Controls.Add(networkSettings);
            cardsGrid.Controls.Add(filesCard); cardsGrid.Controls.Add(rightStack);

            privacy = MakeLabel("허용한 연결에서만 화면과 입력을 공유해요. 연결 권한은 이번 세션에만 유지돼요.", 9, FontStyle.Regular);
            privacy.Margin = new Padding(P(2), 0, P(2), P(12)); body.Controls.Add(privacy);

            helpBody = BuildHelp(); helpBody.Dock = DockStyle.Top; SetViewVisible(helpBody, false); scroll.Controls.Add(helpBody);
            desktopNavigation.Click += delegate { ShowHelp(false); };
            helpNavigation.Click += delegate { ShowHelp(true); };
            networkDisclosure.Click += delegate { networkExpanded = !networkExpanded; SetViewVisible(networkSettings, networkExpanded); ApplyCurrentPresentation(); };
            legacyMode.CheckedChanged += delegate { if (!session.HasServer) ApplyCurrentPresentation(); };
            addresses.SelectedIndexChanged += delegate { UpdateNetwork(); };
            allowFiles.CheckedChanged += delegate { session.ClearFileStatusIfIdle(); ApplyCurrentPresentation(); };
            SizeChanged += delegate { ApplyResponsiveLayout(); UpdateWrapWidths(); };
            Shown += delegate
            {
                UpdateUpdaterPresentation();
                TraceFixture("shown-enter");
                // Complete native Show/activation before changing the hierarchy.
                // Exactly one deferred pass; layout outputs never enqueue more.
                BeginInvoke((MethodInvoker)delegate
                {
                    if (IsDisposed || Disposing) return;
                    TraceFixture("shown-deferred-enter"); ApplyResponsiveLayout(); UpdateWrapWidths(); TraceFixture("shown-deferred-exit");
                });
                TraceFixture("shown-exit");
            };
            // Child sizes are outputs of layout, not new presentation inputs.
            // Re-entering full layout from their SizeChanged callbacks creates
            // deferred AutoSize/scrollbar feedback, especially on hidden pages.
            lifecycleTimer.Interval = 250;
            lifecycleTimer.Tick += delegate { session.TickEnrollmentLifecycle(); };
            if (!fixtureMode) {
                BindActions(); qualityProfiles.SelectedIndex = NativePreferences.Quality;
                session.LoadCertificateRequirements();
                powerMonitor = new HostPowerMonitor(delegate { OnUi(delegate { session.OnEnvironmentRecovered(choices); }); });
                trayIcon = new HostTrayIcon(ownedIcon,
                    delegate { Show(); WindowState = FormWindowState.Normal; Activate(); },
                    delegate { session.StartShareFromButton(choices); }, delegate { session.StopShare(); }, ManageRegisteredDevices,
                    delegate { if (!session.HasServer) allowFiles.Checked = !allowFiles.Checked; },
                    delegate { if (!session.HasServer) allowAudio.Checked = !allowAudio.Checked; },
                    Close, delegate { RemoteViewerForm.Open(advertisedName, ownedIcon); });
                qualityProfiles.SelectedIndexChanged += delegate { NativePreferences.Quality = qualityProfiles.SelectedIndex; };
                updates = new NativeUpdates(); updates.Changed += delegate { OnUi(UpdateUpdaterPresentation); };
                updates.StartAutomaticChecks(); UpdateUpdaterPresentation();
                NativeUpdateResumeState updateResume = NativePreferences.ConsumeUpdateResume();
                if (updateResume != null) Shown += delegate {
                    try {
                        AdapterChoice restoredAdapter; FileSharingOptions scope;
                        if (!ShareLifecycle.TryResolveUpdateResume(updateResume, DateTime.UtcNow.Ticks, addresses.Items.OfType<AdapterChoice>().ToList(), null, out restoredAdapter, out scope)) return;
                        // Restore the exact prior consent before any listener or file scope can be constructed; never use default scope.
                        addresses.SelectedItem = restoredAdapter;
                        fileRootPath = updateResume.FileRootPath; fileRootName = scope.RootName;
                        allowFiles.Checked = updateResume.AllowFiles;
                        ApplyCurrentPresentation(); session.StartShare(choices, false);
                    } catch { }
                };
            }
            FormClosing += delegate
            {
                closing = true;
                if (trayIcon != null) { trayIcon.Dispose(); trayIcon = null; }
                if (powerMonitor != null) { powerMonitor.Dispose(); powerMonitor = null; }
                if (updates != null) updates.Dispose(); RemoteViewerForm.CloseOpen();
                enrollmentCode.Text = ""; enrollmentCode.AccessibleName = "8자리 일회용 연결번호"; pin.Clear(); session.Shutdown();
            };
            FormClosed += delegate { lifecycleTimer.Dispose(); if (ownedIcon != null) { ownedIcon.Dispose(); ownedIcon = null; } };
            session.InitializeStartupState(addresses.Items.Count > 0);
            UpdateNetwork(); ShowHelp(false); ApplyCurrentPresentation();
        }

        private int P(float value) { return (int)Math.Round(value * scale); }
        private void TraceFixture(string stage) { if (fixtureTrace != null) fixtureTrace(stage); }
        private PreviewButton ActionButton(string text, PreviewButtonKind kind)
        {
            PreviewButton button = new PreviewButton(text, kind, scale);
            SetOwnedFont(button, PreviewStyle.Type(kind == PreviewButtonKind.Navigation ? 10 : 10.5f, FontStyle.Bold, scale));
            return button;
        }
        private TableLayoutPanel Column()
        {
            TableLayoutPanel panel = new TableLayoutPanel { ColumnCount = 1, Dock = DockStyle.Top, AutoSize = true, AutoSizeMode = AutoSizeMode.GrowAndShrink, Margin = Padding.Empty, BackColor = Color.Transparent };
            panel.ColumnStyles.Add(new ColumnStyle(SizeType.Percent, 100)); return panel;
        }
        private Label MakeLabel(string text, float size, FontStyle style)
        {
            Label label = new Label { Text = text, AutoSize = true, Dock = DockStyle.Top, UseMnemonic = false,
                ForeColor = style == FontStyle.Bold ? PreviewStyle.Ink : PreviewStyle.Muted, BackColor = Color.Transparent, Margin = Padding.Empty, MaximumSize = new Size(P(650), 0) };
            SetOwnedFont(label, PreviewStyle.Type(size, style, scale));
            wrappingLabels.Add(label); return label;
        }
        private Label AddLabel(Control parent, string text, float size, FontStyle style, float gapBelow)
        {
            Label label = MakeLabel(text, size, style);
            label.Margin = new Padding(0, 0, 0, P(gapBelow)); parent.Controls.Add(label); return label;
        }
        private void MakeSmall(PreviewButton button, float size, FontStyle style, float sidePadding)
        {
            SetOwnedFont(button, PreviewStyle.Type(size, style, scale));
            button.MinimumSize = new Size(0, P(32)); button.Padding = new Padding(P(sidePadding), P(5), P(sidePadding), P(5));
        }
        private void SetUpSelector(FluentComboBox selector, string accessibleName)
        {
            selector.Dock = DockStyle.Top; selector.DropDownWidth = P(650); selector.AccessibleName = accessibleName;
            SetOwnedFont(selector, PreviewStyle.Type(10, FontStyle.Regular, scale));
        }
        private void SetUpToggle(FluentToggleSwitch toggle, string text, string accessibleName, float size, FontStyle style)
        {
            toggle.Text = text; toggle.AccessibleName = accessibleName;
            SetOwnedFont(toggle, PreviewStyle.Type(size, style, scale));
        }
        private TableLayoutPanel BuildTopBar()
        {
            TableLayoutPanel bar = new TableLayoutPanel { Dock = DockStyle.Top, AutoSize = true, AutoSizeMode = AutoSizeMode.GrowAndShrink, BackColor = PreviewStyle.Surface, Margin = Padding.Empty, Padding = new Padding(P(24), P(10), P(24), P(10)), ColumnCount = 3, RowCount = 1 };
            bar.ColumnStyles.Add(new ColumnStyle(SizeType.AutoSize)); bar.ColumnStyles.Add(new ColumnStyle(SizeType.Percent, 100)); bar.ColumnStyles.Add(new ColumnStyle(SizeType.AutoSize));
            bar.RowStyles.Add(new RowStyle(SizeType.AutoSize));
            bar.Paint += delegate(object sender, PaintEventArgs e) { using (Pen line = new Pen(PreviewStyle.Border)) e.Graphics.DrawLine(line, 0, bar.Height - 1, bar.Width, bar.Height - 1); };
            FlowLayoutPanel left = new FlowLayoutPanel { AutoSize = true, WrapContents = false, BackColor = PreviewStyle.Surface, Margin = Padding.Empty, Anchor = AnchorStyles.Left };
            brandMark = new KnotBrandMark(ownedIcon) { Width = P(26), Height = P(26), MinimumSize = new Size(P(26), P(26)), Margin = new Padding(0, P(3), P(8), 0) };
            Label name = new Label { Text = "Knot", AutoSize = true, UseMnemonic = false, ForeColor = PreviewStyle.Ink, BackColor = PreviewStyle.Surface, Margin = new Padding(0, P(4), P(4), 0) };
            SetOwnedFont(name, PreviewStyle.Type(13f, FontStyle.Bold, scale));
            left.Controls.AddRange(new Control[] { brandMark, name, badge });
            FlowLayoutPanel center = new FluentPillTrack(scale) { Margin = Padding.Empty, Anchor = AnchorStyles.None };
            center.Controls.AddRange(new Control[] { desktopNavigation, helpNavigation });
            topBuildVersion = new Label { Text = buildVersion ?? "빌드 정보 없음", AutoSize = true, UseMnemonic = false, ForeColor = PreviewStyle.Muted, BackColor = PreviewStyle.Surface, Anchor = AnchorStyles.Right, Margin = new Padding(P(10), P(6), 0, 0), AccessibleName = "Knot 버전 " + (buildVersion ?? "정보 없음") };
            SetOwnedFont(topBuildVersion, PreviewStyle.Type(8.5f, FontStyle.Regular, scale));
            bar.Controls.Add(left, 0, 0); bar.Controls.Add(center, 1, 0); bar.Controls.Add(topBuildVersion, 2, 0);
            return bar;
        }
        private Panel BuildFooter()
        {
            Panel footer = new Panel { Dock = DockStyle.Bottom, Height = P(56), Padding = new Padding(P(26), P(10), P(26), P(10)), BackColor = PreviewStyle.Surface };
            footer.Paint += delegate(object sender, PaintEventArgs e) { using (Pen line = new Pen(PreviewStyle.Border)) e.Graphics.DrawLine(line, 0, 0, footer.Width, 0); };
            TableLayoutPanel row = Column(); row.Dock = DockStyle.Fill; row.AutoSize = false; row.ColumnCount = 2; row.ColumnStyles.Clear();
            row.RowCount = 1; row.RowStyles.Add(new RowStyle(SizeType.Percent, 100));
            row.ColumnStyles.Add(new ColumnStyle(SizeType.Percent, 100)); row.ColumnStyles.Add(new ColumnStyle(SizeType.AutoSize));
            status.ReadOnly = true; status.Multiline = true; status.WordWrap = true; status.BorderStyle = BorderStyle.None;
            status.BackColor = PreviewStyle.Surface; status.ForeColor = PreviewStyle.Muted; SetOwnedFont(status, PreviewStyle.Type(9f, FontStyle.Regular, scale));
            status.Dock = DockStyle.Fill; status.Margin = new Padding(0, P(5), P(16), 0); status.AccessibleName = "현재 공유 상태";
            stop.Margin = Padding.Empty; row.Controls.Add(status, 0, 0); row.Controls.Add(stop, 1, 0); footer.Controls.Add(row); return footer;
        }
        private TableLayoutPanel BuildHelp()
        {
            TableLayoutPanel help = Column(); help.Padding = new Padding(P(28), P(16), P(28), P(18));
            PreviewCard steps = new PreviewCard(scale); steps.Dock = DockStyle.Top;
            AddLabel(steps.Content, "8자리 번호로 연결하기", 17, FontStyle.Bold, 20);
            foreach (HostHelpStep step in HostPresentationCopy.HelpSteps)
            {
                AddLabel(steps.Content, step.Title, 11, FontStyle.Bold, 6);
                AddLabel(steps.Content, step.Description, 10, FontStyle.Regular, 20);
            }
            AddLabel(steps.Content, HostPresentationCopy.LegacyHelpNotice, 9, FontStyle.Regular, 0);
            PreviewButton returnToSharing = ActionButton("이 PC 공유로 돌아가기", PreviewButtonKind.Secondary);
            returnToSharing.Margin = new Padding(0, P(16), 0, 0);
            returnToSharing.Click += delegate { ShowHelp(false); }; steps.Content.Controls.Add(returnToSharing);
            help.Controls.Add(steps);
            PreviewCard scope = new PreviewCard(scale); scope.Dock = DockStyle.Top;
            AddLabel(scope.Content, "이번 미리보기에서 알아둘 점", 12, FontStyle.Bold, 10);
            AddLabel(scope.Content, HostPresentationCopy.ScopeNotice, 10, FontStyle.Regular, 0);
            updateNotice = AddLabel(scope.Content, "서명된 업데이트 배포를 준비하고 있어요.", 10, FontStyle.Regular, 0);
            updateAction = ActionButton("업데이트 확인", PreviewButtonKind.Secondary);
            updateAction.Click += async delegate { if (updates == null) return; if (updates.Available) InstallUpdate(); else await updates.CheckAsync(); };
            scope.Content.Controls.Add(updateAction);
            PreviewButton manageDevices = ActionButton("등록한 Mac 관리", PreviewButtonKind.Secondary);
            manageDevices.Click += delegate { ManageRegisteredDevices(); }; scope.Content.Controls.Add(manageDevices);
            help.Controls.Add(scope); return help;
        }
        private void ShowHelp(bool show)
        {
            helpVisible = show; SetViewVisible(body, !show); SetViewVisible(helpBody, show);
            desktopNavigation.Selected = !show; helpNavigation.Selected = show; desktopNavigation.Invalidate(); helpNavigation.Invalidate();
            desktopNavigation.AccessibleDescription = show ? "이 PC 공유 화면으로 이동" : "현재 선택한 화면";
            helpNavigation.AccessibleDescription = show ? "현재 선택한 화면" : "연결 안내 화면으로 이동";
            scroll.AutoScrollPosition = Point.Empty; ApplyResponsiveLayout(); UpdateWrapWidths();
        }
        private float CurrentLayoutScale { get { return fixtureMode ? scale : DeviceDpi / 96f; } }
        private int R(float value) { return (int)Math.Round(value * CurrentLayoutScale); }
        private void SetViewVisible(Control control, bool visible)
        {
            bool previous;
            if (localVisibility.TryGetValue(control, out previous) && previous == visible) return;
            localVisibility[control] = visible;
            control.Visible = visible;
        }
        private void SetOwnedFont(Control control, Font next)
        {
            // All callers supply a newly allocated font. WinForms may ignore a
            // value-equal assignment and retain the previous font instance.
            Font previous = control.Font;
            if (ReferenceEquals(previous, next)) return;
            if (previous.Equals(next)) { next.Dispose(); return; }
            Font owned;
            bool mayRetire = ownedFonts.TryGetValue(control, out owned) && ReferenceEquals(owned, previous) &&
                !previous.IsSystemFont && (control.Parent == null || !ReferenceEquals(previous, control.Parent.Font));
            control.Font = next;
            if (!ReferenceEquals(control.Font, next)) { next.Dispose(); return; }
            ownedFonts[control] = next;
            if (mayRetire) previous.Dispose();
        }
        private int StatusTextHeight(int width)
        {
            return TextRenderer.MeasureText(status.Text.Length == 0 ? " " : status.Text, status.Font,
                new Size(Math.Max(40, width), 32767), TextFormatFlags.WordBreak | TextFormatFlags.TextBoxControl | TextFormatFlags.NoPadding).Height;
        }
        private void ApplyResponsiveLayout()
        {
            if (responsiveLayout || main == null || footer == null || body == null || helpBody == null || networkCard == null) return;
            responsiveLayout = true;
            try
            {
                TraceFixture("responsive-enter");
                HostViewSnapshot view = CurrentSnapshot();
                HostLayoutMetrics m = HostLayoutMetrics.Compute(ClientSize.Width, ClientSize.Height, CurrentLayoutScale, view.Phase, view.RunPresent);
                if (!densityApplied || compactMode != m.Compact)
                {
                    SetOwnedFont(stateTitle, PreviewStyle.Type(m.StateTitleFontSize, FontStyle.Bold, scale));
                    SetOwnedFont(requestName, PreviewStyle.Type(m.RequestNameFontSize, FontStyle.Bold, scale));
                    SetOwnedFont(requestAddress, PreviewStyle.Type(m.RequestAddressFontSize, FontStyle.Regular, scale));
                    SetOwnedFont(trustTitle, PreviewStyle.Type(m.TrustTitleFontSize, FontStyle.Bold, scale));
                    SetOwnedFont(enrollmentCode, new Font("Consolas", m.EnrollmentCodeFontSize * scale, FontStyle.Bold));
                    SetOwnedFont(stop, PreviewStyle.Type(m.ActionFontSize, FontStyle.Bold, scale));
                    SetOwnedFont(pin, new Font("Consolas", m.PinFontSize * scale));
                    foreach (PreviewButton action in new PreviewButton[] { share, copy, approve, decline })
                    {
                        SetOwnedFont(action, PreviewStyle.Type(m.ActionFontSize, FontStyle.Bold, scale));
                        action.MinimumSize = new Size(0, m.ActionMinHeight);
                        action.Padding = new Padding(m.ActionPadH, m.ActionPadV, m.ActionPadH, m.ActionPadV);
                    }
                    densityApplied = true;
                }
                body.SuspendLayout(); taskCard.Content.SuspendLayout(); heroDetails.SuspendLayout();
                try
                {
                    compactMode = m.Compact; enrollmentCode.Height = m.EnrollmentCodeHeight;
                    header.Padding = new Padding(m.HeaderPadH, m.HeaderPadTop, m.HeaderPadH, m.HeaderPadBottom);
                    body.Padding = helpBody.Padding = new Padding(m.BodyPadH, R(m.Compact ? 10 : 16), m.BodyPadH, m.BodyPadBottom);
                    taskCard.Padding = networkCard.Padding = qualityCard.Padding = filesCard.Padding = new Padding(m.CardPadding);
                    taskCard.Margin = networkCard.Margin = qualityCard.Margin = new Padding(0, 0, 0, m.CardBottomMargin);
                    foreach (Control control in helpBody.Controls) { PreviewCard card = control as PreviewCard; if (card != null) { card.Padding = new Padding(m.CardPadding); card.Margin = new Padding(0, 0, 0, m.CardBottomMargin); } }
                    SetViewVisible(illustration, m.ShowIllustration); SetViewVisible(stateStep, m.ShowStateStep);
                    SetViewVisible(stateTitle, m.ShowStateTitle); SetViewVisible(stateDescription, m.ShowStateDescription);
                    if (!heroSplitApplied || heroSplitMode != m.ShowIllustration)
                    {
                        illustration.Height = m.ShowIllustration ? R(196) : 0; illustration.MinimumSize = m.ShowIllustration ? new Size(0, R(196)) : Size.Empty;
                        illustration.Margin = m.ShowIllustration ? new Padding(0, 0, R(22), 0) : Padding.Empty;
                        taskCard.Content.ColumnStyles[0] = m.ShowIllustration ? new ColumnStyle(SizeType.Percent, 42) : new ColumnStyle(SizeType.Absolute, 0);
                        taskCard.Content.ColumnStyles[1] = new ColumnStyle(SizeType.Percent, m.ShowIllustration ? 58 : 100);
                        heroSplitMode = m.ShowIllustration; heroSplitApplied = true;
                    }
                    stateTitle.Margin = new Padding(0, 0, 0, m.StateTitleBottomMargin); stateDescription.Margin = new Padding(0, 0, 0, m.StateDescriptionBottomMargin);
                    hostIdentity.Margin = new Padding(0, 0, 0, m.IdentityBottomMargin); numberLifetime.Margin = new Padding(0, 0, 0, m.IdentityBottomMargin);
                    requestName.Margin = new Padding(0, 0, 0, R(4)); requestAddress.Margin = new Padding(0, 0, 0, R(6));
                    SetViewVisible(requestWarning, m.ShowRequestWarning); trustPanel.Margin = new Padding(0, 0, 0, m.TrustPanelBottomMargin);
                    SetViewVisible(networkCard, m.ShowNetworkCard); SetViewVisible(privacy, m.ShowPrivacy);
                    bool wantRight = (localVisibility.ContainsKey(qualityCard) ? localVisibility[qualityCard] : qualityCard.Visible) || m.ShowNetworkCard;
                    bool wantFiles = localVisibility.ContainsKey(filesCard) ? localVisibility[filesCard] : filesCard.Visible;
                    bool useTwoColumns = m.ShowTwoColumnCards && wantFiles && wantRight; SetViewVisible(rightStack, wantRight);
                    if (!twoColumnApplied || twoColumnMode != useTwoColumns)
                    {
                        FluentSplitLayout.Configure(cardsGrid, useTwoColumns, 50f, filesCard, rightStack, new Padding(0, 0, useTwoColumns ? R(7) : 0, m.CardBottomMargin), useTwoColumns ? new Padding(R(7), 0, 0, 0) : Padding.Empty, false);
                        twoColumnMode = useTwoColumns; twoColumnApplied = true;
                    }
                    stop.MinimumSize = new Size(0, m.ActionMinHeight); stop.Padding = new Padding(m.ActionPadH, m.ActionPadV, m.ActionPadH, m.ActionPadV);
                    footer.Padding = new Padding(m.FooterPadH, m.FooterPadV, m.FooterPadH, m.FooterPadV); status.Margin = new Padding(0, R(2), m.StatusRightMargin, 0);
                }
                finally { heroDetails.ResumeLayout(false); taskCard.Content.ResumeLayout(false); body.ResumeLayout(false); }
                TraceFixture("responsive-before-shell"); main.PerformLayout(); TraceFixture("responsive-after-shell");
                header.PerformLayout(); TraceFixture("responsive-after-header"); UpdateWrapWidths(); TraceFixture("responsive-after-wrap");
                if (!helpVisible) trustPanel.SetMetrics(m.TrustTitleGap, m.TrustMinPinHeight, m.TrustPadding);
                TraceFixture("responsive-after-trust");
                Size stopSize = view.RunPresent ? stop.GetPreferredSize(Size.Empty) : Size.Empty;
                int statusWidth = main.ClientSize.Width - footer.Padding.Horizontal - stopSize.Width - status.Margin.Horizontal;
                int contentHeight = Math.Max(stopSize.Height, StatusTextHeight(statusWidth) + status.Margin.Vertical + R(4));
                int footerHeight = Math.Max(m.FooterMinHeight, contentHeight + footer.Padding.Vertical);
                if (footer.Height != footerHeight) footer.Height = footerHeight;
                footer.PerformLayout();
                TraceFixture("responsive-after-footer");
                UpdateWrapWidths();
                TraceFixture("responsive-exit");
            }
            finally { responsiveLayout = false; }
        }
        private void UpdateWrapWidths()
        {
            if (settingWrapWidths) return;
            settingWrapWidths = true;
            HashSet<Control> parents = new HashSet<Control>();
            try
            {
                foreach (Label label in wrappingLabels)
                    if (label.Parent != null && label.Visible && parents.Add(label.Parent)) label.Parent.SuspendLayout();
                foreach (Label label in wrappingLabels)
                {
                    if (label.Parent == null || !label.Visible) continue;
                    int width = Math.Max(P(80), label.Parent.ClientSize.Width - label.Parent.Padding.Horizontal - label.Margin.Horizontal);
                    if (label.MaximumSize.Width != width) label.MaximumSize = new Size(width, 0);
                }
            }
            finally
            {
                foreach (Control parent in parents) parent.ResumeLayout(true);
                settingWrapWidths = false;
            }
        }
        private void UpdateNetwork()
        {
            if (networkValue != null) networkValue.Text = HostPresentationCopy.NetworkSummary(SelectedAdapter);
        }
        private HostViewSnapshot CurrentSnapshot()
        {
            if (fixtureMode && fixture != null) return fixture;
            return session.BuildSnapshot(addresses.Items.Count > 0, legacyMode.Checked);
        }
        private void ApplyCurrentPresentation() { ApplyPresentation(CurrentSnapshot()); }
        private void ApplyPresentation(HostViewSnapshot view)
        {
            string rawCode = fixtureMode ? fixtureCode : session.CurrentEnrollmentCode;
            string fileStatus = session.RawFileStatus;
            HostControlState state = new HostControlState(view, legacyMode.Checked, session.CertificateRenewalRequired, session.CertificateCompatibilityRequired,
                allowFiles.Checked, networkExpanded, fileStatus);
            HostPresentationCopy text = HostPresentationCopy.Build(view, rawCode, allowFiles.Checked, allowAudio.Checked,
                state.OffersRenewal, state.OffersConversion, fileRootName, fileRootPath, fileStatus);
            privacy.Text = text.Privacy;
            badge.Text = text.Badge;
            badge.ForeColor = badge.DotColor = state.BadgeTone == HostBadgeTone.Warning ? PreviewStyle.Warning : state.BadgeTone == HostBadgeTone.Live ? PreviewStyle.Accent : PreviewStyle.Muted;
            badge.PillBackground = state.BadgeTone == HostBadgeTone.Warning ? Color.FromArgb(254, 243, 199) : state.BadgeTone == HostBadgeTone.Live ? PreviewStyle.AccentWash : PreviewStyle.Rail;
            badge.Invalidate();
            stateStep.Text = text.Step; stateTitle.Text = text.Title; stateDescription.Text = text.Description;
            SetViewVisible(requestPanel, state.ShowRequest);
            requestName.Text = view.ViewerLabel + "  ·  확인되지 않은 이름";
            requestAddress.Text = "연결 주소  " + view.ObservedAddress;
            SetViewVisible(trustPanel, state.ShowPin);
            if (pin.Text != view.Pin) pin.Text = view.Pin;
            enrollmentCode.Text = text.FormattedEnrollmentCode;
            enrollmentCode.AccessibleName = text.EnrollmentAccessibleName;
            SetViewVisible(enrollmentCode, text.NumberReady);
            hostIdentity.Text = HostPresentationCopy.HostIdentityText(advertisedName, SelectedAdapter);
            SetViewVisible(hostIdentity, text.NumberReady); SetViewVisible(numberLifetime, text.NumberReady);
            SetViewVisible(share, text.Idle); share.Enabled = state.CanShare;
            share.Text = text.ShareButtonText;
            SetViewVisible(copy, state.ShowCopy); copy.Enabled = state.CanCopy;
            SetViewVisible(approve, state.ShowDecision); SetViewVisible(decline, state.ShowDecision);
            approve.Enabled = decline.Enabled = state.CanDecide;
            SetViewVisible(stop, view.RunPresent); stop.Enabled = state.CanStop;
            addresses.Enabled = legacyMode.Enabled = state.CanEditChoices; networkDisclosure.Enabled = true;
            qualityProfiles.Enabled = state.CanEditChoices;
            SetViewVisible(qualityCard, state.ShowQuality);
            shareScope.Text = text.ShareScopeText; SetViewVisible(shareScope, text.Idle);
            allowFiles.Enabled = chooseFileFolder.Enabled = state.CanEditChoices;
            allowAudio.Enabled = state.CanEditChoices;
            chooseFileFolder.Visible = state.CanEditChoices;
            openFileFolder.Visible = state.ShowOpenFolder;
            openFileFolder.Enabled = state.CanOpenFolder;
            fileFolderValue.Text = text.FileFolderValue; fileFolderHint.Text = text.FileFolderHint;
            SetViewVisible(fileFolderHint, text.FileFolderHint.Length != 0);
            fileFolderHint.ForeColor = PreviewStyle.Warning;
            SetViewVisible(filesCard, state.ShowFiles);
            if (status.Text != view.Status) status.Text = view.Status;
            if (trayIcon != null) trayIcon.UpdateState(view.Phase, view.RunPresent, rawCode, allowFiles.Checked, allowAudio.Checked);
            ApplyResponsiveLayout();
        }
        private AdapterChoice SelectedAdapter { get { return addresses.SelectedItem as AdapterChoice; } }
        private MediaQualityProfile SelectedQuality { get { return qualityProfiles.SelectedItem as MediaQualityProfile ?? MediaQualityProfile.Sharp4K; } }

        private void BindActions()
        {
            share.Click += delegate { session.StartShareFromButton(choices); };
            copy.Click += delegate { session.CopyInvitation(); };
            stop.Click += delegate { session.StopShare(); };
            approve.Click += delegate { session.Decide(true); }; decline.Click += delegate { session.Decide(false); };
            chooseFileFolder.Click += delegate
            {
                if (session.HasServer) return;
                using (FolderBrowserDialog picker = new FolderBrowserDialog())
                {
                    picker.Description = "이 폴더의 파일·폴더를 Mac과 주고받아요. 공유 중에는 변경할 수 없어요.";
                    if (System.IO.Directory.Exists(fileRootPath)) picker.SelectedPath = fileRootPath;
                    if (picker.ShowDialog(this) != DialogResult.OK || session.HasServer) return;
                    try
                    {
                        FileSharingOptions options = new FileSharingOptions(picker.SelectedPath);
                        fileRootPath = options.RootPath; fileRootName = options.RootName; ApplyCurrentPresentation();
                    }
                    catch (Exception) { session.SetStatus("이 폴더를 공유하도록 준비하지 못했어요. 다른 폴더를 선택해주세요."); }
                }
            };
            openFileFolder.Click += delegate
            {
                if (!session.IsActive || !allowFiles.Checked) return;
                try { HostStartup.OpenSharedFolder(fileRootPath); }
                catch (Exception) { session.SetStatus("공유 폴더를 열지 못했어요. 표시한 경로를 탐색기에서 확인해주세요."); }
            };
        }
        private void OnUi(Action action) { if (!closing && !IsDisposed && IsHandleCreated) try { BeginInvoke(new MethodInvoker(delegate { if (!closing && !IsDisposed) action(); })); } catch (InvalidOperationException) { } }
        private bool PrepareAudioForStart(bool ownerInitiated) { if (!ownerInitiated) allowAudio.Checked = false; return allowAudio.Checked; }
        private bool RefreshSelectedAdapter()
        {
            List<AdapterChoice> latest = ShareLifecycle.PrivateAddresses();
            int idx = session.PreferredAdapterIndex(latest, SelectedAdapter);
            addresses.Items.Clear();
            foreach (AdapterChoice item in latest) addresses.Items.Add(item);
            if (idx < 0) return false;
            addresses.SelectedIndex = idx;
            return true;
        }
        private void UpdateUpdaterPresentation()
        {
            if (updates == null || closing) return;
            updateNotice.Text = updates.Status;
            updateAction.Text = updates.Available ? "업데이트하고 다시 열기" : "업데이트 확인";
            updateAction.Enabled = updates.Configured && !updates.Busy;
        }
        private async void InstallUpdate()
        {
            if (updates == null) return;
            await updates.InstallAsync(delegate {
                session.PrepareUpdateExit(SelectedAdapter, allowFiles.Checked, fileRootPath);
                Close();
            });
        }
        private void ManageRegisteredDevices()
        {
            if (fixtureMode) return;
            RegisteredDevicesDialog.Show(this, P(460), P(330), P(40),
                delegate { return session.HasServer; }, delegate { session.StopShare(); }, delegate { session.ShareRequested = false; });
        }
    }
}
