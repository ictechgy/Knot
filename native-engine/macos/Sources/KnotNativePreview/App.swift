// SPDX-License-Identifier: GPL-3.0-only
import SwiftUI
import AppKit
import Combine
import KnotNativeHost

#if !arch(arm64)
#error("Knot Native Preview requires Apple Silicon.")
#endif

@main
struct KnotNativePreviewApp: App {
    @StateObject private var model: SessionModel
    @StateObject private var windowState = NativeWindowState()
    @StateObject private var preferences = NativePreferences()
    @StateObject private var quick = NativeQuickActivation()
    @StateObject private var updates = NativeUpdateModel()
    @StateObject private var power = NativePowerMonitor()
    @StateObject private var videoIdle = NativeVideoIdleMonitor()
    @StateObject private var lifecycle = NativeApplicationLifecycle()
    @StateObject private var hostModel = MacHostModel()
    init() {
        NativeUpdateHandoff.runIfRequested()
        _model = StateObject(wrappedValue: Self.makeSessionModel())
    }
    @MainActor private static func makeSessionModel() -> SessionModel {
        SessionModel(makeAudioSession: { try NativeAudioSession(invitation: $0) },
                     makeConnectionActivity: { NativeConnectionActivity() },
                     reloadSavedDevicesForNumber: { try NativeDeviceKeychain.load() },
                     authorizeDeviceStorage: { try await NativeDeviceKeychain.authorizeLoad() },
                     prepareDeviceStorage: { try NativeDeviceKeychain.prepare() })
    }
    var body: some Scene {
        Window("Knot", id: "main") {
            NativeMainContent(model: model, windowState: windowState, preferences: preferences, quick: quick, updates: updates, power: power, videoIdle: videoIdle, lifecycle: lifecycle, hostModel: hostModel)
        }
            .defaultSize(width: 1080, height: 700)
            .commands {
                CommandGroup(replacing: .newItem) {}
                CommandMenu("연결") {
                    Button("연결 제어 보기/접기") {
                        windowState.toggleFullscreenControls(for: model)
                    }.keyboardShortcut("k", modifiers: [.control, .option, .command])
                        .disabled(!windowState.canToggleFullscreenControls(for: model))
                    Button("연결 종료") { model.disconnect() }
                        .keyboardShortcut("d", modifiers: [.control, .option, .command]).disabled(!model.active && !model.hasPendingReconnect)
                    Divider()
                    MacHostOpenButton()
                }
            }
        Window("이 Mac 공유", id: MacHostOpenButton.windowID) {
            MacHostShareView(model: hostModel)
                .onAppear { power.bind(host: hostModel, lockCenter: DistributedNotificationCenter.default()) }
        }
            .windowResizability(.contentSize)
            .defaultLaunchBehavior(.suppressed)
            .restorationBehavior(.disabled)
        MenuBarExtra("Knot", systemImage: model.phase == .streaming ? "display.and.arrow.down" : "display") {
            NativeCommandHubPopover(model: model, windowState: windowState, quick: quick, updates: updates, hostModel: hostModel)
        }
        .menuBarExtraStyle(.window)
    }
}

private struct NativeMainContent: View {
    @Environment(\.openWindow) private var openWindow
    @ObservedObject var model: SessionModel
    @ObservedObject var windowState: NativeWindowState
    @ObservedObject var preferences: NativePreferences
    @ObservedObject var quick: NativeQuickActivation
    @ObservedObject var updates: NativeUpdateModel
    @ObservedObject var power: NativePowerMonitor
    @ObservedObject var videoIdle: NativeVideoIdleMonitor
    @ObservedObject var lifecycle: NativeApplicationLifecycle
    let hostModel: MacHostModel
    var body: some View {
        PreviewWindow(model: model, windowState: windowState, updates: updates)
            .onAppear {
                lifecycle.bind(model: model, quick: quick, updates: updates, hostModel: hostModel)
                power.bind(model, notificationCenter: NSWorkspace.shared.notificationCenter)
                videoIdle.bind(model, notificationCenter: NotificationCenter.default, initiallyActive: NSApp.isActive)
                preferences.bind(model)
                model.refreshSavedDevices(); model.resumeAfterUpdateIfRequested()
                windowState.onFullscreenChanged = { preferences.preferFullscreen = $0 }
                quick.register { openWindow(id: "main"); windowState.activate() }
                updates.startAutomaticChecks()
            }
            .onChange(of: model.phase) { _, phase in
                if phase == .streaming { windowState.restoreFullscreen(preferences.preferFullscreen); preferences.restoreQuality(model) }
            }
    }
}

