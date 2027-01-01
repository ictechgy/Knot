// SPDX-License-Identifier: GPL-3.0-only
import AppKit
import SwiftUI

/// Stage Gallery (Option A) + Command Hub (Option C) design primitives.
/// Reference lineage: Screens 5, Apple HIG macOS 26 Liquid Glass, Control Center.
@MainActor
enum NativeStyle {
    static let canvas = Color(nsColor: NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            ? NSColor(red: 0.059, green: 0.063, blue: 0.075, alpha: 1) // #0F1013 Graphite Shadow
            : NSColor(red: 0.957, green: 0.961, blue: 0.969, alpha: 1) // #F4F5F7 Studio Light
    })
    static let surface = Color(nsColor: NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            ? NSColor(red: 0.094, green: 0.102, blue: 0.122, alpha: 1) // #181A1F
            : NSColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 1)       // #FFFFFF
    })
    static let subSurface = Color(nsColor: NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            ? NSColor(red: 0.078, green: 0.082, blue: 0.102, alpha: 1) // #14151A
            : NSColor(red: 0.918, green: 0.925, blue: 0.937, alpha: 1) // #EAECEF
    })
    static let rail = subSurface
    static let ink = Color(nsColor: NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            ? NSColor(red: 0.957, green: 0.961, blue: 0.969, alpha: 1) // #F4F5F7
            : NSColor(red: 0.067, green: 0.075, blue: 0.094, alpha: 1) // #111318
    })
    static let primaryFill = ink
    static let primaryLabel = Color(nsColor: NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            ? NSColor(red: 0.067, green: 0.075, blue: 0.094, alpha: 1)
            : NSColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 1)
    })
    static let teal = Color(nsColor: NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            ? NSColor(red: 1.000, green: 0.416, blue: 0.239, alpha: 1) // #FF6A3D Luminous Vermilion
            : NSColor(red: 0.824, green: 0.188, blue: 0.047, alpha: 1) // #D2300C Deep Vermilion
    })
    static let border = Color(nsColor: .separatorColor).opacity(0.42)
    static let blue = teal
    static let radius: CGFloat = 14
}

extension View {
    @MainActor func nativePanel() -> some View {
        background(NativeStyle.surface, in: RoundedRectangle(cornerRadius: NativeStyle.radius, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: NativeStyle.radius, style: .continuous)
                    .strokeBorder(NativeStyle.border, lineWidth: 1)
            }
            .shadow(color: Color.black.opacity(0.05), radius: 10, x: 0, y: 4)
    }
}

struct NativePrimaryButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled
    var compact: Bool = false
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: compact ? 12.5 : 13.5, weight: .semibold))
            .foregroundStyle(isEnabled ? NativeStyle.primaryLabel : Color.secondary)
            .padding(.horizontal, compact ? 14 : 20)
            .frame(height: compact ? 34 : 40)
            .background(
                (isEnabled ? NativeStyle.primaryFill : Color.secondary.opacity(0.16))
                    .opacity(configuration.isPressed ? 0.84 : 1.0),
                in: RoundedRectangle(cornerRadius: compact ? 9 : 10, style: .continuous)
            )
    }
}

struct NativeQuietButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled
    var compact: Bool = false
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: compact ? 12 : 12.5, weight: .medium))
            .foregroundStyle(isEnabled ? NativeStyle.ink : Color.secondary)
            .padding(.horizontal, compact ? 11 : 14)
            .frame(height: compact ? 32 : 36)
            .background(
                NativeStyle.surface.opacity(configuration.isPressed ? 0.72 : 1.0),
                in: RoundedRectangle(cornerRadius: 9, style: .continuous)
            )
            .overlay {
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .strokeBorder(NativeStyle.border, lineWidth: 1)
            }
    }
}

struct NativeBrandMark: View {
    var size: CGFloat = 28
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
                    .background(Color(red: 0.075, green: 0.133, blue: 0.169), in: RoundedRectangle(cornerRadius: size * 0.24, style: .continuous))
            }
        }.frame(width: size, height: size).accessibilityHidden(true)
    }
}

