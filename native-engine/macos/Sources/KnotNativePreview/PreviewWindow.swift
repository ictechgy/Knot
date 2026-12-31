import AppKit
import SwiftUI
import KnotNativeCore

struct PreviewWindow: View {
    @ObservedObject var model: SessionModel
    var updates: NativeUpdateModel?
    // Only the separately compiled synthetic renderer supplies these values.
    var simulatedDesktop: AnyView? = nil
    var simulatedFullscreen: Bool? = nil
    var simulatedFiles: FileTransferModel? = nil
    var simulatedAudio: NativeAudioSession? = nil
    var simulatedVideo: VideoControlModel? = nil
    @StateObject private var windowState: NativeWindowState
    @StateObject private var enrollment: EnrollmentModel
    @State private var secret = ""
    @State private var showingHelp = false
    @State private var showingOptions = false
    @State private var showingLegacy = false
    @State private var showingAlternatives = false
    @State private var showingFiles = false
    @StateObject private var filePromises = NativeFilePromiseOwner()
    @FocusState private var codeFocused: Bool
    @State private var activeTarget: NativeTarget?
    @State private var showingStorageWarning = false
    @State private var storageWarningDismissed = false

    init(model: SessionModel, simulatedDesktop: AnyView? = nil, initialHelp: Bool = false, simulatedFullscreen: Bool? = nil, enrollment: EnrollmentModel? = nil, initialManualAddress: Bool = false, windowState: NativeWindowState? = nil, simulatedFiles: FileTransferModel? = nil, initialFiles: Bool = false, updates: NativeUpdateModel? = nil, simulatedAudio: NativeAudioSession? = nil, simulatedVideo: VideoControlModel? = nil) {
        self.model = model
        self.updates = updates
        _windowState = StateObject(wrappedValue: windowState ?? NativeWindowState())
        _enrollment = StateObject(wrappedValue: enrollment ?? EnrollmentModel())
        _showingAlternatives = State(initialValue: initialManualAddress)
        self.simulatedDesktop = simulatedDesktop
        self.simulatedFullscreen = simulatedFullscreen
        self.simulatedFiles = simulatedFiles
        self.simulatedAudio = simulatedAudio
        self.simulatedVideo = simulatedVideo
        _showingFiles = State(initialValue: initialFiles)
        _showingHelp = State(initialValue: initialHelp)
        _showingOptions = State(initialValue: model.status == "Choose a viewer label of 1–64 UTF-8 bytes without control characters.")
    }

    private var phaseTitle: String {
        NativePreviewPresentation.phaseTitle(
            sessionPhase: model.phase, hasPendingReconnect: model.hasPendingReconnect,
            numberAuthorized: model.numberAuthorized, active: model.active,
            enrollmentPhase: enrollment.phase, enrollmentBusy: enrollment.busy)
    }
    private var reviewedTarget: NativeTarget? {
        guard let value = model.invitation else { return nil }
        return NativeTarget(address: value.address, port: value.port, pin: value.certificateSHA256)
    }
    var body: some View {
        Group {
            if model.active { session }
            else {
                HStack(spacing: 0) {
                    NativeSidebarView(
                        versionText: model.diagnostics.buildIdentity.version ?? "빌드 정보 없음",
                        diagnosticVersion: model.diagnostics.buildIdentity.diagnosticValue,
                        showingHelp: $showingHelp)
                    Divider()
                    ScrollView {
                        VStack(alignment: .leading, spacing: 24) {
                            if showingHelp { NativeHelpPageView(onBack: { showingHelp = false }) }
                            else { connectionPage }
                        }.frame(maxWidth: 760, alignment: .leading)
                            .padding(.horizontal, 32).padding(.top, 32).padding(.bottom, 28)
                            .frame(maxWidth: .infinity, alignment: .topLeading)
                    }.background(NativeStyle.canvas)
                }
            }
        }.frame(minWidth: 880, minHeight: 620)
            .background(NativeStyle.canvas)
            .background(NativeWindowProbe(state: windowState))
            .tint(.blue)
            .onChange(of: windowState.isFullscreen) { _, _ in
                model.showFullscreenControls = false; model.releaseInput()
            }
            .onAppear { windowState.bindSession(model, enrollment: enrollment); if showingFiles { model.setFileUIInputSuspended(true) } }
            .onDisappear { enrollment.cancel(); secret = "" }
            .onChange(of: enrollment.selectedID) { _, selected in
                codeFocused = selected != nil
            }
            .onChange(of: model.savedDeviceStorageMessage) { _, _ in storageWarningDismissed = false }
            .onChange(of: model.isSystemSleeping) { _, sleeping in
                if sleeping, enrollment.busy { enrollment.interrupt(.sleep) }
            }
            .onChange(of: model.active) { _, active in
                enrollment.cancel()
                if !active { activeTarget = nil; setFilesVisible(false); filePromises.reset() }
            }
    }

