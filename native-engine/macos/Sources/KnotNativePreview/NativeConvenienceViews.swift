// SPDX-License-Identifier: GPL-3.0-only
import SwiftUI
import KnotNativeCore

struct NativeWorkToolsActions: View {
    @Binding var macShortcuts: Bool
    let clipboard: ClipboardModel?
    let quality: QualityModel?
    let clipboardAction: (Bool) -> Void
    var qualityDisabled = false
    var body: some View {
        Group {
            Toggle("Mac 단축키 · ⌘를 Ctrl로", isOn: $macShortcuts)
            if let clipboard { NativeClipboardActions(clipboard: clipboard, action: clipboardAction) }
            if let quality { NativeQualityActions(quality: quality).disabled(qualityDisabled) }
        }
    }
}

struct NativeClipboardActions: View {
    @ObservedObject var clipboard: ClipboardModel
    let action: (Bool) -> Void
    var body: some View {
        Divider()
        Button("Windows에서 텍스트 복사 · ⌘C") { action(false) }.disabled(clipboard.busy)
        Button("Mac 텍스트 붙여넣기 · ⌘V") { action(true) }.disabled(clipboard.busy)
        Text(clipboard.status)
    }
}

struct NativeQualityActions: View {
    @ObservedObject var quality: QualityModel
    var body: some View {
        Divider()
        ForEach(QualityModel.Preference.allCases) { preference in
            Button { quality.choose(preference) } label: {
                Label(preference.title, systemImage: quality.preference == preference ? "checkmark.circle.fill" : "circle")
            }
        }
        Text(quality.status)
    }
}

struct NativeUpdatesView: View {
    @ObservedObject var updates: NativeUpdateModel
    let beforeExit: @MainActor @Sendable () -> Void
    var body: some View {
        Divider()
        Text(updates.status).font(.caption).foregroundStyle(.secondary)
        HStack {
            Button("업데이트 확인") { updates.check() }.disabled(updates.checking || !updates.configured)
            if updates.available { Button("업데이트하고 다시 열기") { updates.install(beforeExit: beforeExit) } }
        }
    }
}

struct NativeAudioControls: View {
    @ObservedObject var audio: NativeAudioSession
    let beforeAction: () -> Void
    var body: some View {
        let info = NativePreviewPresentation.audioControl(state: audio.state, muted: audio.muted, status: audio.status)
        Button {
            beforeAction()
            if audio.state == .unavailable { audio.retry() }
            else { audio.toggleMuted() }
        } label: { Label(info.title, systemImage: info.symbol) }
            .buttonStyle(.borderless).disabled(!info.isEnabled)
            .help(info.guidance)
            .accessibilityLabel(info.title).accessibilityHint(info.guidance)
            .fixedSize()
    }
}

/// Option A — Stage Gallery: asymmetric 16:9 workstation gallery filling the window cleanly.
struct NativeSavedDevicesCard: View {
    let devices: [SavedNativeDevice]
    let autoReconnect: Bool
    let onConnect: (String) -> Void
    let onForget: (String) -> Void
    let onAddNew: () -> Void
    @State private var deviceToForget: SavedNativeDevice?
    @State private var featuredID: String?

    private var featured: SavedNativeDevice? {
        if let featuredID, let match = devices.first(where: { $0.id == featuredID }) { return match }
        return devices.first
    }
    private var secondary: [SavedNativeDevice] {
        guard let featured else { return [] }
        return devices.filter { $0.id != featured.id }
    }