struct NativeStatusChip: View {
    let title: String
    let symbol: String
    var tint: Color = .secondary
    var body: some View {
        Label(title, systemImage: symbol).font(.system(size: 11.5, weight: .semibold))
            .foregroundStyle(tint).padding(.horizontal, 10).padding(.vertical, 5)
            .background(tint.opacity(0.11), in: Capsule())
            .accessibilityElement(children: .combine)
    }
}

/// Option A Stage Gallery 16:9 workstation display thumbnail (Screens 5 style).
enum NativeThumbStyle { case sapphire, studioTeal, reconnecting, neutral }

struct NativeScreenThumbView: View {
    let style: NativeThumbStyle
    let badgeText: String?
    let badgeDot: Color
    var compact: Bool = false

    private var gradientColors: [Color] {
        switch style {
        case .sapphire:
            return [Color(red: 0.290, green: 0.145, blue: 0.125), Color(red: 0.145, green: 0.149, blue: 0.180), Color(red: 0.059, green: 0.063, blue: 0.075)]
        case .studioTeal:
            return [Color(red: 0.200, green: 0.212, blue: 0.251), Color(red: 0.118, green: 0.125, blue: 0.153), Color(red: 0.059, green: 0.063, blue: 0.075)]
        case .reconnecting:
            return [Color(red: 0.560, green: 0.310, blue: 0.110), Color(red: 0.220, green: 0.145, blue: 0.085), Color(red: 0.075, green: 0.075, blue: 0.090)]
        case .neutral:
            return [Color(red: 0.176, green: 0.184, blue: 0.216), Color(red: 0.078, green: 0.082, blue: 0.098)]
        }
    }

    var body: some View {
        ZStack {
            LinearGradient(colors: gradientColors, startPoint: .topLeading, endPoint: .bottomTrailing)
            // Soft desktop wallpaper bloom
            Ellipse()
                .fill((style == .sapphire ? Color(red: 1.0, green: 0.36, blue: 0.18) : Color.white).opacity(style == .neutral ? 0.05 : style == .sapphire ? 0.26 : 0.14))
                .frame(width: compact ? 64 : 200, height: compact ? 36 : 110)
                .blur(radius: compact ? 10 : 28)
                .offset(x: compact ? 12 : 40, y: compact ? -6 : -18)
            // Stylized floating workstation window inside the miniature display
            VStack(spacing: compact ? 4 : 8) {
                if !compact, let badgeText {
                    HStack {
                        HStack(spacing: 5) {
                            Circle().fill(badgeDot).frame(width: 7, height: 7)
                            Text(badgeText).font(.system(size: 10.5, weight: .semibold)).foregroundStyle(.white)
                        }
                        .padding(.horizontal, 9).padding(.vertical, 4)
                        .background(Color.black.opacity(0.45), in: Capsule())
                        Spacer()
                    }
                }
                Spacer(minLength: 0)
                VStack(alignment: .leading, spacing: compact ? 3 : 6) {
                    HStack(spacing: compact ? 2 : 4) {
                        Circle().fill(Color.white.opacity(0.32)).frame(width: compact ? 3 : 5, height: compact ? 3 : 5)
                        Circle().fill(Color.white.opacity(0.32)).frame(width: compact ? 3 : 5, height: compact ? 3 : 5)
                        Circle().fill(Color.white.opacity(0.32)).frame(width: compact ? 3 : 5, height: compact ? 3 : 5)
                    }
                    RoundedRectangle(cornerRadius: 2).fill(Color.white.opacity(0.24)).frame(width: compact ? 28 : 96, height: compact ? 2.5 : 4)
                    RoundedRectangle(cornerRadius: 2).fill(Color.white.opacity(0.16)).frame(width: compact ? 40 : 136, height: compact ? 2.5 : 4)
                    if !compact {
                        RoundedRectangle(cornerRadius: 2).fill(Color.white.opacity(0.14)).frame(width: 72, height: 4)
                    }
                }
                .padding(compact ? 5 : 11)
                .frame(maxWidth: compact ? 58 : 220, alignment: .leading)
                .background(Color(red: 0.06, green: 0.08, blue: 0.12).opacity(0.76), in: RoundedRectangle(cornerRadius: compact ? 4 : 7, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: compact ? 4 : 7, style: .continuous)
                        .strokeBorder(Color.white.opacity(0.16), lineWidth: 0.8)
                }
                Spacer(minLength: 0)
                // Glass taskbar hint
                RoundedRectangle(cornerRadius: 3)
                    .fill(Color.white.opacity(0.22))
                    .frame(width: compact ? 30 : 116, height: compact ? 3.5 : 7)
            }
            .padding(compact ? 5 : 12)
        }
        .aspectRatio(16.0 / 9.4, contentMode: .fit)
        .clipShape(RoundedRectangle(cornerRadius: compact ? 7 : 10, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: compact ? 7 : 10, style: .continuous)
                .strokeBorder(Color.white.opacity(0.14), lineWidth: 1)
        }
        .accessibilityHidden(true)
    }
}

