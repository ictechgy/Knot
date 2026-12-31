// SPDX-License-Identifier: GPL-3.0-only
import AppKit
import SwiftUI

/// Hybrid Calm Studio (A) + Device Canvas (B) design primitives. Zero engine dependency.
@MainActor
enum NativeStyle {
    static let canvas = Color(nsColor: NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            ? NSColor(red: 0.078, green: 0.094, blue: 0.110, alpha: 1) // #14181C
            : NSColor(red: 0.957, green: 0.961, blue: 0.965, alpha: 1) // #F4F5F6
    })
    static let surface = Color(nsColor: NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            ? NSColor(red: 0.106, green: 0.125, blue: 0.145, alpha: 1) // #1B2025
            : NSColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 1)       // #FFFFFF
    })
    static let rail = Color(nsColor: .underPageBackgroundColor)
    static let ink = Color(nsColor: NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            ? NSColor(red: 0.933, green: 0.945, blue: 0.949, alpha: 1) // #EEF1F2
            : NSColor(red: 0.086, green: 0.125, blue: 0.165, alpha: 1) // #16202A
    })
    static let primaryFill = Color(nsColor: NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            ? NSColor(red: 0.945, green: 0.937, blue: 0.902, alpha: 1) // #F1EFE6
            : NSColor(red: 0.086, green: 0.125, blue: 0.165, alpha: 1) // #16202A
    })
    static let primaryLabel = Color(nsColor: NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            ? NSColor(red: 0.078, green: 0.125, blue: 0.169, alpha: 1) // #14202B
            : NSColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 1)
    })
    static let teal = Color(nsColor: NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            ? NSColor(red: 0.345, green: 0.761, blue: 0.741, alpha: 1) // #58C2BD
            : NSColor(red: 0.090, green: 0.502, blue: 0.490, alpha: 1) // #17807D
    })
    static let border = Color(nsColor: .separatorColor).opacity(0.45)
    static let blue = teal
    static let radius: CGFloat = 16
}

extension View {
    @MainActor func nativePanel() -> some View {
        background(NativeStyle.surface, in: RoundedRectangle(cornerRadius: NativeStyle.radius, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: NativeStyle.radius, style: .continuous)
                    .strokeBorder(NativeStyle.border, lineWidth: 1)
            }
    }
}

struct NativePrimaryButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 14, weight: .semibold))
            .foregroundStyle(isEnabled ? NativeStyle.primaryLabel : Color.secondary)
            .padding(.horizontal, 20)
            .frame(height: 42)
            .background(
                (isEnabled ? NativeStyle.primaryFill : Color.secondary.opacity(0.16))
                    .opacity(configuration.isPressed ? 0.84 : 1.0),
                in: RoundedRectangle(cornerRadius: 11, style: .continuous)
            )
    }
}

struct NativeQuietButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 13, weight: .medium))
            .foregroundStyle(isEnabled ? NativeStyle.ink : Color.secondary)
            .padding(.horizontal, 14)
            .frame(height: 36)
            .background(
                NativeStyle.surface.opacity(configuration.isPressed ? 0.7 : 1.0),
                in: RoundedRectangle(cornerRadius: 10, style: .continuous)
            )
            .overlay {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(NativeStyle.border, lineWidth: 1)
            }
    }
}

struct NativeBrandMark: View {
    var size: CGFloat = 34
    private static let image: NSImage? = {
        guard let url = Bundle.main.url(forResource: "AppIcon", withExtension: "icns") else { return nil }
        return NSImage(contentsOf: url)
    }()
    var body: some View {
        Group {
            if let image = Self.image { Image(nsImage: image).resizable().interpolation(.high) }
            else {
                Text("K").font(.system(size: size * 0.54, weight: .bold)).foregroundStyle(.white)
                    .frame(width: size, height: size)
                    .background(Color(red: 0.09, green: 0.14, blue: 0.18), in: RoundedRectangle(cornerRadius: size * 0.24, style: .continuous))
            }
        }.frame(width: size, height: size).accessibilityHidden(true)
    }
}

struct NativeStatusChip: View {
    let title: String
    let symbol: String
    var tint: Color = .secondary
    var body: some View {
        Label(title, systemImage: symbol).font(.system(size: 12, weight: .medium))
            .foregroundStyle(tint).padding(.horizontal, 10).padding(.vertical, 5)
            .background(tint.opacity(0.10), in: Capsule())
            .accessibilityElement(children: .combine)
    }
}

/// Concept B Device Canvas visual stage: Mac <-> Knot cord <-> Windows PC.
enum NativeCanvasMood { case ready, connecting, reconnecting, attention }

