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
            .defaultSize(width: 1120, height: 740)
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
            NativeMenuHubPopover(model: model, windowState: windowState, quick: quick, updates: updates)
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

/// Concept C top-right Menu Bar Quick Hub: 1-click reconnect, live status, and window toggle.
private struct NativeMenuHubPopover: View {
    @Environment(\.openWindow) private var openWindow
    @ObservedObject var model: SessionModel
    @ObservedObject var windowState: NativeWindowState
    @ObservedObject var quick: NativeQuickActivation
    @ObservedObject var updates: NativeUpdateModel

    private var activeName: String {
        model.selectedTrustedDevice?.name ?? (model.active ? "Windows PC" : "연결된 PC 없음")
    }
    private var statusColor: Color {
        if model.phase == .streaming { return NativeStyle.teal }
        if model.hasPendingReconnect || model.active { return .orange }
        return .secondary
    }
    private var statusText: String {
        if model.phase == .streaming { return "연결됨" }
        if model.hasPendingReconnect { return "다시 연결 중" }
        if model.active { return "연결 확인 중" }
        return "대기 중"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                NativeBrandMark(size: 26)
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: activeName).font(.system(size: 13.5, weight: .semibold)).lineLimit(1)
                    HStack(spacing: 5) {
                        Circle().fill(statusColor).frame(width: 7, height: 7)
                        Text(statusText).font(.system(size: 11.5)).foregroundStyle(.secondary)
                    }
                }
                Spacer()
                Button("열기") { openWindow(id: "main"); windowState.activate() }
                    .buttonStyle(NativeQuietButtonStyle())
            }

            if model.active || model.hasPendingReconnect {
                HStack(spacing: 8) {
                    if model.hasPendingReconnect && !model.active {
                        Button("지금 다시 시도") {
                            openWindow(id: "main"); windowState.activate()
                            model.retryNow()
                        }.buttonStyle(NativePrimaryButtonStyle()).frame(maxWidth: .infinity)
                    } else {
                        Button("화면 보기 · ⌃⌥⌘B") {
                            openWindow(id: "main"); windowState.activate()
                        }.buttonStyle(NativePrimaryButtonStyle()).frame(maxWidth: .infinity)
                    }
                    Button("종료") { model.disconnect() }
                        .buttonStyle(NativeQuietButtonStyle())
                }
            } else if !model.savedDevices.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Text("저장한 PC").font(.system(size: 11, weight: .medium)).foregroundStyle(.secondary)
                    ForEach(model.savedDevices) { device in
                        Button {
                            openWindow(id: "main"); windowState.activate()
                            model.connectSaved(device.id)
                        } label: {
                            HStack(spacing: 10) {
                                Image(systemName: "desktopcomputer").font(.system(size: 14)).foregroundStyle(NativeStyle.teal)
                                Text(verbatim: device.name).font(.system(size: 13, weight: .medium)).lineLimit(1)
                                Spacer()
                                Text("연결").font(.system(size: 11.5, weight: .semibold)).foregroundStyle(NativeStyle.teal)
                            }
                            .padding(.horizontal, 10).padding(.vertical, 8)
                            .background(NativeStyle.canvas, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                            .contentShape(Rectangle())
                        }.buttonStyle(.plain)
                    }
                }
            } else {
                Button {
                    openWindow(id: "main"); windowState.activate()
                } label: {
                    Text("Windows PC 연결하기").frame(maxWidth: .infinity)
                }.buttonStyle(NativePrimaryButtonStyle())
            }

            if !quick.shortcutAvailable {
                Text("빠른 전환 단축키를 등록하지 못했어요").font(.system(size: 11)).foregroundStyle(.secondary)
            }
            Divider()
            HStack {
                if updates.available {
                    Button("업데이트") { updates.install { model.prepareForUpdate() } }.buttonStyle(.link).font(.system(size: 12))
                } else {
                    Button("업데이트 확인") { updates.check() }
                        .buttonStyle(.plain).font(.system(size: 12)).foregroundStyle(.secondary)
                        .disabled(updates.checking || !updates.configured)
                }
                Spacer()
                Button("Knot 종료") { model.disconnect(); updates.stop(); quick.stop(); NSApp.terminate(nil) }
                    .buttonStyle(.plain).font(.system(size: 12)).foregroundStyle(.secondary)
            }
        }
        .padding(16)
        .frame(width: 288)
        .background(NativeStyle.surface)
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