/// Option C — Command Hub Menu Bar Popover (Raycast × macOS Control Center).
private struct NativeCommandHubPopover: View {
    @Environment(\.openWindow) private var openWindow
    @ObservedObject var model: SessionModel
    @ObservedObject var windowState: NativeWindowState
    @ObservedObject var quick: NativeQuickActivation
    @ObservedObject var updates: NativeUpdateModel
    @ObservedObject var hostModel: MacHostModel
    @State private var query = ""

    private var filteredDevices: [SavedNativeDevice] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return model.savedDevices }
        return model.savedDevices.filter {
            $0.name.localizedCaseInsensitiveContains(trimmed) || $0.address.contains(trimmed)
        }
    }
    private var activeName: String {
        model.selectedTrustedDevice?.name ?? (model.active ? "Windows PC" : "Knot")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            // Raycast-style compact search / quick-switch bar
            HStack(spacing: 9) {
                NativeBrandMark(size: 22)
                TextField("연결할 PC 검색…", text: $query)
                    .textFieldStyle(.plain)
                    .font(.system(size: 13))
                Text("⌃⌥⌘B")
                    .font(.system(size: 10.5, design: .monospaced))
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 11).padding(.vertical, 9)
            .background(NativeStyle.subSurface, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay { RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(NativeStyle.border, lineWidth: 1) }

            // Active / Reconnecting strip OR miniature thumbnail PC rows
            if model.active || model.hasPendingReconnect {
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 10) {
                        Circle()
                            .fill(model.phase == .streaming ? NativeStyle.teal : Color.orange)
                            .frame(width: 8, height: 8)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(verbatim: activeName).font(.system(size: 13.5, weight: .bold)).lineLimit(1)
                            Text(model.phase == .streaming ? "연결됨" : model.hasPendingReconnect ? "잠자기 복귀 · 자동 재연결 중" : "연결 확인 중")
                                .font(.system(size: 11.5)).foregroundStyle(.secondary)
                        }
                        Spacer()
                    }
                    HStack(spacing: 8) {
                        if model.hasPendingReconnect && !model.active {
                            Button("지금 다시 시도") {
                                openWindow(id: "main"); windowState.activate(); model.retryNow()
                            }.buttonStyle(NativePrimaryButtonStyle(compact: true)).frame(maxWidth: .infinity)
                        } else {
                            Button("화면 열기") {
                                openWindow(id: "main"); windowState.activate()
                            }.buttonStyle(NativePrimaryButtonStyle(compact: true)).frame(maxWidth: .infinity)
                        }
                        Button("종료") { model.disconnect() }
                            .buttonStyle(NativeQuietButtonStyle(compact: true))
                    }
                }
                .padding(12)
                .background(NativeStyle.subSurface, in: RoundedRectangle(cornerRadius: 11, style: .continuous))
            } else if !filteredDevices.isEmpty {
                VStack(spacing: 7) {
                    ForEach(Array(filteredDevices.prefix(4).enumerated()), id: \.element.id) { idx, device in
                        Button {
                            openWindow(id: "main"); windowState.activate()
                            model.connectSaved(device.id)
                        } label: {
                            HStack(spacing: 10) {
                                NativeScreenThumbView(
                                    style: idx % 2 == 0 ? .sapphire : .studioTeal,
                                    badgeText: nil, badgeDot: NativeStyle.teal, compact: true
                                ).frame(width: 52)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(verbatim: device.name).font(.system(size: 13, weight: .semibold)).foregroundStyle(NativeStyle.ink).lineLimit(1)
                                    Text(verbatim: device.address).font(.system(size: 11, design: .monospaced)).foregroundStyle(.secondary)
                                }
                                Spacer()
                                Text("연결 ↵").font(.system(size: 11.5, weight: .semibold)).foregroundStyle(NativeStyle.teal)
                            }
                            .padding(8)
                            .background(NativeStyle.subSurface, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                            .overlay { RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(NativeStyle.border, lineWidth: 1) }
                            .contentShape(Rectangle())
                        }.buttonStyle(.plain)
                    }
                }
            }

            // Control Center 2-column tactile bento tiles
            HStack(spacing: 8) {
                NativeControlTile(
                    title: "자동 복구",
                    subtitle: model.autoReconnect ? "잠자기 후 재연결" : "꺼짐",
                    symbol: "arrow.clockwise.circle",
                    isOn: model.autoReconnect
                ) { model.autoReconnect.toggle() }

                NativeControlTile(
                    title: "새 PC 연결",
                    subtitle: "주변 검색 · 번호",
                    symbol: "plus.circle",
                    isOn: false
                ) { openWindow(id: "main"); windowState.activate() }
            }

            if !quick.shortcutAvailable {
                Text("빠른 전환 단축키를 등록하지 못했어요").font(.system(size: 11)).foregroundStyle(.secondary)
            }
            MacHostOpenButton(title: hostModel.phase == .approval ? "이 Mac 공유 · 연결 요청이 있어요" : hostModel.isSharing ? "이 Mac 공유 중…" : "이 Mac 공유…")
                .buttonStyle(.plain).font(.system(size: 12, weight: .medium))
                .foregroundStyle(hostModel.isSharing ? NativeStyle.teal : NativeStyle.ink)
            Divider()
            HStack {
                Button("창 열기") { openWindow(id: "main"); windowState.activate() }
                    .buttonStyle(.plain).font(.system(size: 11.5, weight: .medium)).foregroundStyle(.secondary)
                Spacer()
                if updates.available {
                    Button("업데이트") { updates.install { model.prepareForUpdate() } }.buttonStyle(.link).font(.system(size: 11.5))
                } else {
                    Button("업데이트 확인") { updates.check() }
                        .buttonStyle(.plain).font(.system(size: 11.5)).foregroundStyle(.secondary)
                        .disabled(updates.checking || !updates.configured)
                }
                Text("·").foregroundStyle(.tertiary)
                Button("종료") { model.disconnect(); updates.stop(); quick.stop(); NSApp.terminate(nil) }
                    .buttonStyle(.plain).font(.system(size: 11.5)).foregroundStyle(.secondary)
            }
        }
        .padding(14)
        .frame(width: 344)
        .background(.ultraThinMaterial)
    }
}