struct NativeDeviceCanvasHero: View {
    let localName: String
    let remoteName: String
    let mood: NativeCanvasMood
    private var accentColor: Color {
        switch mood {
        case .ready: NativeStyle.teal
        case .connecting: NativeStyle.teal
        case .reconnecting: Color.orange
        case .attention: Color.orange
        }
    }
    var body: some View {
        HStack(spacing: 0) {
            deviceNode(symbol: "laptopcomputer", label: localName, highlighted: false)
            cordBridge
                .frame(maxWidth: .infinity)
                .frame(height: 54)
            deviceNode(symbol: "desktopcomputer", label: remoteName, highlighted: true)
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 18)
        .background(NativeStyle.canvas.opacity(0.72), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(NativeStyle.border.opacity(0.7), lineWidth: 1)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(localName)에서 \(remoteName) 연결")
    }

    private func deviceNode(symbol: String, label: String, highlighted: Bool) -> some View {
        VStack(spacing: 8) {
            ZStack {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(NativeStyle.surface)
                    .frame(width: 58, height: 46)
                    .overlay {
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .strokeBorder(highlighted ? accentColor.opacity(0.45) : NativeStyle.border, lineWidth: highlighted ? 1.5 : 1)
                    }
                Image(systemName: symbol)
                    .font(.system(size: 21, weight: .light))
                    .foregroundStyle(highlighted ? NativeStyle.ink : Color.secondary)
            }
            Text(verbatim: label)
                .font(.system(size: 11, weight: highlighted ? .semibold : .regular))
                .foregroundStyle(highlighted ? NativeStyle.ink : Color.secondary)
                .lineLimit(1)
                .frame(maxWidth: 108)
        }
    }

    private var cordBridge: some View {
        ZStack {
            Canvas { context, size in
                let y = size.height * 0.42
                var path = Path()
                path.move(to: CGPoint(x: 8, y: y))
                path.addCurve(
                    to: CGPoint(x: size.width - 8, y: y),
                    control1: CGPoint(x: size.width * 0.35, y: y - 10),
                    control2: CGPoint(x: size.width * 0.65, y: y + 10)
                )
                let style = mood == .reconnecting || mood == .attention
                    ? StrokeStyle(lineWidth: 2, lineCap: .round, dash: [5, 5])
                    : StrokeStyle(lineWidth: 2, lineCap: .round)
                context.stroke(path, with: .color(accentColor.opacity(0.65)), style: style)
            }
            Circle()
                .fill(NativeStyle.surface)
                .frame(width: 24, height: 24)
                .overlay {
                    Circle().strokeBorder(accentColor.opacity(0.5), lineWidth: 1.5)
                }
                .overlay {
                    Image(systemName: mood == .reconnecting ? "arrow.clockwise" : mood == .attention ? "exclamationmark" : "link")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(accentColor)
                }
                .offset(y: -4)
        }
    }
}

/// Shared by waiting backoff and connecting overlay so retries never flicker layouts.
struct NativeRecoveryCanvasView: View {
    let localName: String
    let remoteName: String
    let title: String
    let detail: String
    let mood: NativeCanvasMood
    let nextRetryAt: Date?
    var onRetry: (() -> Void)? = nil
    var onCancel: (() -> Void)? = nil

    var body: some View {
        VStack(spacing: 20) {
            NativeDeviceCanvasHero(localName: localName, remoteName: remoteName, mood: mood)
            VStack(spacing: 8) {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(verbatim: remoteName).font(.system(size: 20, weight: .bold)).foregroundStyle(NativeStyle.ink)
                }
                Text(title).font(.system(size: 14, weight: .medium)).foregroundStyle(NativeStyle.ink)
                Text(detail).font(.system(size: 13)).foregroundStyle(.secondary)
                    .multilineTextAlignment(.center).lineSpacing(4)
                    .fixedSize(horizontal: false, vertical: true)
                if let nextRetryAt, nextRetryAt > Date() {
                    TimelineView(.periodic(from: .now, by: 1)) { ctx in
                        let rem = max(0, Int(ceil(nextRetryAt.timeIntervalSince(ctx.date))))
                        Text(rem > 0 ? "\(rem)초 뒤 다시 시도해요" : "지금 연결을 확인하고 있어요")
                            .font(.system(size: 12, design: .monospaced)).foregroundStyle(NativeStyle.teal)
                    }
                }
            }
            if onRetry != nil || onCancel != nil {
                HStack(spacing: 10) {
                    if let onRetry {
                        Button("지금 다시 시도", action: onRetry).buttonStyle(NativePrimaryButtonStyle())
                    }
                    if let onCancel {
                        Button("취소", action: onCancel).buttonStyle(NativeQuietButtonStyle())
                            .accessibilityHint("자동 재연결을 멈추고 다른 PC를 선택할 수 있어요.")
                    }
                }
            }
        }
        .padding(28)
        .frame(maxWidth: 460)
        .nativePanel()
    }
}

struct NativeStep: View {
    let number: Int
    let title: String
    let detail: String
    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Text(String(number)).font(.system(size: 12, weight: .semibold))
                .foregroundStyle(NativeStyle.teal).frame(width: 24, height: 24)
                .background(NativeStyle.teal.opacity(0.10), in: Circle())
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.system(size: 13.5, weight: .semibold))
                Text(detail).font(.system(size: 12.5)).foregroundStyle(.secondary)
                    .lineSpacing(3).fixedSize(horizontal: false, vertical: true)
            }
        }.frame(maxWidth: .infinity, alignment: .leading)
    }
}
