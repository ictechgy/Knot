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

/// Hybrid A (Calm Studio) + B (Device Canvas) Home Card for saved PCs.
struct NativeSavedDevicesCard: View {
    let localName: String
    let devices: [SavedNativeDevice]
    let onConnect: (String) -> Void
    let onForget: (String) -> Void
    let onAddNew: () -> Void
    @State private var deviceToForget: SavedNativeDevice?

    var body: some View {
        VStack(spacing: 22) {
            if let primary = devices.first {
                NativeDeviceCanvasHero(localName: localName, remoteName: primary.name, mood: .ready)
                VStack(spacing: 14) {
                    Text(verbatim: primary.name)
                        .font(.system(size: 26, weight: .bold))
                        .foregroundStyle(NativeStyle.ink)
                        .lineLimit(1)
                    HStack(spacing: 10) {
                        Button { onConnect(primary.id) } label: {
                            Text("연결").frame(minWidth: 132)
                        }.buttonStyle(NativePrimaryButtonStyle())
                        Menu {
                            Text(verbatim: primary.address)
                            Divider()
                            Button("등록 해제", role: .destructive) { deviceToForget = primary }
                        } label: {
                            Image(systemName: "ellipsis").frame(width: 24, height: 24)
                        }
                        .menuStyle(.borderlessButton).fixedSize()
                        .padding(.horizontal, 6).frame(height: 42)
                        .background(NativeStyle.surface, in: RoundedRectangle(cornerRadius: 11, style: .continuous))
                        .overlay { RoundedRectangle(cornerRadius: 11, style: .continuous).strokeBorder(NativeStyle.border, lineWidth: 1) }
                        .accessibilityLabel("\(primary.name) 더 보기")
                    }
                }
            }
            if devices.count > 1 {
                Divider()
                VStack(spacing: 8) {
                    ForEach(Array(devices.dropFirst())) { device in
                        HStack(spacing: 12) {
                            Image(systemName: "desktopcomputer").foregroundStyle(NativeStyle.teal)
                            Text(verbatim: device.name).font(.system(size: 14, weight: .medium)).lineLimit(1)
                            Spacer()
                            Button("연결") { onConnect(device.id) }.buttonStyle(NativeQuietButtonStyle())
                            Menu {
                                Text(verbatim: device.address)
                                Divider()
                                Button("등록 해제", role: .destructive) { deviceToForget = device }
                            } label: { Image(systemName: "ellipsis").foregroundStyle(.secondary) }
                            .menuStyle(.borderlessButton).fixedSize()
                        }.padding(.vertical, 4)
                    }
                }
            }
            Divider()
            Button(action: onAddNew) {
                Label("새 PC 연결", systemImage: "plus")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(.secondary)
            }.buttonStyle(.plain)
        }
        .padding(28)
        .nativePanel()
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
        VStack(alignment: .leading, spacing: 18) {
            VStack(alignment: .leading, spacing: 6) {
                Text("긴 연결 코드로 연결").font(.system(size: 17, weight: .semibold))
                Text("Windows에서 복사한 코드를 붙여 넣으세요.").font(.system(size: 13)).foregroundStyle(.secondary)
            }
            SecureField("knot-native:v1:…", text: $secret)
                .font(.system(size: 13.5, design: .monospaced)).textFieldStyle(.plain)
                .padding(12).background(NativeStyle.canvas, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                .overlay { RoundedRectangle(cornerRadius: 9, style: .continuous).strokeBorder(NativeStyle.border, lineWidth: 1) }
                .accessibilityLabel("Windows에서 복사한 연결 코드")
                .onSubmit(onReview)
            HStack {
                Spacer()
                Button("코드 확인", action: onReview)
                    .buttonStyle(NativePrimaryButtonStyle())
                    .disabled(secret.isEmpty)
            }
        }.padding(22).nativePanel()
    }
}

struct NativeTargetReviewCard: View {
    let target: NativeTarget
    let onClear: () -> Void
    let onConnect: () -> Void
    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            VStack(alignment: .leading, spacing: 4) {
                Text("연결할 PC를 확인하세요").font(.system(size: 19, weight: .bold))
                Text(verbatim: "\(target.address):\(target.port)")
                    .font(.system(size: 14, design: .monospaced)).foregroundStyle(.secondary).textSelection(.enabled)
            }
            VStack(alignment: .leading, spacing: 8) {
                Text("인증서 지문 · SHA-256").font(.system(size: 12, weight: .semibold)).foregroundStyle(.secondary)
                Text(String(target.pin.prefix(32)) + "\n" + String(target.pin.suffix(32)))
                    .font(.system(size: 13, design: .monospaced)).lineSpacing(5).textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading).padding(14)
                    .background(NativeStyle.canvas, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                Text("Windows에 보이는 값과 같은지 확인하세요.")
                    .font(.system(size: 12.5)).foregroundStyle(.secondary)
            }
            HStack {
                Button("다른 코드", action: onClear).buttonStyle(NativeQuietButtonStyle())
                Spacer()
                Button("이 PC에 연결", action: onConnect).buttonStyle(NativePrimaryButtonStyle())
            }
        }.padding(26).nativePanel()
    }
}