/// Shared by waiting backoff and connecting overlay so retries never flicker layouts.
struct NativeRecoveryStageCard: View {
    let remoteName: String
    let address: String?
    let title: String
    let detail: String
    let isReconnecting: Bool
    let nextRetryAt: Date?
    var onRetry: (() -> Void)? = nil
    var onCancel: (() -> Void)? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            NativeScreenThumbView(
                style: isReconnecting ? .reconnecting : .sapphire,
                badgeText: title,
                badgeDot: isReconnecting ? .orange : NativeStyle.teal
            )
            HStack(alignment: .center, spacing: 14) {
                VStack(alignment: .leading, spacing: 5) {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text(verbatim: remoteName).font(.system(size: 18, weight: .bold)).foregroundStyle(NativeStyle.ink)
                    }
                    Text(detail).font(.system(size: 12.5)).foregroundStyle(.secondary)
                        .lineSpacing(3).fixedSize(horizontal: false, vertical: true)
                    if let nextRetryAt, nextRetryAt > Date() {
                        TimelineView(.periodic(from: .now, by: 1)) { ctx in
                            let rem = max(0, Int(ceil(nextRetryAt.timeIntervalSince(ctx.date))))
                            Text(rem > 0 ? "\(rem)초 뒤 자동 재시도" : "지금 연결 확인 중")
                                .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                                .foregroundStyle(NativeStyle.teal)
                        }
                    } else if let address {
                        Text(verbatim: address).font(.system(size: 11.5, design: .monospaced)).foregroundStyle(.secondary)
                    }
                }
                Spacer(minLength: 10)
                if onRetry != nil || onCancel != nil {
                    HStack(spacing: 8) {
                        if let onRetry {
                            Button("지금 다시 시도", action: onRetry).buttonStyle(NativePrimaryButtonStyle(compact: true))
                        }
                        if let onCancel {
                            Button("취소", action: onCancel).buttonStyle(NativeQuietButtonStyle(compact: true))
                                .accessibilityHint("자동 재연결을 멈추고 다른 PC를 선택할 수 있어요.")
                        }
                    }
                }
            }
        }
        .padding(18)
        .frame(maxWidth: 560)
        .nativePanel()
    }
}

/// Option C Control Center tactile bento tile for Menu Bar Command Hub.
struct NativeControlTile: View {
    let title: String
    let subtitle: String
    let symbol: String
    let isOn: Bool
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Image(systemName: symbol)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(isOn ? NativeStyle.teal : Color.secondary)
                    Spacer()
                    Circle()
                        .fill(isOn ? NativeStyle.teal : Color.secondary.opacity(0.32))
                        .frame(width: 8, height: 8)
                }
                Text(title).font(.system(size: 12.5, weight: .semibold)).foregroundStyle(NativeStyle.ink)
                Text(subtitle).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1)
            }
            .padding(11)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(isOn ? NativeStyle.teal.opacity(0.11) : NativeStyle.subSurface, in: RoundedRectangle(cornerRadius: 11, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .strokeBorder(isOn ? NativeStyle.teal.opacity(0.45) : NativeStyle.border, lineWidth: 1)
            }
            .contentShape(Rectangle())
        }.buttonStyle(.plain)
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
                .background(NativeStyle.teal.opacity(0.12), in: Circle())
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.system(size: 13.5, weight: .semibold))
                Text(detail).font(.system(size: 12.5)).foregroundStyle(.secondary)
                    .lineSpacing(3).fixedSize(horizontal: false, vertical: true)
            }
        }.frame(maxWidth: .infinity, alignment: .leading)
    }
}
