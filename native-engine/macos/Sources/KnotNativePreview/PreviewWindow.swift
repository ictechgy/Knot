// SPDX-License-Identifier: GPL-3.0-only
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
    @State private var addingNewPC = false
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
        _addingNewPC = State(initialValue: initialManualAddress || (enrollment?.selected != nil) || !(enrollment?.candidates.isEmpty ?? true))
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
    private var currentRemoteName: String {
        model.selectedTrustedDevice?.name ?? enrollment.selected?.name ?? activeTarget?.address ?? "Windows PC"
    }

    var body: some View {
        Group {
            if model.active { session }
            else {
                VStack(spacing: 0) {
                    stageTopBar
                    Divider()
                    ScrollView {
                        VStack(spacing: 18) {
                            if showingHelp {
                                NativeHelpPageView(
                                    versionText: model.diagnostics.buildIdentity.version ?? "빌드 정보 없음",
                                    onBack: { showingHelp = false }
                                )
                            } else {
                                connectionPage
                            }
                        }
                        .frame(maxWidth: 900)
                        .padding(.horizontal, 28).padding(.vertical, 24)
                        .frame(maxWidth: .infinity)
                    }
                }.background(NativeStyle.canvas)
            }
        }
        .frame(minWidth: 880, minHeight: 620)
        .background(NativeStyle.canvas)
        .background(NativeWindowProbe(state: windowState))
        .tint(NativeStyle.teal)
        .onChange(of: windowState.isFullscreen) { _, _ in
            model.showFullscreenControls = false; model.releaseInput()
        }
        .onAppear { windowState.bindSession(model, enrollment: enrollment); if showingFiles { model.setFileUIInputSuspended(true) } }
        .onDisappear { enrollment.cancel(); secret = "" }
        .onChange(of: enrollment.selectedID) { _, selected in codeFocused = selected != nil }
        .onChange(of: model.savedDeviceStorageMessage) { _, _ in storageWarningDismissed = false }
        .onChange(of: model.isSystemSleeping) { _, sleeping in if sleeping, enrollment.busy { enrollment.interrupt(.sleep) } }
        .onChange(of: model.active) { _, active in
            enrollment.cancel()
            if !active { activeTarget = nil; setFilesVisible(false); filePromises.reset() }
        }
    }

    private var showingNewTab: Bool {
        !showingHelp && (addingNewPC || model.savedDevices.isEmpty || enrollment.selected != nil || reviewedTarget != nil)
    }

    /// Option A translucent Liquid Glass topbar with floating pill navigation.
    private var stageTopBar: some View {
        HStack(spacing: 14) {
            HStack(spacing: 9) {
                NativeBrandMark(size: 26)
                Text("Knot").font(.system(size: 15.5, weight: .bold)).foregroundStyle(NativeStyle.ink)
            }
            Spacer()
            HStack(spacing: 3) {
                navPill("내 PC", selected: !showingHelp && !showingNewTab) {
                    showingHelp = false; addingNewPC = false; showingAlternatives = false
                }
                navPill("새 연결", selected: showingNewTab) {
                    showingHelp = false; addingNewPC = true
                }
                navPill("안내", selected: showingHelp) { showingHelp = true }
            }
            .padding(3).background(NativeStyle.subSurface, in: Capsule())
            .overlay { Capsule().strokeBorder(NativeStyle.border, lineWidth: 1) }
            Spacer()
            Button { showingOptions.toggle() } label: {
                Label("세부 설정", systemImage: "slider.horizontal.3")
            }.buttonStyle(NativeQuietButtonStyle(compact: true)).disabled(enrollment.busy)
        }.padding(.horizontal, 22).padding(.vertical, 11).background(.ultraThinMaterial)
    }

    private func navPill(_ title: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title).font(.system(size: 12, weight: .semibold)).foregroundStyle(selected ? NativeStyle.ink : Color.secondary)
                .padding(.horizontal, 13).padding(.vertical, 5)
                .background(selected ? NativeStyle.surface : Color.clear, in: Capsule())
                .shadow(color: selected ? Color.black.opacity(0.08) : .clear, radius: 2, x: 0, y: 1).contentShape(Capsule())
        }.buttonStyle(.plain)
    }

    private var connectionPage: some View {
        Group {
            savedDeviceStorageWarning
            if model.hasPendingReconnect {
                NativeRecoveryStageCard(
                    remoteName: currentRemoteName, address: model.selectedTrustedDevice?.address, title: phaseTitle,
                    detail: NativeCopy.status(model.status, reconnectMethod: model.reconnectMethod),
                    isReconnecting: true, nextRetryAt: model.nextReconnectAt,
                    onRetry: model.isSystemSleeping ? nil : { model.retryNow() },
                    onCancel: { enrollment.cancel(); model.disconnect() }
                )
            } else {
                Group {
                    if model.phase == .failed || model.status == "Choose a viewer label of 1–64 UTF-8 bytes without control characters." {
                        NativeFailurePanel(message: NativeCopy.status(model.status, reconnectMethod: model.reconnectMethod))
                    }
                    if let target = reviewedTarget {
                        NativeTargetReviewCard(target: target, onClear: { model.invitation = nil }, onConnect: { connectReviewedTarget(target) })
                    } else if let candidate = enrollment.selected {
                        NativeEnrollmentNumberCard(
                            enrollment: enrollment, candidate: candidate, rememberThisPC: $model.rememberThisPC, codeFocused: $codeFocused,
                            onChangePC: { codeFocused = false; enrollment.changePC() }, onConnect: connectNumber
                        )
                    } else if !model.savedDevices.isEmpty && !addingNewPC && !showingAlternatives {
                        NativeSavedDevicesCard(
                            devices: model.savedDevices, autoReconnect: model.autoReconnect,
                            onConnect: { id in guard !model.active, !model.isSystemSleeping else { return }; enrollment.cancel(); model.connectSaved(id) },
                            onForget: { model.forgetSaved($0) }, onAddNew: { addingNewPC = true }
                        )
                    } else {
                        NativeDiscoveryCard(
                            enrollment: enrollment, discoveryTitle: discoveryTitle, showBackToSaved: !model.savedDevices.isEmpty,
                            onBackToSaved: { addingNewPC = false; showingAlternatives = false },
                            onSelect: { candidate in
                                guard !model.active, !model.isSystemSleeping else { return }
                                model.prepareForNewTarget(); secret = ""; model.invitation = nil; activeTarget = nil
                                enrollment.select(candidate.id)
                            },
                            onFind: { findPC() }, onShowHelp: { showingHelp = true }
                        )
                        alternateMethods
                    }
                }.disabled(model.isAuthorizingSavedDeviceStorage)
            }
            if showingOptions { detailsDrawer }
        }
    }

    private var detailsDrawer: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("세부 설정").font(.system(size: 14, weight: .semibold))
            TextField("Windows에 표시할 Mac 이름", text: $model.viewerLabel).textFieldStyle(.roundedBorder)
                .accessibilityLabel("Windows에 표시할 Mac 이름")
            Toggle("끊기면 자동으로 다시 연결", isOn: $model.autoReconnect).font(.system(size: 13))
            Divider()
            NativeIdleVideoSettings(minutes: $model.idleVideoMinutes, backgroundOnly: $model.idleVideoBackgroundOnly,
                onInteraction: { model.acceptedLocalInteraction() })
            if let updates { NativeUpdatesView(updates: updates, beforeExit: { model.prepareForUpdate() }) }
            NativeConnectionDiagnosticsView(diagnostics: model.diagnostics)
            Text(model.diagnostics.buildIdentity.displayText)
                .font(.system(size: 11, design: .monospaced)).foregroundStyle(.secondary).textSelection(.enabled)
        }.padding(20).nativePanel()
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
                    Label(model.isAuthorizingSavedDeviceStorage ? "키체인 확인 중…" : "저장 확인 필요",
                          systemImage: "exclamationmark.triangle")
                }.buttonStyle(.plain)
                    .popover(isPresented: $showingStorageWarning) {
                        savedDeviceStorageWarning.frame(width: 420).padding(12)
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
            VStack(alignment: .leading, spacing: 14) {
                HStack {
                    TextField("PC 주소 (예: 192.168.0.10)", text: $enrollment.manualAddress)
                        .textFieldStyle(.roundedBorder).accessibilityLabel("Windows의 LAN 또는 Tailscale IPv4 주소")
                        .onSubmit { findPC(manual: true) }
                    Button("주소로 찾기") { findPC(manual: true) }.buttonStyle(NativeQuietButtonStyle(compact: true)).disabled(enrollment.busy)
                }
                Divider()
                DisclosureGroup(isExpanded: $showingLegacy) {
                    NativeInvitationInputCard(secret: $secret, onReview: review).padding(.top, 10)
                } label: { Label("긴 연결 코드 · 호환 모드", systemImage: "link").font(.system(size: 12.5)) }
            }.padding(.top, 12)
        } label: { Label("주소로 찾기 · 다른 방법", systemImage: "network").font(.system(size: 13)) }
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
        codeFocused = false; secret = ""; model.invitation = nil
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
            model.status = "Choose a viewer label of 1–64 UTF-8 bytes without control characters."; showingOptions = true; return
        }
        enrollment.cancel(); secret = ""; activeTarget = target; model.connect()
    }

    private var immersive: Bool { simulatedFullscreen ?? windowState.isFullscreen }
    private var session: some View {
        VStack(spacing: 0) {
            sessionToolbar
                .frame(height: immersive ? 0 : nil).clipped()
                .allowsHitTesting(!immersive).accessibilityHidden(immersive)
            Divider().frame(height: immersive ? 0 : nil).clipped()
            // Stable sibling identity across active phases and fullscreen transitions.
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
                ZStack {
                    NativeStyle.canvas.opacity(0.96)
                    NativeRecoveryStageCard(
                        remoteName: currentRemoteName, address: model.selectedTrustedDevice?.address ?? activeTarget?.address,
                        title: phaseTitle, detail: NativeCopy.status(model.status, reconnectMethod: model.reconnectMethod),
                        isReconnecting: false, nextRetryAt: nil
                    )
                }.allowsHitTesting(false)
            }
                }
                .overlay(alignment: .topTrailing) {
                    sessionStorageWarningControl.padding(.horizontal, 12)
                        .padding(.top, immersive && model.showFullscreenControls ? 140 : 12)
                }
                .overlay(alignment: .bottom) {
                    if model.phase == .streaming, model.inputRecovery {
                        Label("화면을 클릭하면 다시 입력돼요", systemImage: "cursorarrow.click")
                            .font(.system(size: 13)).padding(.horizontal, 16).padding(.vertical, 10)
                            .nativePanel().padding(18).allowsHitTesting(false)
                    }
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
                    Button { windowState.toggleFullscreenControls(for: model) } label: {
                        Label(model.showFullscreenControls ? "제어 접기" : "연결 제어", systemImage: "slider.horizontal.3")
                            .font(.system(size: 12, weight: .medium)).padding(.horizontal, 14).padding(.vertical, 7)
                    }.buttonStyle(.plain).nativePanel().padding(.top, 5)
                        .help("연결 제어 보기/접기 · Control+Option+Command+K")
                }
            }
        }
        .overlay {
            if showingFiles {
                ZStack {
                    Color.black.opacity(0.22).onTapGesture { setFilesVisible(false) }
                    if let files = simulatedFiles ?? model.files {
                        NativeFilePanel(files: files, owner: filePromises, beforeAction: { model.releaseInput(); model.acceptedLocalInteraction() }, close: { setFilesVisible(false) })
                            .frame(maxWidth: 520, maxHeight: 540).padding(24)
                    } else {
                        VStack(alignment: .leading, spacing: 14) {
                            Label("파일 주고받기가 꺼져 있어요", systemImage: "folder.badge.questionmark").font(.headline)
                            Text("Windows에서 공유를 멈추고 파일 주고받기를 켠 뒤 다시 시작하세요.")
                                .font(.system(size: 13)).foregroundStyle(.secondary)
                            Button("닫기") { setFilesVisible(false) }.buttonStyle(NativeQuietButtonStyle())
                        }.padding(24).frame(maxWidth: 420).nativePanel().padding(24)
                    }
                }
            }
        }
    }

    private var sessionToolbar: some View {
        HStack(spacing: 12) {
            NativeBrandMark(size: 24)
            HStack(spacing: 8) {
                Circle().fill(model.phase == .streaming ? NativeStyle.teal : Color.orange).frame(width: 8, height: 8)
                Text(verbatim: currentRemoteName).font(.system(size: 14, weight: .semibold)).lineLimit(1)
            }
            Spacer()
            if model.phase == .streaming, let video = simulatedVideo ?? model.videoControl {
                NativeVideoConnectionChip(video: video)
            } else {
                NativeStatusChip(title: phaseTitle, symbol: model.phase == .streaming ? "display" : "clock", tint: model.phase == .streaming ? NativeStyle.teal : .secondary)
            }
            if let video = simulatedVideo ?? model.videoControl {
                NativeVideoControlsButton(video: video, quality: model.quality, idleMinutes: $model.idleVideoMinutes,
                    idleBackgroundOnly: $model.idleVideoBackgroundOnly, beforeAction: { model.releaseInput(); model.acceptedLocalInteraction() })
                    .disabled(model.phase != .streaming)
            } else if let quality = model.quality {
                Menu { NativeQualityActions(quality: quality) } label: { Label("화질", systemImage: "slider.horizontal.3") }
                    .help("이 PC에서는 화질을 바꿀 수 없어요.")
            }
            Button {
                setFilesVisible(true)
                if let files = model.files, !files.isBusy { files.refresh() }
            } label: { Label("파일", systemImage: "folder") }.disabled(model.phase != .streaming)
            Button { model.releaseInput(); model.acceptedLocalInteraction(); windowState.toggleFullscreen() } label: {
                Label(immersive ? "전체 화면 나가기" : "전체 화면", systemImage: "arrow.up.left.and.arrow.down.right")
            }.labelStyle(.iconOnly).help(immersive ? "전체 화면 나가기" : "전체 화면")
                .disabled(!immersive && model.phase != .streaming)
            Button("연결 종료") { model.disconnect() }.buttonStyle(NativeQuietButtonStyle(compact: true))
        }.padding(.horizontal, 18).padding(.vertical, 10).background(.ultraThinMaterial)
    }

    private var keyboardBar: some View {
        HStack(spacing: 16) {
            Menu {
                Picker("키보드 입력", selection: $model.textMode) {
                    Text("Mac 입력기 · 기본").tag(true)
                    Text("물리 키보드 · 호환 모드").tag(false)
                }
            } label: {
                Label(model.textMode ? "Mac 입력기" : "물리 키보드", systemImage: "keyboard")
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
            if model.displayBehind || model.phase != .streaming {
                Text(NativeCopy.status(model.status, reconnectMethod: model.reconnectMethod))
                    .font(.system(size: 11.5)).foregroundStyle(.secondary).lineLimit(1)
            }
        }.font(.system(size: 12)).padding(.horizontal, 18).padding(.vertical, 8).background(NativeStyle.surface)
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