struct NativeHelpPageView: View {
    let versionText: String
    let onBack: () -> Void
    var body: some View {
        VStack(alignment: .leading, spacing: 22) {
            HStack {
                Text("처음 연결하기").font(.system(size: 24, weight: .bold))
                Spacer()
                Button("돌아가기", action: onBack).buttonStyle(NativeQuietButtonStyle())
            }
            VStack(alignment: .leading, spacing: 20) {
                ForEach(NativePreviewPresentation.helpSteps) { step in
                    NativeStep(number: step.number, title: step.title, detail: step.detail)
                }
            }.padding(24).nativePanel()
            VStack(alignment: .leading, spacing: 10) {
                Text("알아두기").font(.system(size: 14, weight: .semibold))
                ForEach(NativePreviewPresentation.helpNoticeParagraphs, id: \.self) { paragraph in
                    Text(paragraph).lineSpacing(3)
                }
            }.font(.system(size: 12.5)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading).padding(22).nativePanel()
            Text(verbatim: "미리보기 · \(versionText)").font(.system(size: 11, design: .monospaced)).foregroundStyle(.tertiary)
        }
    }
}

struct NativeDiscoveryCard: View {
    let localName: String
    @ObservedObject var enrollment: EnrollmentModel
    let discoveryTitle: String
    let showBackToSaved: Bool
    let onBackToSaved: () -> Void
    let onSelect: (EnrollmentCandidate) -> Void
    let onFind: () -> Void
    let onShowHelp: () -> Void

