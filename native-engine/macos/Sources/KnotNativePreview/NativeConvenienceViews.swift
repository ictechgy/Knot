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

struct NativeSidebarView: View {
    let versionText: String
    let diagnosticVersion: String
    @Binding var showingHelp: Bool
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 11) {
                NativeBrandMark(size: 38)
                VStack(alignment: .leading, spacing: 3) {
                    Text("Knot").font(.system(size: 24, weight: .semibold))
                    Text("Native Preview").font(.system(size: 11)).foregroundStyle(.secondary)
                    Text(versionText)
                        .font(.system(size: 10, design: .monospaced)).foregroundStyle(.secondary)
                        .textSelection(.enabled)
                        .accessibilityLabel("실행 중인 앱 버전: \(diagnosticVersion)")
                }
            }.padding(.horizontal, 22).padding(.top, 30).padding(.bottom, 36)
            sidebarButton("원격 데스크톱", symbol: "display", selected: !showingHelp) { showingHelp = false }
            sidebarButton("연결 안내", symbol: "questionmark.circle", selected: showingHelp) { showingHelp = true }
            Spacer()
            VStack(alignment: .leading, spacing: 10) {
                Label("내 기기는 한 번 등록", systemImage: "lock.shield").font(.system(size: 12, weight: .medium))
                Text("등록은 직접 선택해요.\n저장한 기기는 언제든 해제해요.")
                    .font(.system(size: 12)).foregroundStyle(.secondary).lineSpacing(4)
                Divider().padding(.vertical, 5)
                Text("컴퓨터를 잇다.\n작업을 이어가다.")
                    .font(.system(size: 12)).foregroundStyle(.secondary).lineSpacing(4)
            }.padding(22)
        }.frame(width: 220).frame(maxHeight: .infinity).background(NativeStyle.rail)
    }
    private func sidebarButton(_ title: String, symbol: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 10) {
                Image(systemName: symbol).font(.system(size: 15)).frame(width: 22)
                Text(title).font(.system(size: 13, weight: selected ? .semibold : .regular))
                Spacer()
            }.foregroundStyle(selected ? Color.blue : Color.primary.opacity(0.75))
                .padding(.horizontal, 12).frame(height: 40)
                .background(selected ? Color.blue.opacity(0.09) : .clear, in: RoundedRectangle(cornerRadius: 8))
                .contentShape(Rectangle())
        }.buttonStyle(.plain).accessibilityValue(selected ? "선택됨" : "")
            .padding(.horizontal, 12).padding(.bottom, 4)
    }
}

struct NativeConnectionProgressBar: View {
    let step: Int
    var body: some View {
        HStack(spacing: 12) {
            progressStep(1, "주변 PC 찾기")
            Image(systemName: "chevron.right").font(.system(size: 10)).foregroundStyle(.tertiary).accessibilityHidden(true)
            progressStep(2, "PC 선택")
            Image(systemName: "chevron.right").font(.system(size: 10)).foregroundStyle(.tertiary).accessibilityHidden(true)
            progressStep(3, "번호 입력")
        }.accessibilityElement(children: .contain).accessibilityLabel("연결 순서 · 현재 \(step)단계")
    }
    private func progressStep(_ number: Int, _ title: String) -> some View {
        let current = number == step
        let complete = number < step
        return HStack(spacing: 7) {
            Image(systemName: complete ? "checkmark.circle.fill" : "\(number).circle\(current ? ".fill" : "")")
                .font(.system(size: 16)).accessibilityHidden(true)
            Text(title).font(.system(size: 12, weight: current ? .semibold : .regular))
        }.foregroundStyle(current || complete ? Color.blue : Color.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityElement(children: .combine)
            .accessibilityLabel("\(number)단계 \(title) · \(complete ? "완료" : current ? "현재 단계" : "다음 단계")")
    }
}

struct NativeSavedDevicesCard: View {
    let devices: [SavedNativeDevice]
    let onConnect: (String) -> Void
    let onForget: (String) -> Void
    @State private var deviceToForget: SavedNativeDevice?
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("내 PC", systemImage: "desktopcomputer").font(.headline)
            ForEach(devices) { device in
                HStack {
                    VStack(alignment: .leading) { Text(device.name); Text(device.address).font(.caption).foregroundStyle(.secondary) }
                    Spacer()
                    Button("연결") { onConnect(device.id) }.buttonStyle(.borderedProminent)
                    Button("등록 해제", role: .destructive) { deviceToForget = device }
                }
            }
        }.padding(20).nativePanel()
            .confirmationDialog("PC 등록을 해제할까요?", isPresented: Binding(get: { deviceToForget != nil }, set: { if !$0 { deviceToForget = nil } }), presenting: deviceToForget) { device in
                Button("등록 해제", role: .destructive) { onForget(device.id); deviceToForget = nil }
                Button("취소", role: .cancel) { deviceToForget = nil }
            } message: { device in
                Text("\(device.name)의 저장된 연결을 해제해요. 다시 등록하려면 Windows의 새 8자리 번호가 필요해요.")
            }
    }
}