    var body: some View {
        HStack(alignment: .top, spacing: 18) {
            if let primary = featured {
                VStack(alignment: .leading, spacing: 14) {
                    NativeScreenThumbView(
                        style: .sapphire,
                        badgeText: autoReconnect ? "자동 복구 켜짐" : "등록된 PC",
                        badgeDot: NativeStyle.teal
                    )
                    HStack(alignment: .center, spacing: 12) {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(verbatim: primary.name).font(.system(size: 18, weight: .bold)).foregroundStyle(NativeStyle.ink).lineLimit(1)
                            HStack(spacing: 6) {
                                Text(primary.address.hasPrefix("100.") ? "Tailscale" : "LAN")
                                    .font(.system(size: 11, weight: .semibold)).foregroundStyle(NativeStyle.teal)
                                    .padding(.horizontal, 7).padding(.vertical, 2)
                                    .background(NativeStyle.teal.opacity(0.11), in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                                Text(verbatim: primary.address).font(.system(size: 12, design: .monospaced)).foregroundStyle(.secondary)
                            }
                        }
                        Spacer(minLength: 8)
                        Menu {
                            Text(verbatim: primary.address); Divider()
                            Button("등록 해제", role: .destructive) { deviceToForget = primary }
                        } label: { Image(systemName: "ellipsis").font(.system(size: 13, weight: .semibold)).frame(width: 34, height: 38) }
                        .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                        .background(NativeStyle.subSurface, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                        .accessibilityLabel("\(primary.name) 더 보기")
                        Button("연결") { onConnect(primary.id) }.buttonStyle(NativePrimaryButtonStyle())
                    }
                }.padding(16).frame(maxWidth: .infinity).nativePanel()
            }

            VStack(spacing: 12) {
                ForEach(Array(secondary.enumerated()), id: \.element.id) { idx, device in
                    HStack(spacing: 12) {
                        NativeScreenThumbView(style: idx % 2 == 0 ? .studioTeal : .neutral, badgeText: nil, badgeDot: NativeStyle.teal, compact: true).frame(width: 104)
                        VStack(alignment: .leading, spacing: 4) {
                            HStack(spacing: 5) {
                                Circle().fill(NativeStyle.teal).frame(width: 6, height: 6)
                                Text(verbatim: device.name).font(.system(size: 13.5, weight: .semibold)).lineLimit(1)
                            }
                            Text(verbatim: device.address).font(.system(size: 11.5, design: .monospaced)).foregroundStyle(.secondary)
                            HStack(spacing: 6) {
                                Button("연결") { onConnect(device.id) }.buttonStyle(NativeQuietButtonStyle(compact: true))
                                Menu {
                                    Button("대표로 보기") { featuredID = device.id }; Divider()
                                    Button("등록 해제", role: .destructive) { deviceToForget = device }
                                } label: { Image(systemName: "ellipsis").font(.system(size: 12, weight: .semibold)).foregroundStyle(.secondary).frame(width: 26, height: 26) }
                                .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                            }.padding(.top, 2)
                        }
                        Spacer(minLength: 0)
                    }.padding(12).nativePanel()
                }
                if secondary.isEmpty {
                    VStack(alignment: .leading, spacing: 10) {
                        HStack(spacing: 8) {
                            Image(systemName: autoReconnect ? "arrow.triangle.2.circlepath.circle.fill" : "pause.circle")
                                .font(.system(size: 16)).foregroundStyle(autoReconnect ? NativeStyle.teal : .secondary)
                            Text(autoReconnect ? "잠자기 후 자동 복구" : "수동 연결 모드").font(.system(size: 13.5, weight: .semibold))
                        }
                        Text(autoReconnect ? "Mac이 깨어나거나 Windows 잠금이 풀리면 마지막 PC에 자동으로 다시 연결해요." : "세부 설정에서 자동 복구를 켜면 끊김 뒤 바로 다시 이어져요.")
                            .font(.system(size: 12)).foregroundStyle(.secondary).lineSpacing(3).fixedSize(horizontal: false, vertical: true)
                    }.frame(maxWidth: .infinity, alignment: .leading).padding(15).nativePanel()
                }
                Button(action: onAddNew) {
                    HStack(spacing: 12) {
                        Image(systemName: "plus").font(.system(size: 15, weight: .semibold)).foregroundStyle(NativeStyle.teal)
                            .frame(width: 36, height: 36).background(NativeStyle.teal.opacity(0.11), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                        VStack(alignment: .leading, spacing: 2) {
                            Text("새 Windows PC 추가").font(.system(size: 13.5, weight: .semibold)).foregroundStyle(NativeStyle.ink)
                            Text("주변 검색 또는 8자리 번호로 연결").font(.system(size: 11.5)).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Image(systemName: "chevron.right").font(.system(size: 11.5, weight: .semibold)).foregroundStyle(.secondary)
                    }.padding(14).background(NativeStyle.subSurface, in: RoundedRectangle(cornerRadius: NativeStyle.radius, style: .continuous))
                        .overlay { RoundedRectangle(cornerRadius: NativeStyle.radius, style: .continuous).strokeBorder(NativeStyle.border, style: StrokeStyle(lineWidth: 1, dash: [5, 4])) }
                        .contentShape(Rectangle())
                }.buttonStyle(.plain)
            }.frame(width: 316)
        }
        .confirmationDialog("PC 등록을 해제할까요?", isPresented: Binding(get: { deviceToForget != nil }, set: { if !$0 { deviceToForget = nil } }), presenting: deviceToForget) { device in
            Button("등록 해제", role: .destructive) { onForget(device.id); deviceToForget = nil }
            Button("취소", role: .cancel) { deviceToForget = nil }
        } message: { device in
            Text("\(device.name)의 저장된 연결을 해제해요. 다시 쓰려면 새 번호를 입력해야 해요.")
        }
    }
}

struct NativeInvitationInputCard: View {
    @Binding var secret: String
    let onReview: () -> Void
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("긴 연결 코드").font(.system(size: 15, weight: .semibold))
            SecureField("knot-native:v1:…", text: $secret)
                .font(.system(size: 13, design: .monospaced)).textFieldStyle(.plain)
                .padding(11).background(NativeStyle.subSurface, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                .overlay { RoundedRectangle(cornerRadius: 9, style: .continuous).strokeBorder(NativeStyle.border, lineWidth: 1) }
                .accessibilityLabel("Windows에서 복사한 연결 코드")
                .onSubmit(onReview)
            HStack {
                Spacer()
                Button("코드 확인", action: onReview)
                    .buttonStyle(NativePrimaryButtonStyle(compact: true))
                    .disabled(secret.isEmpty)
            }
        }.padding(18).nativePanel()
    }
}

struct NativeTargetReviewCard: View {
    let target: NativeTarget
    let onClear: () -> Void
    let onConnect: () -> Void
    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack {
                VStack(alignment: .leading, spacing: 3) {
                    Text("연결할 PC를 확인하세요").font(.system(size: 18, weight: .bold))
                    Text(verbatim: "\(target.address):\(target.port)")
                        .font(.system(size: 13.5, design: .monospaced)).foregroundStyle(.secondary).textSelection(.enabled)
                }
                Spacer()
                NativeStatusChip(title: "호환 모드", symbol: "key.horizontal", tint: NativeStyle.teal)
            }
            VStack(alignment: .leading, spacing: 7) {
                Text("인증서 지문 · SHA-256").font(.system(size: 12, weight: .semibold)).foregroundStyle(.secondary)
                Text(String(target.pin.prefix(32)) + "\n" + String(target.pin.suffix(32)))
                    .font(.system(size: 13, design: .monospaced)).lineSpacing(5).textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading).padding(13)
                    .background(NativeStyle.subSurface, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                Text("Windows에 보이는 값과 같은지 확인하세요.").font(.system(size: 12)).foregroundStyle(.secondary)
            }
            HStack {
                Button("다른 코드", action: onClear).buttonStyle(NativeQuietButtonStyle())
                Spacer()
                Button("이 PC에 연결", action: onConnect).buttonStyle(NativePrimaryButtonStyle())
            }
        }.padding(22).frame(maxWidth: 560).nativePanel()
    }
}

