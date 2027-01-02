// SPDX-License-Identifier: GPL-3.0-only
import KnotNativeCore
import SwiftUI
import UIKit

@main
struct KnotIOSApp: App {
    @StateObject private var model = IOSViewerModel(viewerName: UIDevice.current.name)
    var body: some Scene { WindowGroup { KnotIOSRootView(model: model) } }
}

/// The Calm Studio palette of the Mac app.
enum IOSStyle {
    static let canvas = dynamic(light: 0xF4F5F7, dark: 0x0F1013)
    static let surface = dynamic(light: 0xFFFFFF, dark: 0x181A1F)
    static let ink = dynamic(light: 0x111318, dark: 0xF4F5F7)
    /// Text and symbols. The dark variant keeps small text readable on graphite.
    static let accent = dynamic(light: 0xD2300C, dark: 0xFF6A3D)
    /// Fills behind white text.
    static let vermilion = Color(uiColor: color(0xD2300C)), graphite = Color(uiColor: color(0x0F1013))

    private static func dynamic(light: UInt32, dark: UInt32) -> Color {
        Color(uiColor: UIColor { color($0.userInterfaceStyle == .dark ? dark : light) })
    }
    private static func color(_ hex: UInt32) -> UIColor {
        UIColor(red: CGFloat(hex >> 16 & 255) / 255, green: CGFloat(hex >> 8 & 255) / 255, blue: CGFloat(hex & 255) / 255, alpha: 1)
    }
}

struct KnotIOSRootView: View {
    @ObservedObject var model: IOSViewerModel
    @Environment(\.scenePhase) private var scenePhase
    @State private var showsConnect = false

    var body: some View {
        Group {
            switch model.phase {
            case .preparing, .streaming: IOSStreamingView(model: model)
            case .connecting, .approval, .reconnecting: IOSWaitingView(model: model)
            case .idle, .failed: IOSStageGallery(model: model, showsConnect: $showsConnect)
            }
        }
        .tint(IOSStyle.accent)
        .sheet(isPresented: $showsConnect) { IOSConnectSheet(model: model) }
        .task { model.loadSavedHosts() }
        .onChange(of: scenePhase, initial: true) { _, next in
            switch next {
            case .active: model.handleScenePhase(.active)
            case .inactive: model.handleScenePhase(.inactive)
            case .background: model.handleScenePhase(.background)
            @unknown default: model.handleScenePhase(.inactive)
            }
        }
    }
}

// MARK: Choosing a computer

struct IOSStageGallery: View {
    @ObservedObject var model: IOSViewerModel
    @Binding var showsConnect: Bool
    @State private var removing: IOSSavedHost?

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    if !model.status.isEmpty {
                        Label(model.status, systemImage: "exclamationmark.triangle.fill")
                            .font(.subheadline).foregroundStyle(IOSStyle.ink)
                            .frame(maxWidth: .infinity, alignment: .leading).padding(16)
                            .background(IOSStyle.accent.opacity(0.12), in: .rect(cornerRadius: 14, style: .continuous))
                    }
                    if model.savedHosts.isEmpty { empty } else {
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 260), spacing: 16)], spacing: 16) {
                            ForEach(model.savedHosts) { host in card(host) }
                        }
                        Toggle("연결이 끊기면 자동으로 다시 연결", isOn: $model.autoReconnect).font(.subheadline)
                    }
                }
                .frame(maxWidth: 960).padding(20).frame(maxWidth: .infinity)
            }
            .background(IOSStyle.canvas)
            .navigationTitle("내 컴퓨터")
            .toolbar { Button("새 연결", systemImage: "plus") { showsConnect = true } }
            .confirmationDialog("등록 해제", isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }), presenting: removing) { host in
                Button("등록 해제", role: .destructive) { model.forget(host.id) }
            } message: { Text("‘\($0.name)’에 다시 연결하려면 새로 등록해야 해요.") }
        }
    }

    private var empty: some View {
        VStack(spacing: 14) {
            Image(systemName: "display").font(.system(size: 44, weight: .light)).foregroundStyle(IOSStyle.accent)
            Text("저장된 컴퓨터가 없어요").font(.title3.weight(.semibold))
            Text("Windows PC의 Knot에서 만든 연결 코드를 붙여 넣으면 화면을 보고 조작할 수 있어요.\n8자리 번호로 등록하는 기능은 아직 준비 중이에요.")
                .font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.center)
            Button("연결 코드 입력") { showsConnect = true }.buttonStyle(IOSPrimaryButtonStyle())
        }
        .foregroundStyle(IOSStyle.ink).padding(28).frame(maxWidth: .infinity, minHeight: 320)
        .background(IOSStyle.surface, in: .rect(cornerRadius: 20, style: .continuous))
    }

    private func card(_ host: IOSSavedHost) -> some View {
        Button { model.connectSaved(host.id) } label: {
            VStack(alignment: .leading, spacing: 12) {
                Image(systemName: "display").font(.system(size: 34, weight: .light)).foregroundStyle(.white)
                    .frame(maxWidth: .infinity, minHeight: 116).background(IOSStyle.graphite, in: .rect(cornerRadius: 12, style: .continuous))
                VStack(alignment: .leading, spacing: 2) {
                    Text(host.name).font(.headline).foregroundStyle(IOSStyle.ink).lineLimit(1)
                    Text(host.address).font(.footnote.monospacedDigit()).foregroundStyle(.secondary)
                }
            }
            .padding(14).background(IOSStyle.surface, in: .rect(cornerRadius: 18, style: .continuous))
            .contentShape(.rect)
        }
        .buttonStyle(.plain).hoverEffect(.lift)
        .accessibilityLabel("\(host.name) 연결")
        .contextMenu { Button("등록 해제", systemImage: "trash", role: .destructive) { removing = host } }
    }
}