struct NativeInvitationInputCard: View {
    @Binding var secret: String
    let onReview: () -> Void
    var body: some View {
        VStack(alignment: .leading, spacing: 22) {
            HStack(alignment: .top, spacing: 15) {
                Image(systemName: "desktopcomputer").font(.system(size: 28, weight: .light))
                    .foregroundStyle(.blue).frame(width: 54, height: 54)
                    .background(.blue.opacity(0.07), in: RoundedRectangle(cornerRadius: 12))
                VStack(alignment: .leading, spacing: 7) {
                    Text("작업할 PC를 연결하세요").font(.system(size: 19, weight: .semibold))
                    Text("Windows의 Knot에서 연결 코드를 복사해 주세요.")
                        .font(.system(size: 13)).foregroundStyle(.secondary)
                }.padding(.top, 4)
            }
            VStack(alignment: .leading, spacing: 8) {
                Text("연결 코드").font(.system(size: 12, weight: .medium))
                SecureField("knot-native:v1:…", text: $secret)
                    .font(.system(size: 14, design: .monospaced)).textFieldStyle(.plain)
                    .padding(12).background(NativeStyle.canvas, in: RoundedRectangle(cornerRadius: 7))
                    .overlay { RoundedRectangle(cornerRadius: 7).strokeBorder(NativeStyle.border, lineWidth: 1) }
                    .accessibilityLabel("Windows에서 복사한 연결 코드")
                    .onSubmit(onReview)
            }
            HStack(spacing: 16) {
                Label("생성 후 2분 · 1회 연결", systemImage: "clock")
                    .font(.system(size: 12)).foregroundStyle(.secondary)
                Spacer()
                Button(action: onReview) { Label("코드 확인", systemImage: "arrow.right").padding(.horizontal, 8).padding(.vertical, 3) }
                    .buttonStyle(.borderedProminent).controlSize(.large).disabled(secret.isEmpty)
            }
        }.padding(26).nativePanel()
    }
}

struct NativeTargetReviewCard: View {
    let target: NativeTarget
    let onClear: () -> Void
    let onConnect: () -> Void
    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            HStack(spacing: 14) {
                Image(systemName: "desktopcomputer").font(.system(size: 28, weight: .light)).foregroundStyle(.blue)
                    .frame(width: 54, height: 54).background(.blue.opacity(0.07), in: RoundedRectangle(cornerRadius: 12))
                VStack(alignment: .leading, spacing: 5) {
                    Text("연결할 PC를 확인하세요").font(.system(size: 18, weight: .semibold))
                    Text(verbatim: "\(target.address):\(target.port)").font(.system(size: 15, design: .monospaced)).textSelection(.enabled)
                }
            }
            Divider()
            VStack(alignment: .leading, spacing: 9) {
                Label("인증서 지문 · SHA-256", systemImage: "key.horizontal").font(.system(size: 12, weight: .medium))
                Text(String(target.pin.prefix(32)) + "\n" + String(target.pin.suffix(32)))
                    .font(.system(size: 13, design: .monospaced)).lineSpacing(5).textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading).padding(14)
                    .background(NativeStyle.canvas, in: RoundedRectangle(cornerRadius: 7))
                Text("Windows의 공유 화면에 표시된 값과 같은지 확인하세요.")
                    .font(.system(size: 12)).foregroundStyle(.secondary)
            }
            HStack {
                Button("다른 코드 입력", action: onClear)
                Spacer()
                Button(action: onConnect) { Label("이 PC에 연결", systemImage: "arrow.right").padding(.horizontal, 8).padding(.vertical, 3) }
                    .buttonStyle(.borderedProminent).controlSize(.large)
            }
        }.padding(26).nativePanel()
    }
}