struct NativeHelpPageView: View {
    let versionText: String
    let onBack: () -> Void
    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack {
                Text("처음 연결하기").font(.system(size: 22, weight: .bold))
                Spacer()
                Button("돌아가기", action: onBack).buttonStyle(NativeQuietButtonStyle())
            }
            VStack(alignment: .leading, spacing: 18) {
                ForEach(NativePreviewPresentation.helpSteps) { step in
                    NativeStep(number: step.number, title: step.title, detail: step.detail)
                }
            }.padding(22).nativePanel()
            VStack(alignment: .leading, spacing: 9) {
                Text("알아두기").font(.system(size: 13.5, weight: .semibold))
                ForEach(NativePreviewPresentation.helpNoticeParagraphs, id: \.self) { paragraph in
                    Text(paragraph).lineSpacing(3)
                }
            }.font(.system(size: 12.5)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading).padding(20).nativePanel()
            Text(verbatim: "미리보기 · \(versionText)").font(.system(size: 11, design: .monospaced)).foregroundStyle(.tertiary)
        }.frame(maxWidth: 680)
    }
}

struct NativeDiscoveryCard: View {
    @ObservedObject var enrollment: EnrollmentModel
    let discoveryTitle: String
    let showBackToSaved: Bool
    let onBackToSaved: () -> Void
    let onSelect: (EnrollmentCandidate) -> Void
    let onFind: () -> Void
    let onShowHelp: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 18) {
            VStack(alignment: .leading, spacing: 16) {
                NativeScreenThumbView(
                    style: enrollment.phase == .failed ? .reconnecting : enrollment.candidates.isEmpty ? .neutral : .sapphire,
                    badgeText: enrollment.busy ? "주변 PC 찾는 중" : enrollment.candidates.isEmpty ? "Windows 공유 대기" : "\(enrollment.candidates.count)대 발견",
                    badgeDot: enrollment.phase == .failed ? .orange : NativeStyle.teal
                )
            HStack(alignment: .center, spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(enrollment.candidates.isEmpty ? discoveryTitle : "어느 PC에 연결할까요?").font(.system(size: 17, weight: .bold))
                    Text(enrollment.phase == .failed || enrollment.hasSearched || enrollment.busy ? enrollment.status : "Windows에서 Knot 화면 공유를 시작하세요.")
                        .font(.system(size: 12.5)).foregroundStyle(enrollment.phase == .failed ? Color.orange : Color.secondary).fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 8)
                if enrollment.busy { Button("취소") { enrollment.cancel() }.buttonStyle(NativeQuietButtonStyle()) }
                else {
                    Button(action: onFind) {
                        Label(enrollment.hasSearched || enrollment.phase == .failed ? "다시 찾기" : "주변 PC 찾기", systemImage: "magnifyingglass")
                    }.buttonStyle(NativePrimaryButtonStyle())
                }
            }
        }.padding(16).frame(maxWidth: .infinity).nativePanel()

            if !enrollment.candidates.isEmpty {
                VStack(alignment: .leading, spacing: 10) {
                    Text("발견한 PC").font(.system(size: 12, weight: .semibold)).foregroundStyle(.secondary)
                    ForEach(Array(enrollment.candidates.enumerated()), id: \.element.id) { idx, candidate in
                        Button { onSelect(candidate) } label: {
                            HStack(spacing: 10) {
                                NativeScreenThumbView(style: idx % 2 == 0 ? .sapphire : .studioTeal, badgeText: nil, badgeDot: NativeStyle.teal, compact: true)
                                    .frame(width: 72)
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(verbatim: candidate.name).font(.system(size: 13.5, weight: .semibold)).foregroundStyle(NativeStyle.ink).lineLimit(1)
                                    Text(verbatim: candidate.address).font(.system(size: 11.5, design: .monospaced)).foregroundStyle(.secondary)
                                }
                                Spacer()
                                Image(systemName: "chevron.right").font(.system(size: 11.5, weight: .semibold)).foregroundStyle(.secondary)
                            }
                            .padding(10).contentShape(Rectangle())
                        }.buttonStyle(.plain).disabled(enrollment.busy).nativePanel()
                            .accessibilityLabel("\(candidate.name), \(candidate.address), 이 PC 선택")
                            .accessibilityHint("선택하면 번호 입력으로 넘어가요.")
                    }
                }.frame(width: 320)
            } else {
                VStack(alignment: .leading, spacing: 14) {
                    Text("빠른 연결 순서").font(.system(size: 12, weight: .semibold)).foregroundStyle(.secondary)
                    NativeStep(number: 1, title: "Windows에서 공유 시작", detail: "화면에 8자리 번호가 나타나요.")
                    NativeStep(number: 2, title: "Mac에서 PC 선택", detail: "같은 Wi-Fi 또는 Tailscale에서 찾아요.")
                    NativeStep(number: 3, title: "8자리 번호 입력", detail: "저장하면 다음부터 원클릭으로 연결돼요.")
                    HStack {
                        if showBackToSaved { Button("저장한 PC", action: onBackToSaved).buttonStyle(NativeQuietButtonStyle(compact: true)) }
                        Spacer()
                        Button("자세한 안내", action: onShowHelp).buttonStyle(.plain).font(.system(size: 12)).foregroundStyle(NativeStyle.teal)
                    }.padding(.top, 4)
                }.padding(18).frame(width: 300).nativePanel()
            }
        }
    }
}