struct IOSConnectSheet: View {
    @ObservedObject var model: IOSViewerModel
    @Environment(\.dismiss) private var dismiss
    @State private var code = ""

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    SecureField("knot-native:v1:…", text: $code)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                        .onChange(of: code) { _, next in model.review(next) }
                    PasteButton(payloadType: String.self) { texts in
                        Task { @MainActor in code = texts.first ?? "" }
                    }
                } header: { Text("연결 코드") } footer: {
                    Text(code.isEmpty || model.target != nil ? "연결 코드는 한 번만 쓸 수 있고 저장하지 않아요."
                         : "연결 코드를 확인할 수 없어요. 호스트에서 새 코드를 만들어 주세요.")
                }
                if let target = model.target {
                    Section {
                        LabeledContent("주소", value: target.address)
                        VStack(alignment: .leading, spacing: 6) {
                            Text("인증서 지문")
                            Text(target.pin).font(.footnote.monospaced()).foregroundStyle(.secondary).textSelection(.enabled)
                        }
                    } header: { Text("호스트 확인") } footer: { Text("호스트 화면에 표시된 지문과 같은지 확인하세요.") }
                }
            }
            .navigationTitle("새 연결").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("취소") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("연결") { model.connectReviewed(); dismiss() }.disabled(model.target == nil)
                }
            }
        }
        .onDisappear { model.clearReview() }
    }
}

struct IOSWaitingView: View {
    @ObservedObject var model: IOSViewerModel
    var body: some View {
        VStack(spacing: 18) {
            ProgressView().controlSize(.large)
            Text(model.status).font(.headline).multilineTextAlignment(.center)
            Button("취소") { model.disconnect() }.buttonStyle(.bordered).controlSize(.large)
        }
        .padding(28).frame(maxWidth: .infinity, maxHeight: .infinity)
        .foregroundStyle(.white).background(IOSStyle.graphite).environment(\.colorScheme, .dark)
    }
}

// MARK: Using it

struct IOSStreamingView: View {
    @ObservedObject var model: IOSViewerModel
    /// The bar can sit on the host's taskbar or Dock, so it folds into one button.
    @State private var showsBar = true

    var body: some View {
        IOSTouchCanvas(model: model)
            .ignoresSafeArea()
            .overlay { notice }
            .overlay(alignment: .bottom) { bar.padding(.bottom, 10) }
            .background(Color.black)
            .persistentSystemOverlays(.hidden).statusBarHidden()
            .defersSystemGestures(on: .all)
            .environment(\.colorScheme, .dark)
    }

    @ViewBuilder private var notice: some View {
        if model.phase == .preparing {
            VStack(spacing: 12) { ProgressView(); Text(model.status) }.foregroundStyle(.white).allowsHitTesting(false)
        } else if model.inputPaused {
            Text("입력을 잠시 멈췄어요. 화면을 누르면 다시 시작해요.").font(.subheadline).foregroundStyle(.white)
                .padding(.horizontal, 16).padding(.vertical, 10).background(IOSStyle.graphite.opacity(0.9), in: .capsule)
                .allowsHitTesting(false)
        }
    }

    private var bar: some View {
        HStack(spacing: 2) {
            if showsBar {
                ViewThatFits(in: .horizontal) {
                    controls(titled: true)
                    controls(titled: false)
                }
            }
            Button(showsBar ? "도구 막대 접기" : "도구 막대 펼치기", systemImage: showsBar ? "chevron.down" : "ellipsis") {
                withAnimation(.snappy(duration: 0.2)) { showsBar.toggle() }
            }
            .labelStyle(.iconOnly).buttonStyle(IOSPillButtonStyle())
        }
        .padding(4).background(IOSStyle.graphite.opacity(0.92), in: .capsule)
        .overlay { Capsule().strokeBorder(.white.opacity(0.14)) }
    }

    private func controls(titled: Bool) -> some View {
        HStack(spacing: 2) {
            pill("트랙패드", "cursorarrow", titled, isOn: model.pointerMode == .trackpad) { model.pointerMode = .trackpad }
            pill("직접 터치", "hand.tap", titled, isOn: model.pointerMode == .directTouch) { model.pointerMode = .directTouch }
            pill("소프트 키보드", "keyboard", titled, isOn: model.showsSoftKeyboard) { model.showsSoftKeyboard.toggle() }
            pill("연결 종료", "xmark", titled, isOn: false) { model.disconnect() }
        }
    }
    private func pill(_ title: String, _ symbol: String, _ titled: Bool, isOn: Bool, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 6) { Image(systemName: symbol); if titled { Text(title).lineLimit(1).fixedSize() } }
        }
        .buttonStyle(IOSPillButtonStyle(isOn: isOn))
        .accessibilityLabel(title).accessibilityAddTraits(isOn ? .isSelected : [])
    }
}

struct IOSPillButtonStyle: ButtonStyle {
    var isOn = false
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.font(.subheadline.weight(.medium)).foregroundStyle(.white)
            .padding(.horizontal, 13).frame(minWidth: 44, minHeight: 44)
            .background(isOn ? IOSStyle.vermilion : .white.opacity(configuration.isPressed ? 0.16 : 0), in: .capsule)
            .contentShape(.capsule).hoverEffect(.highlight)
    }
}

struct IOSPrimaryButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.font(.headline).foregroundStyle(.white).padding(.horizontal, 22).frame(minHeight: 48)
            .background(IOSStyle.vermilion.opacity(configuration.isPressed ? 0.8 : 1), in: .rect(cornerRadius: 12, style: .continuous))
    }
}