    private var connectionPage: some View {
        Group {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 9) {
                    Text("Windows에 연결").font(.system(size: 28, weight: .bold))
                    Text("이 Mac에서 Windows의 화면과 키보드를 사용해요.")
                        .font(.system(size: 14)).foregroundStyle(.secondary)
                }
                Spacer(minLength: 16)
                NativeStatusChip(title: phaseTitle,
                    symbol: model.phase == .failed || enrollment.phase == .failed ? "exclamationmark.circle" : enrollment.busy ? "clock" : "circle",
                    tint: model.phase == .failed || enrollment.phase == .failed ? .orange : .secondary)
            }
            savedDeviceStorageWarning
            if model.hasPendingReconnect {
                VStack(alignment: .leading, spacing: 14) {
                    Label("등록된 PC에 다시 연결해요", systemImage: "arrow.clockwise").font(.headline)
                    Text(model.status).font(.system(size: 13)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    Button("재연결 취소") { enrollment.cancel(); model.disconnect() }
                        .buttonStyle(.bordered)
                        .accessibilityHint("자동 재연결을 멈추고 다른 PC를 선택할 수 있어요.")
                }.padding(20).nativePanel()
            } else {
                Group {
                    if model.phase == .failed || model.status == "Choose a viewer label of 1–64 UTF-8 bytes without control characters." {
                        NativeFailurePanel(message: NativeCopy.status(model.status, reconnectMethod: model.reconnectMethod))
                    }
                    if !model.savedDevices.isEmpty {
                        NativeSavedDevicesCard(
                            devices: model.savedDevices,
                            onConnect: { id in
                                guard !model.active, !model.isSystemSleeping else { return }
                                enrollment.cancel(); model.connectSaved(id)
                            },
                            onForget: { model.forgetSaved($0) }
                        )
                    }
                    if let target = reviewedTarget {
                        NativeTargetReviewCard(
                            target: target,
                            onClear: { model.invitation = nil },
                            onConnect: { connectReviewedTarget(target) }
                        )
                    } else {
                        NativeConnectionProgressBar(step: NativePreviewPresentation.connectionStep(
                            hasSelected: enrollment.selected != nil,
                            hasCandidates: !enrollment.candidates.isEmpty))
                        if let candidate = enrollment.selected {
                            NativeEnrollmentNumberCard(
                                enrollment: enrollment, candidate: candidate, rememberThisPC: $model.rememberThisPC,
                                codeFocused: $codeFocused,
                                onChangePC: { codeFocused = false; enrollment.changePC() },
                                onConnect: connectNumber
                            )
                        } else {
                            NativeDiscoveryCard(
                                enrollment: enrollment, discoveryTitle: discoveryTitle,
                                onSelect: { candidate in
                                    guard !model.active, !model.isSystemSleeping else { return }
                                    model.prepareForNewTarget()
                                    secret = ""; model.invitation = nil; activeTarget = nil
                                    enrollment.select(candidate.id)
                                },
                                onFind: { findPC() },
                                onShowHelp: { showingHelp = true }
                            )
                            alternateMethods
                        }
                    }
                }.disabled(model.isAuthorizingSavedDeviceStorage)
            }
            DisclosureGroup(isExpanded: $showingOptions) {
                VStack(alignment: .leading, spacing: 10) {
                    TextField("Windows에 표시할 Mac 이름", text: $model.viewerLabel).textFieldStyle(.roundedBorder)
                        .accessibilityLabel("Windows에 표시할 Mac 이름")
                    Text("이 이름은 연결 요청의 참고 정보예요. 확인된 기기 신원을 뜻하지 않아요.")
                        .font(.system(size: 12)).foregroundStyle(.secondary)
                    Toggle("등록 기기의 일시적인 끊김 자동 복구", isOn: $model.autoReconnect)
                    Text(model.diagnostics.buildIdentity.displayText)
                        .font(.system(size: 12)).foregroundStyle(.secondary).textSelection(.enabled)
                    Divider()
                    NativeIdleVideoSettings(minutes: $model.idleVideoMinutes, backgroundOnly: $model.idleVideoBackgroundOnly,
                        onInteraction: { model.acceptedLocalInteraction() })
                    Text("빠른 화면 전환 · Control+Option+Command+B").font(.system(size: 12)).foregroundStyle(.secondary)
                    if let updates { NativeUpdatesView(updates: updates, beforeExit: { model.prepareForUpdate() }) }
                }.padding(.top, 12)
            } label: { Label("연결 설정 · 내 Mac 이름", systemImage: "laptopcomputer").font(.system(size: 13)) }
                .disabled(enrollment.busy).padding(16).nativePanel()
            NativeConnectionDiagnosticsView(diagnostics: model.diagnostics)
            Text("미리보기 · Windows 11 SDR 기본 화면 → Apple Silicon Mac")
                .font(.system(size: 11)).foregroundStyle(.tertiary)
        }
    }

    @ViewBuilder private var savedDeviceStorageWarning: some View {
        if let message = model.savedDeviceStorageMessage {
            NativeStorageWarningBanner(
                message: message,
                isAuthorizing: model.isAuthorizingSavedDeviceStorage,
                onAuthorize: { model.releaseInput(); model.authorizeSavedDeviceStorage() }
            )
        }
    }

    @ViewBuilder private var sessionStorageWarningControl: some View {
        if model.savedDeviceStorageMessage != nil, !storageWarningDismissed {
            HStack(spacing: 8) {
                Button { model.releaseInput(); showingStorageWarning = true } label: {
                    Label(model.isAuthorizingSavedDeviceStorage ? "키체인 접근 확인 중…" : "자동 재연결 등록 확인",
                          systemImage: "exclamationmark.triangle")
                }.buttonStyle(.plain)
                    .popover(isPresented: $showingStorageWarning) {
                        savedDeviceStorageWarning.frame(width: 430).padding(12)
                    }
                Button { storageWarningDismissed = true; showingStorageWarning = false } label: {
                    Image(systemName: "xmark")
                }.buttonStyle(.plain).accessibilityLabel("이번 화면에서 등록 안내 접기")
            }.font(.system(size: 12)).padding(10).nativePanel()
        }
    }

    private var discoveryTitle: String {
        NativePreviewPresentation.discoveryTitle(
            enrollmentPhase: enrollment.phase,
            hasCandidates: !enrollment.candidates.isEmpty,
            hasSearched: enrollment.hasSearched)
    }

    private var alternateMethods: some View {
        DisclosureGroup(isExpanded: $showingAlternatives) {
            VStack(alignment: .leading, spacing: 16) {
                VStack(alignment: .leading, spacing: 10) {
                    Label("LAN / Tailscale 주소로 PC 찾기", systemImage: "network").font(.system(size: 13, weight: .medium))
                    Text("주변 검색은 같은 네트워크에서 동작해요. Windows 공유 화면의 LAN/Tailscale IPv4 주소로도 찾을 수 있어요. 찾은 PC를 선택한 뒤 번호를 입력하세요.")
                        .font(.system(size: 12)).foregroundStyle(.secondary)
                    HStack {
                        TextField("192.168.x.x 또는 100.x.x.x", text: $enrollment.manualAddress)
                            .textFieldStyle(.roundedBorder).accessibilityLabel("Windows의 LAN 또는 Tailscale IPv4 주소")
                            .onSubmit { findPC(manual: true) }
                        Button("주소로 찾기") { findPC(manual: true) }.disabled(enrollment.busy)
                    }
                }
                Divider()
                DisclosureGroup(isExpanded: $showingLegacy) {
                    NativeInvitationInputCard(secret: $secret, onReview: review).padding(.top, 12)
                } label: { Label("긴 연결 코드 · 호환 모드", systemImage: "link").font(.system(size: 13)) }
            }.padding(.top, 14)
        } label: { Label("다른 연결 방법", systemImage: "ellipsis.circle").font(.system(size: 13)) }
            .disabled(enrollment.busy).padding(16).nativePanel()
    }
    private func findPC(manual: Bool = false) {
        guard !model.active, !model.isSystemSleeping else { return }
        model.prepareForNewTarget()
        secret = ""; model.invitation = nil; activeTarget = nil
        codeFocused = false
        enrollment.find(manual: manual)
    }
    private func connectNumber() {
        guard !model.active, !model.isSystemSleeping else { return }
        guard Invitation.validViewerLabel(model.viewerLabel) else {
            enrollment.code = ""; model.status = "Choose a viewer label of 1–64 UTF-8 bytes without control characters."; showingOptions = true; return
        }
        codeFocused = false
        secret = ""; model.invitation = nil
        enrollment.connect(name: model.viewerLabel) { result in
            guard !model.active, !model.isSystemSleeping else {
                enrollment.interrupt(model.isSystemSleeping ? .sleep : .anotherConnection, authenticated: true); return
            }
            let value = result.offer.invitation
            model.savedDeviceLabel = enrollment.selected?.name ?? "Windows PC"
            activeTarget = NativeTarget(address: value.address, port: value.port, pin: value.certificateSHA256)
            model.connectAuthenticated(result)
        }
    }

    private func connectReviewedTarget(_ target: NativeTarget) {
        guard !model.active, !model.isSystemSleeping else { return }
        guard Invitation.validViewerLabel(model.viewerLabel) else {
            model.status = "Choose a viewer label of 1–64 UTF-8 bytes without control characters."
            showingOptions = true
            return
        }
        enrollment.cancel(); secret = ""
        activeTarget = target
        model.connect()
    }

    private var immersive: Bool { simulatedFullscreen ?? windowState.isFullscreen }
    private var session: some View {
        VStack(spacing: 0) {
            sessionToolbar
                .frame(height: immersive ? 0 : nil).clipped()
                .allowsHitTesting(!immersive).accessibilityHidden(immersive)
            Divider().frame(height: immersive ? 0 : nil).clipped()
            // This sibling position and identity stay stable for all active
            // phases and fullscreen changes. Chrome overlays never reparent it.
            Group {
                if let simulatedDesktop { simulatedDesktop }
                else { NativeDesktop(model: model, onFilesDropped: { setFilesVisible(true) }, inputSuspended: showingFiles) }
            }.frame(maxWidth: .infinity, maxHeight: .infinity)
                .overlay {
                    if let video = simulatedVideo ?? model.videoControl, model.phase == .streaming {
                        NativeVideoStateOverlay(video: video, beforeAction: { model.releaseInput(); model.acceptedLocalInteraction() })
                    }
                }
                .overlay {
                    if model.phase != .streaming {
                        VStack(spacing: 16) {
                            ProgressView().controlSize(.regular)
                            Text(phaseTitle).font(.system(size: 18, weight: .semibold))
                            Text(NativeCopy.status(model.status, reconnectMethod: model.reconnectMethod)).font(.system(size: 13)).foregroundStyle(.secondary)
                                .multilineTextAlignment(.center).frame(maxWidth: 380)
                        }.padding(28).frame(maxWidth: 460).nativePanel().padding(24).allowsHitTesting(false)
                    }
                }
                .overlay(alignment: .topTrailing) {
                    sessionStorageWarningControl.padding(.horizontal, 12)
                        .padding(.top, immersive && model.showFullscreenControls ? 164 : 12)
                }
                .overlay(alignment: .bottom) {
                    VStack(spacing: 10) {
                        if model.phase == .streaming, model.inputRecovery {
                            Label(NativeCopy.status(model.status), systemImage: "cursorarrow.click")
                                .font(.system(size: 13)).multilineTextAlignment(.center)
                                .frame(maxWidth: 620).padding(.horizontal, 16).padding(.vertical, 12)
                                .nativePanel().allowsHitTesting(false)
                        }
                    }.padding(18)
                }
            Divider().frame(height: immersive ? 0 : nil).clipped()
            keyboardBar
                .frame(height: immersive ? 0 : nil).clipped()
                .allowsHitTesting(!immersive).accessibilityHidden(immersive)
        }
        .ignoresSafeArea(immersive ? .container : [], edges: .all)
        .overlay(alignment: .top) {
            if immersive {
                VStack(spacing: 0) {
                    if model.showFullscreenControls {
                        VStack(spacing: 0) { sessionToolbar; Divider(); keyboardBar }
                            .nativePanel().padding(.horizontal, 16).padding(.top, 12)
                    }
                    Button {
                        windowState.toggleFullscreenControls(for: model)
                    } label: {
                        Label(model.showFullscreenControls ? "연결 제어 접기" : "연결 제어", systemImage: "slider.horizontal.3")
                            .font(.system(size: 12, weight: .medium)).padding(.horizontal, 14).padding(.vertical, 7)
                    }.buttonStyle(.plain).nativePanel().padding(.top, 5)
                        .help("연결 제어 보기/접기 · Control+Option+Command+K")
                }
            }
        }
        .overlay {
            if showingFiles {
                ZStack {
                    Color.black.opacity(0.18).onTapGesture { setFilesVisible(false) }
                    if let files = simulatedFiles ?? model.files {
                        NativeFilePanel(files: files, owner: filePromises, beforeAction: { model.releaseInput(); model.acceptedLocalInteraction() }, close: { setFilesVisible(false) })
                            .frame(maxWidth: 520, maxHeight: 540).padding(24)
                    } else {
                        VStack(alignment: .leading, spacing: 16) {
                            Label("파일 공유를 사용할 수 없어요", systemImage: "folder.badge.questionmark").font(.headline)
                            Text("Windows에서 파일·폴더 송수신과 공유 폴더를 확인한 뒤 다시 공유해주세요. 폴더를 준비하지 못했거나 파일 공유가 꺼져 있을 수 있어요. 두 앱 모두 최신 버전으로 업데이트해주세요.")
                                .font(.system(size: 13)).foregroundStyle(.secondary)
                            Button("닫기") { setFilesVisible(false) }
                        }.padding(24).frame(maxWidth: 440).nativePanel().padding(24)
                    }
                }
            }
        }
    }
    private var sessionToolbar: some View {
        HStack(spacing: 12) {
            NativeBrandMark(size: 28)
            VStack(alignment: .leading, spacing: 3) {
                Text("Windows 데스크톱").font(.system(size: 14, weight: .semibold))
                Text(activeTarget?.address ?? "이번 연결").font(.system(size: 11, design: .monospaced)).foregroundStyle(.secondary)
            }
            Spacer()
            if model.phase == .streaming {
                Text(verbatim: "\(Int(model.videoSize.width))×\(Int(model.videoSize.height))")
                    .font(.system(size: 11, design: .monospaced)).foregroundStyle(.secondary)
            }
            if model.phase == .streaming, let video = simulatedVideo ?? model.videoControl {
                NativeVideoConnectionChip(video: video)
            } else {
                NativeStatusChip(title: phaseTitle, symbol: model.phase == .streaming ? "display" : "clock", tint: model.phase == .streaming ? .blue : .secondary)
            }
            if let video = simulatedVideo ?? model.videoControl {
                NativeVideoControlsButton(video: video, quality: model.quality, idleMinutes: $model.idleVideoMinutes,
                    idleBackgroundOnly: $model.idleVideoBackgroundOnly, beforeAction: { model.releaseInput(); model.acceptedLocalInteraction() })
                    .disabled(model.phase != .streaming)
            } else if let quality = model.quality {
                Menu { NativeQualityActions(quality: quality) } label: { Label("화질", systemImage: "slider.horizontal.3") }
                    .help("이 연결에서는 해상도 변경과 영상 절전을 사용할 수 없어요. 두 앱의 버전과 Windows 미디어 지원을 확인하세요.")
            }
            Button {
                setFilesVisible(true)
                if let files = model.files, !files.isBusy { files.refresh() }
            } label: { Label("파일", systemImage: "folder") }.disabled(model.phase != .streaming)
            Button { model.releaseInput(); model.acceptedLocalInteraction(); windowState.toggleFullscreen() } label: {
                Label(immersive ? "전체 화면 나가기" : "전체 화면", systemImage: "arrow.up.left.and.arrow.down.right")
            }.labelStyle(.iconOnly).help(immersive ? "전체 화면 나가기" : "전체 화면")
                .disabled(!immersive && model.phase != .streaming)
            Button("연결 종료") { model.disconnect() }.buttonStyle(.bordered)
        }.padding(.horizontal, 20).padding(.vertical, 14).background(NativeStyle.surface)
    }
    private var keyboardBar: some View {
        HStack(spacing: 18) {
            Menu {
                Picker("키보드 입력", selection: $model.textMode) {
                    Text("Mac 입력기 · 기본").tag(true)
                    Text("물리 키보드 · 호환 모드").tag(false)
                }
                Text("한/영은 이 Mac의 Caps Lock 등 전환키를 사용해요.")
            } label: {
                Label(model.textMode ? "Mac 입력기 · Caps Lock 한/영" : "물리 키보드", systemImage: "keyboard")
            }.menuStyle(.borderlessButton).fixedSize()
                .onChange(of: model.textMode) { _, _ in model.releaseInput(); model.acceptedLocalInteraction() }
            Menu {
                NativeWorkToolsActions(macShortcuts: $model.macShortcuts, clipboard: model.clipboard, quality: model.quality, clipboardAction: { model.performClipboardGesture(paste: $0) }, qualityDisabled: model.videoControl?.blocksInput == true)
            } label: { Label("작업 도구", systemImage: "slider.horizontal.3") }.menuStyle(.borderlessButton).fixedSize()
                .onChange(of: model.macShortcuts) { _, _ in model.releaseInput(); model.acceptedLocalInteraction() }
            if let audio = simulatedAudio ?? model.audio {
                NativeAudioControls(audio: audio, beforeAction: { model.releaseInput(); model.acceptedLocalInteraction() })
            }
            Spacer()
            VStack(alignment: .trailing, spacing: 3) {
                Text(NativeCopy.status(model.status, reconnectMethod: model.reconnectMethod)).font(.system(size: 12)).foregroundStyle(.secondary)
                    .lineLimit(2).textSelection(.enabled)
                Text("화면 클릭으로 입력 · Control + 방향키로 Mac 공간 이동")
                    .font(.system(size: 11)).foregroundStyle(.secondary)
            }
        }.font(.system(size: 12)).padding(.horizontal, 20).padding(.vertical, 12).background(NativeStyle.surface)
    }
    private func setFilesVisible(_ value: Bool) {
        model.setFileUIInputSuspended(value)
        showingFiles = value
    }
    private func review() {
        guard !model.active, !model.isSystemSleeping else { return }
        guard !secret.isEmpty else { return }
        let draft = secret; secret = ""; enrollment.cancel()
        model.review(draft)
    }
}