struct NativeEnrollmentNumberCard: View {
    @ObservedObject var enrollment: EnrollmentModel
    let candidate: EnrollmentCandidate
    @Binding var rememberThisPC: Bool
    var codeFocused: FocusState<Bool>.Binding
    let onChangePC: () -> Void
    let onConnect: () -> Void
    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(alignment: .center) {
                HStack(spacing: 12) {
                    NativeScreenThumbView(style: .sapphire, badgeText: nil, badgeDot: NativeStyle.teal, compact: true).frame(width: 78)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(verbatim: candidate.name).font(.system(size: 18, weight: .bold)).lineLimit(1)
                        Text(verbatim: candidate.address).font(.system(size: 12, design: .monospaced)).foregroundStyle(.secondary).textSelection(.enabled)
                    }
                }
                Spacer(minLength: 12)
                Button("다른 PC", action: onChangePC).buttonStyle(NativeQuietButtonStyle(compact: true))
            }
            VStack(alignment: .leading, spacing: 9) {
                Text("Windows에 표시된 8자리 번호").font(.system(size: 14, weight: .semibold))
                SecureField("0000 0000", text: $enrollment.code)
                    .font(.system(size: 26, weight: .bold, design: .monospaced)).textFieldStyle(.plain)
                    .multilineTextAlignment(.center)
                    .padding(.vertical, 14).padding(.horizontal, 16)
                    .background(NativeStyle.subSurface, in: RoundedRectangle(cornerRadius: 11, style: .continuous))
                    .overlay {
                        RoundedRectangle(cornerRadius: 11, style: .continuous)
                            .strokeBorder(codeFocused.wrappedValue ? NativeStyle.teal : NativeStyle.border, lineWidth: codeFocused.wrappedValue ? 1.5 : 1)
                    }
                    .accessibilityLabel("선택한 Windows에 표시된 8자리 연결 번호")
                    .focused(codeFocused).disabled(enrollment.busy).onSubmit(onConnect)
            }
            Toggle("이 PC 저장 · 다음엔 번호 없이 연결", isOn: $rememberThisPC)
                .font(.system(size: 13)).disabled(enrollment.busy)
            if enrollment.phase == .failed || enrollment.busy {
                HStack(spacing: 8) {
                    if enrollment.busy { ProgressView().controlSize(.small) }
                    Text(enrollment.status).font(.system(size: 12.5))
                        .foregroundStyle(enrollment.phase == .failed ? Color.orange : Color.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            HStack {
                Spacer()
                if enrollment.busy {
                    Button("취소", action: onChangePC).buttonStyle(NativeQuietButtonStyle())
                } else {
                    Button(action: onConnect) {
                        Text("연결하기").frame(minWidth: 120)
                    }.buttonStyle(NativePrimaryButtonStyle())
                        .disabled((try? EnrollmentWire.password(enrollment.code)) == nil)
                }
            }
        }.padding(24).frame(maxWidth: 520).nativePanel()
    }
}