    var body: some View {
        VStack(spacing: 22) {
            NativeDeviceCanvasHero(
                localName: localName,
                remoteName: enrollment.candidates.first?.name ?? "Windows PC",
                mood: enrollment.phase == .failed ? .attention : enrollment.busy ? .connecting : .ready
            )
            VStack(spacing: 6) {
                Text(enrollment.candidates.isEmpty ? discoveryTitle : "어느 PC에 연결할까요?")
                    .font(.system(size: 20, weight: .bold)).multilineTextAlignment(.center)
                if enrollment.candidates.isEmpty && enrollment.phase != .discovering {
                    Text("Windows PC에서 Knot을 열고 화면 공유를 시작하세요.")
                        .font(.system(size: 13.5)).foregroundStyle(.secondary).multilineTextAlignment(.center)
                }
            }
            if !enrollment.candidates.isEmpty {
                VStack(spacing: 8) {
                    ForEach(enrollment.candidates) { candidate in
                        Button { onSelect(candidate) } label: {
                            HStack(spacing: 12) {
                                Image(systemName: "desktopcomputer").font(.system(size: 18)).foregroundStyle(NativeStyle.teal).frame(width: 28)
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(verbatim: candidate.name).font(.system(size: 14.5, weight: .semibold)).lineLimit(1)
                                    Text(verbatim: candidate.address).font(.system(size: 12, design: .monospaced)).foregroundStyle(.secondary)
                                }
                                Spacer(minLength: 8)
                                Image(systemName: "chevron.right").font(.system(size: 12, weight: .semibold)).foregroundStyle(.secondary)
                            }.padding(14).contentShape(Rectangle())
                        }.buttonStyle(.plain).disabled(enrollment.busy)
                            .background(NativeStyle.canvas, in: RoundedRectangle(cornerRadius: 11, style: .continuous))
                            .overlay { RoundedRectangle(cornerRadius: 11, style: .continuous).strokeBorder(NativeStyle.border, lineWidth: 1) }
                            .accessibilityLabel("\(candidate.name), \(candidate.address), 이 PC 선택")
                            .accessibilityHint("선택하면 번호 입력으로 넘어가요.")
                    }
                }
            }
            if enrollment.phase == .failed || enrollment.hasSearched || enrollment.busy {
                HStack(spacing: 8) {
                    if enrollment.busy { ProgressView().controlSize(.small) }
                    else if enrollment.phase == .failed { Image(systemName: "exclamationmark.circle").foregroundStyle(.orange) }
                    Text(enrollment.status).font(.system(size: 12.5))
                        .foregroundStyle(enrollment.phase == .failed ? Color.orange : Color.secondary)
                        .multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
                }.accessibilityElement(children: .combine)
            }
            HStack(spacing: 10) {
                if showBackToSaved {
                    Button("저장한 PC", action: onBackToSaved).buttonStyle(NativeQuietButtonStyle())
                }
                if enrollment.busy {
                    Button("취소") { enrollment.cancel() }.buttonStyle(NativeQuietButtonStyle())
                } else {
                    Button(action: onFind) {
                        Label(enrollment.hasSearched || enrollment.phase == .failed ? "다시 찾기" : "주변 PC 찾기", systemImage: "magnifyingglass")
                    }.buttonStyle(NativePrimaryButtonStyle())
                }
            }
            Button("연결 방법 보기", action: onShowHelp).buttonStyle(.plain).font(.system(size: 12)).foregroundStyle(.secondary)
        }.padding(28).nativePanel()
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
        VStack(alignment: .leading, spacing: 20) {
            HStack(alignment: .center) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(verbatim: candidate.name).font(.system(size: 20, weight: .bold)).lineLimit(1)
                    Text(verbatim: candidate.address).font(.system(size: 12.5, design: .monospaced)).foregroundStyle(.secondary).textSelection(.enabled)
                }
                Spacer(minLength: 12)
                Button("다른 PC", action: onChangePC).buttonStyle(NativeQuietButtonStyle())
            }
            VStack(alignment: .leading, spacing: 10) {
                Text("PC에 보이는 8자리 번호를 입력해 주세요").font(.system(size: 14, weight: .semibold))
                SecureField("0000 0000", text: $enrollment.code)
                    .font(.system(size: 26, weight: .semibold, design: .monospaced)).textFieldStyle(.plain)
                    .multilineTextAlignment(.center)
                    .padding(.vertical, 14).padding(.horizontal, 16)
                    .background(NativeStyle.canvas, in: RoundedRectangle(cornerRadius: 11, style: .continuous))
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
        }.padding(28).nativePanel()
    }
}

struct NativeStorageWarningBanner: View {
    let message: String
    let isAuthorizing: Bool
    let onAuthorize: () -> Void
    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: "exclamationmark.triangle").foregroundStyle(.orange).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 6) {
                Text("PC를 저장하지 못했어요").font(.system(size: 13.5, weight: .semibold))
                Text(message).font(.system(size: 12.5)).foregroundStyle(.secondary)
                    .lineSpacing(3).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
            }
            Spacer(minLength: 8)
            Button(isAuthorizing ? "확인 중…" : "키체인 접근 허용", action: onAuthorize)
                .buttonStyle(NativeQuietButtonStyle()).disabled(isAuthorizing)
                .accessibilityHint("macOS가 접근 확인을 요청할 수 있어요. 허용 여부는 직접 선택해요.")
        }.frame(maxWidth: .infinity, alignment: .leading).padding(16).nativePanel()
    }
}

struct NativeFailurePanel: View {
    let message: String
    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: "exclamationmark.triangle").font(.system(size: 16)).foregroundStyle(.orange)
            VStack(alignment: .leading, spacing: 5) {
                Text("연결을 확인해 주세요").font(.system(size: 13.5, weight: .semibold))
                Text(message).font(.system(size: 12.5)).foregroundStyle(.secondary)
                    .lineSpacing(3).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            }
        }.frame(maxWidth: .infinity, alignment: .leading).padding(16).nativePanel()
    }
}