struct NativeHelpPageView: View {
    let onBack: () -> Void
    var body: some View {
        Group {
            VStack(alignment: .leading, spacing: 9) {
                Text("처음 연결하기").font(.system(size: 28, weight: .bold))
                Text("계정이나 웹 PIN 없이 두 컴퓨터를 연결해요.").font(.system(size: 14)).foregroundStyle(.secondary)
            }
            VStack(alignment: .leading, spacing: 26) {
                ForEach(NativePreviewPresentation.helpSteps) { step in
                    NativeStep(number: step.number, title: step.title, detail: step.detail)
                }
            }.padding(26).nativePanel()
            VStack(alignment: .leading, spacing: 14) {
                Label("이번 미리보기에서", systemImage: "info.circle").font(.system(size: 15, weight: .semibold))
                ForEach(NativePreviewPresentation.helpNoticeParagraphs, id: \.self) { paragraph in
                    Text(paragraph)
                }
            }.font(.system(size: 13)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading).padding(22).nativePanel()
            Button("연결 화면으로 돌아가기", action: onBack).buttonStyle(.borderedProminent).controlSize(.large)
            Label("실기기 품질과 정식 서명은 추가 검증이 필요한 실험판이에요.", systemImage: "flask")
                .font(.system(size: 12)).foregroundStyle(.secondary)
        }
    }
}