struct NativeStorageWarningBanner: View {
    let message: String
    let isAuthorizing: Bool
    let onAuthorize: () -> Void
    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: "exclamationmark.triangle").foregroundStyle(.orange).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 5) {
                Text("PC를 저장하지 못했어요").font(.system(size: 13.5, weight: .semibold))
                Text(message).font(.system(size: 12.5)).foregroundStyle(.secondary)
                    .lineSpacing(3).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
            }
            Spacer(minLength: 8)
            Button(isAuthorizing ? "확인 중…" : "키체인 접근 허용", action: onAuthorize)
                .buttonStyle(NativeQuietButtonStyle(compact: true)).disabled(isAuthorizing)
                .accessibilityHint("macOS가 접근 확인을 요청할 수 있어요. 허용 여부는 직접 선택해요.")
        }.frame(maxWidth: .infinity, alignment: .leading).padding(14).nativePanel()
    }
}

struct NativeFailurePanel: View {
    let message: String
    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: "exclamationmark.triangle").font(.system(size: 15)).foregroundStyle(.orange)
            VStack(alignment: .leading, spacing: 4) {
                Text("연결을 확인해 주세요").font(.system(size: 13.5, weight: .semibold))
                Text(message).font(.system(size: 12.5)).foregroundStyle(.secondary)
                    .lineSpacing(3).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            }
        }.frame(maxWidth: .infinity, alignment: .leading).padding(14).nativePanel()
    }
}
