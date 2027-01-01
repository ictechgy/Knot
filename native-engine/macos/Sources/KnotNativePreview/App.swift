// SPDX-License-Identifier: GPL-3.0-only
import SwiftUI
import AppKit
import Combine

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
            NativeMainContent(model: model, windowState: windowState, preferences: preferences, quick: quick, updates: updates, power: power, videoIdle: videoIdle, lifecycle: lifecycle)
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
                }
            }
        MenuBarExtra("Knot", systemImage: model.phase == .streaming ? "display.and.arrow.down" : "display") {
            NativeCommandHubPopover(model: model, windowState: windowState, quick: quick, updates: updates)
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
    var body: some View {
        PreviewWindow(model: model, windowState: windowState, updates: updates)
            .onAppear {
                lifecycle.bind(model: model, quick: quick, updates: updates)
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
    func bind(model: SessionModel, quick: NativeQuickActivation, updates: NativeUpdateModel) {
        guard termination == nil else { return }
        termination = NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification).sink { [weak model, weak quick, weak updates] _ in
            MainActor.assumeIsolated { model?.disconnect(); updates?.stop(); quick?.stop() }
        }
    }
}