struct NativeDiscoveryCard: View {
    @ObservedObject var enrollment: EnrollmentModel
    let discoveryTitle: String
    let onSelect: (EnrollmentCandidate) -> Void
    let onFind: () -> Void
    let onShowHelp: () -> Void
    var body: some View {
        VStack(alignment: .leading, spacing: 22) {
            HStack(alignment: .top, spacing: 14) {
                Image(systemName: "desktopcomputer").font(.system(size: 28, weight: .light))
                    .foregroundStyle(.blue).frame(width: 50, height: 50)
                    .background(.blue.opacity(0.07), in: RoundedRectangle(cornerRadius: 10))
                VStack(alignment: .leading, spacing: 7) {
                    Text(discoveryTitle).font(.system(size: 19, weight: .semibold))
                    Text(enrollment.candidates.isEmpty ? "Windows PC와 이 Mac에 Knot Native Preview가 필요해요." : "Windows에 표시된 PC 이름·주소와 비교하고 선택해주세요.")
                        .font(.system(size: 13)).foregroundStyle(.secondary)
                }
            }
            if !enrollment.candidates.isEmpty {
                VStack(spacing: 8) {
                    ForEach(enrollment.candidates) { candidate in
                        Button { onSelect(candidate) } label: {
                            HStack(spacing: 12) {
                                Image(systemName: "desktopcomputer").font(.system(size: 20)).foregroundStyle(.blue).frame(width: 30)
                                VStack(alignment: .leading, spacing: 5) {
                                    Text(verbatim: candidate.name).font(.system(size: 14, weight: .semibold)).lineLimit(1)
                                    Text(verbatim: candidate.address).font(.system(size: 12, design: .monospaced)).foregroundStyle(.secondary)
                                }
                                Spacer(minLength: 8)
                                Label("선택", systemImage: "chevron.right").font(.system(size: 12, weight: .medium)).foregroundStyle(.blue)
                            }.padding(14).contentShape(Rectangle())
                        }.buttonStyle(.plain).disabled(enrollment.busy)
                            .background(NativeStyle.canvas, in: RoundedRectangle(cornerRadius: 8))
                            .overlay { RoundedRectangle(cornerRadius: 8).strokeBorder(NativeStyle.border, lineWidth: 1) }
                            .accessibilityLabel("\(candidate.name), \(candidate.address), 이 PC 선택")
                            .accessibilityHint("인증 전 PC 정보예요. 선택 후 Windows의 8자리 번호를 입력해요.")
                    }
                }
                Text("PC 이름과 주소는 아직 인증되지 않은 정보예요. 다음 단계에서 해당 Windows의 번호로 연결을 확인해요.")
                    .font(.system(size: 12)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            } else if enrollment.phase != .discovering {
                VStack(alignment: .leading, spacing: 18) {
                    NativeStep(number: 1, title: "Windows에서 Knot 열기", detail: "‘화면 공유 시작’을 누르세요. Windows에 8자리 번호가 나타나요.")
                    NativeStep(number: 2, title: "이 Mac에서 PC 찾고 선택하기", detail: "아래 버튼으로 같은 Wi-Fi의 PC를 찾으세요. 번호는 PC를 고른 다음 입력해요.")
                }
            }
            if enrollment.phase == .failed || enrollment.hasSearched || enrollment.busy {
                HStack(alignment: .top, spacing: 10) {
                    if enrollment.busy { ProgressView().controlSize(.small) }
                    else if enrollment.phase == .failed { Image(systemName: "exclamationmark.circle").foregroundStyle(.orange) }
                    Text(enrollment.status).font(.system(size: 12))
                        .foregroundStyle(enrollment.phase == .failed ? Color.orange : Color.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }.accessibilityElement(children: .combine)
            }
            HStack(spacing: 12) {
                if enrollment.busy {
                    Button("찾기 취소") { enrollment.cancel() }.buttonStyle(.bordered)
                } else {
                    Button(action: onFind) {
                        Label(enrollment.hasSearched || enrollment.phase == .failed ? "다시 찾기" : "주변 PC 찾기", systemImage: "magnifyingglass")
                            .padding(.horizontal, 6).padding(.vertical, 3)
                    }.buttonStyle(.borderedProminent).controlSize(.large)
                }
                Spacer()
                Button("처음 연결하는 방법", action: onShowHelp).buttonStyle(.link)
            }
        }.padding(26).nativePanel()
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
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 6) {
                    Label("선택한 Windows PC", systemImage: "desktopcomputer").font(.system(size: 12, weight: .medium)).foregroundStyle(.secondary)
                    Text(verbatim: candidate.name).font(.system(size: 19, weight: .semibold)).lineLimit(1)
                    Text(verbatim: candidate.address).font(.system(size: 13, design: .monospaced)).textSelection(.enabled)
                }
                Spacer(minLength: 12)
                Button("다른 PC 선택", action: onChangePC).buttonStyle(.bordered)
            }
            Divider()
            VStack(alignment: .leading, spacing: 9) {
                Text("이 Windows에 표시된 8자리 번호").font(.system(size: 17, weight: .semibold))
                Text("선택한 PC의 Knot 공유 화면을 보세요. 번호를 입력하면 화면 연결을 확인해요.")
                    .font(.system(size: 13)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                SecureField("숫자 8자리", text: $enrollment.code)
                    .font(.system(size: 24, design: .monospaced)).textFieldStyle(.plain)
                    .padding(14).background(NativeStyle.canvas, in: RoundedRectangle(cornerRadius: 7))
                    .overlay { RoundedRectangle(cornerRadius: 7).strokeBorder(codeFocused.wrappedValue ? Color.blue : NativeStyle.border, lineWidth: 1) }
                    .accessibilityLabel("선택한 Windows에 표시된 8자리 연결 번호")
                    .focused(codeFocused).disabled(enrollment.busy).onSubmit(onConnect)
            }
            Toggle("내 PC로 등록 · 다음에는 번호 없이 연결", isOn: $rememberThisPC).disabled(enrollment.busy)
            HStack(alignment: .center, spacing: 12) {
                if enrollment.busy { ProgressView().controlSize(.small) }
                Text(enrollment.phase == .failed || enrollment.busy ? enrollment.status : "번호는 2분 동안 한 번만 사용할 수 있어요.")
                    .font(.system(size: 12)).foregroundStyle(enrollment.phase == .failed ? Color.orange : Color.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 12)
                if enrollment.busy {
                    Button("취소", action: onChangePC).buttonStyle(.bordered)
                } else {
                    Button(action: onConnect) {
                        Label("이 PC에 연결", systemImage: "arrow.right").padding(.horizontal, 6).padding(.vertical, 3)
                    }.buttonStyle(.borderedProminent).controlSize(.large)
                        .disabled((try? EnrollmentWire.password(enrollment.code)) == nil)
                }
            }
            Text("이름·주소는 인증 전 정보예요. 번호를 아는 Mac 한 대에 Windows에 표시한 공유 범위가 허용돼요. 번호가 만료됐다면 Windows에서 공유를 다시 시작하세요.")
                .font(.system(size: 11)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }.padding(26).nativePanel()
    }
}

struct NativeStorageWarningBanner: View {
    let message: String
    let isAuthorizing: Bool
    let onAuthorize: () -> Void
    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: "exclamationmark.triangle").foregroundStyle(.orange)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 8) {
                Text("자동 재연결 등록을 확인해 주세요").font(.system(size: 13, weight: .semibold))
                Text(message).font(.system(size: 12)).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
            }
            Spacer(minLength: 8)
            Button(isAuthorizing ? "접근 확인 중…" : "키체인 접근 허용", action: onAuthorize)
                .buttonStyle(.bordered).disabled(isAuthorizing)
                .accessibilityHint("macOS가 접근 확인을 요청할 수 있어요. 허용 여부는 직접 선택해요.")
        }.frame(maxWidth: .infinity, alignment: .leading).padding(16).nativePanel()
    }
}

struct NativeFailurePanel: View {
    let message: String
    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: "exclamationmark.triangle").font(.system(size: 18)).foregroundStyle(.orange)
            VStack(alignment: .leading, spacing: 7) {
                Text("연결을 확인해 주세요").font(.system(size: 14, weight: .semibold))
                Text(message).font(.system(size: 13)).foregroundStyle(.secondary)
                    .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            }
        }.frame(maxWidth: .infinity, alignment: .leading).padding(18).nativePanel()
    }
}