/// App-scoped ownership survives closing the main window. Installation hands
/// its committed stage to the helper; stop only reclaims inactive parent work.
@MainActor
private final class NativeApplicationLifecycle: ObservableObject {
    private var termination: AnyCancellable?
    func bind(model: SessionModel, quick: NativeQuickActivation, updates: NativeUpdateModel, hostModel: MacHostModel) {
        guard termination == nil else { return }
        termination = NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification).sink { [weak model, weak quick, weak updates, weak hostModel] _ in
            MainActor.assumeIsolated { hostModel?.stopSharing(); model?.disconnect(); updates?.stop(); quick?.stop() }
        }
    }
}

private struct MacHostOpenButton: View {
    static let windowID = "mac-host"
    @Environment(\.openWindow) private var openWindow
    var title = "이 Mac 공유…"
    var body: some View {
        Button(title) { openWindow(id: Self.windowID); NSApp.activate() }
    }
}

/// The host side in one compact window: what a viewer needs to get in, who is in,
/// and one button that ends it.
struct MacHostShareView: View {
    @ObservedObject var model: MacHostModel

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 10) {
                NativeBrandMark(size: 26)
                Text("이 Mac 공유").font(.system(size: 17, weight: .bold)).foregroundStyle(NativeStyle.ink)
                Spacer()
                NativeStatusChip(title: status.title, symbol: status.symbol, tint: status.tint)
            }
            if let request = model.approvalRequest { approval(request) } else if model.isSharing { plaque }
            if model.isSharing { details }
            else {
                Text("같은 네트워크의 다른 Mac에서 이 Mac의 화면을 보고 조작할 수 있어요. 처음 연결할 때는 번호를 입력하고, 여기에서 허용해야 해요.")
                    .font(.system(size: 12.5)).foregroundStyle(.secondary).lineSpacing(3)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let message {
                Label(message, systemImage: "exclamationmark.circle").font(.system(size: 12))
                    .foregroundStyle(NativeStyle.teal).fixedSize(horizontal: false, vertical: true)
            }
            if model.isSharing {
                Button("공유 중지") { model.stopSharing() }.buttonStyle(NativeQuietButtonStyle())
            } else {
                Button("공유 시작") { model.startSharing() }.buttonStyle(NativePrimaryButtonStyle())
            }
        }
        .padding(20)
        .frame(width: 380, alignment: .leading)
        .background(NativeStyle.canvas)
    }

    private func approval(_ request: MacHostServer.ApprovalRequest) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("‘\(Text(verbatim: request.viewerName))’에서 연결하려고 해요")
                .font(.system(size: 13.5, weight: .semibold)).foregroundStyle(NativeStyle.ink)
            Text("허용하면 이 Mac의 화면을 보고 키보드와 마우스를 쓸 수 있어요. \(Text(verbatim: request.address))")
                .font(.system(size: 12)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 8) {
                Button("허용") { model.approve() }.buttonStyle(NativePrimaryButtonStyle(compact: true))
                Button("거절") { model.decline() }.buttonStyle(NativeQuietButtonStyle(compact: true))
            }
        }
        .padding(14).frame(maxWidth: .infinity, alignment: .leading)
        .background(NativeStyle.teal.opacity(0.10), in: RoundedRectangle(cornerRadius: NativeStyle.radius, style: .continuous))
        .overlay { RoundedRectangle(cornerRadius: NativeStyle.radius, style: .continuous).strokeBorder(NativeStyle.teal.opacity(0.45), lineWidth: 1) }
    }

    private var plaque: some View {
        VStack(spacing: 8) {
            if let name = model.viewerName {
                Text(verbatim: name).font(.system(size: 18, weight: .bold)).foregroundStyle(NativeStyle.ink).lineLimit(1)
                Text(model.phase == .streaming ? "이 Mac의 화면을 보고 있어요." : "연결을 준비하고 있어요.")
                    .font(.system(size: 11.5)).foregroundStyle(.secondary)
            } else if let code = model.pairingCode {
                Text(verbatim: code.prefix(4) + " " + code.suffix(4))
                    .font(.system(size: 36, weight: .bold, design: .monospaced)).foregroundStyle(NativeStyle.ink)
                    .accessibilityLabel(Text(verbatim: code.map(String.init).joined(separator: " ")))
                Text("연결할 Mac에 입력하세요. 2분 동안 한 번만 쓸 수 있어요.").font(.system(size: 11.5)).foregroundStyle(.secondary)
            } else if model.canMakeNumber {
                Text("등록한 기기는 번호 없이 연결할 수 있어요.").font(.system(size: 12)).foregroundStyle(.secondary)
                Button("새 연결 번호") { model.makeNumber() }.buttonStyle(NativeQuietButtonStyle(compact: true))
            } else { ProgressView().controlSize(.small) }
        }
        .frame(maxWidth: .infinity, minHeight: 76).padding(14).nativePanel()
    }

    private var details: some View {
        VStack(spacing: 6) {
            row("주소", model.addresses.prefix(2).joined(separator: " · "))
            row("인증서", model.fingerprint ?? "확인 중")
            row("등록한 기기", "\(model.registeredCount)대")
        }
    }
    private func row(_ title: String, _ value: String) -> some View {
        HStack {
            Text(title).foregroundStyle(.secondary)
            Spacer()
            Text(verbatim: value).font(.system(size: 12, design: .monospaced)).foregroundStyle(NativeStyle.ink).textSelection(.enabled)
        }.font(.system(size: 12))
    }

    private var status: (title: String, symbol: String, tint: Color) {
        if model.isSharing, model.isScreenLocked { return ("잠겨 있어요", "lock", .secondary) }
        return switch model.phase {
        case .idle: ("꺼짐", "circle", .secondary)
        case .starting: ("시작하는 중", "circle.dotted", .secondary)
        case .waiting: ("연결 대기", "circle.fill", NativeStyle.teal)
        case .approval: ("연결 요청", "person.crop.circle.badge.questionmark", NativeStyle.teal)
        case .preparing: ("준비 중", "circle.dotted", NativeStyle.teal)
        case .streaming: ("공유 중", "circle.fill", NativeStyle.teal)
        case .failed: ("확인 필요", "exclamationmark.circle", NativeStyle.teal)
        }
    }

    private var message: String? {
        guard case .failed(let failure) = model.phase else { return model.notice }
        return switch failure {
        case .permissions(let current):
            "시스템 설정 > 개인정보 보호 및 보안에서 \(!current.screenRecording && !current.accessibility ? "‘화면 기록’과 ‘손쉬운 사용’" : current.screenRecording ? "‘손쉬운 사용’" : "‘화면 기록’")을 허용한 뒤 Knot을 다시 열어 주세요."
        case .network: "공유할 수 있는 네트워크가 없어요. Wi-Fi나 이더넷 연결을 확인해 주세요."
        case .keychain: "키체인에서 공유 정보를 읽거나 저장하지 못했어요. 키체인 접근을 허용한 뒤 다시 시도해 주세요."
        case .certificate: "macOS가 이 Mac의 공유 인증서를 확인하지 못했어요. 날짜와 시간 설정을 확인해 주세요."
        case .start: "공유를 시작하지 못했어요. 다른 Knot에서 공유 중인지 확인한 뒤 다시 시도해 주세요."
        case .stopped: "네트워크 문제로 공유가 멈췄어요. 다시 시작해 주세요."
        }
    }
}
