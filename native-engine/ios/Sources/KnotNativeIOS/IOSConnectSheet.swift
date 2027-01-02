// SPDX-License-Identifier: GPL-3.0-only
import KnotNativeCore
import SwiftUI

/// Every way to reach a computer for the first time: one found nearby or a typed
/// address, both with its 8-digit number, and the long code of a Windows host.
struct IOSConnectSheet: View {
    @ObservedObject var model: IOSViewerModel
    @ObservedObject private var pairing: IOSPairingModel
    @Environment(\.dismiss) private var dismiss
    @State private var longCode = ""
    @FocusState private var editsNumber: Bool

    init(model: IOSViewerModel) { self.model = model; pairing = model.pairing }

    var body: some View {
        NavigationStack {
            Form {
                nearby
                direct
                number
                legacy
            }
            .scrollContentBackground(.hidden).background(IOSStyle.canvas)
            .scrollDismissesKeyboard(.interactively)
            .navigationTitle("새 연결").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("취소") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("연결") { model.connectNumber(); dismiss() }.disabled(pairing.request == nil)
                }
            }
        }
        .tint(IOSStyle.accent)
        .task { pairing.find() }
        .onDisappear { pairing.stop(); pairing.code = ""; model.clearReview() }
    }

    // MARK: 8-digit number

    private var nearby: some View {
        Section {
            ForEach(pairing.hosts) { host in row(host) }
            if pairing.isSearching {
                HStack(spacing: 12) { ProgressView(); Text("공유 중인 컴퓨터를 찾고 있어요…").foregroundStyle(.secondary) }
            } else {
                Button("다시 찾기", systemImage: "arrow.clockwise") { pairing.find() }
            }
        } header: { Text("주변 컴퓨터") } footer: {
            Text(pairing.hint ?? "Mac이나 Windows PC의 Knot에서 화면 공유를 시작하면 여기에 나타나요.")
        }
        .listRowBackground(IOSStyle.surface)
    }

    private func row(_ host: EnrollmentCandidate) -> some View {
        let isSelected = pairing.selectedID == host.id
        return Button { pairing.select(host.id); editsNumber = true } label: {
            HStack(spacing: 12) {
                Image(systemName: "display").foregroundStyle(IOSStyle.accent)
                VStack(alignment: .leading, spacing: 2) {
                    Text(host.name).foregroundStyle(IOSStyle.ink).lineLimit(1)
                    Text(host.address).font(.footnote.monospacedDigit()).foregroundStyle(Color.secondary)
                }
                Spacer()
                if isSelected { Image(systemName: "checkmark").fontWeight(.semibold).foregroundStyle(IOSStyle.accent) }
            }
            .contentShape(.rect)
        }
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private var direct: some View {
        Section {
            TextField("192.168.0.10", text: $pairing.address)
                .keyboardType(.numbersAndPunctuation).textInputAutocapitalization(.never).autocorrectionDisabled()
                .font(.body.monospacedDigit()).accessibilityLabel("컴퓨터의 IPv4 주소")
        } header: { Text("주소로 연결") } footer: { Text("목록에 없으면 컴퓨터의 내부 IP나 Tailscale 주소를 입력하세요.") }
        .listRowBackground(IOSStyle.surface)
    }

    private var number: some View {
        Section {
            TextField("0000 0000", text: $pairing.code)
                .keyboardType(.numberPad).focused($editsNumber)
                .font(.title2.weight(.semibold).monospacedDigit()).accessibilityLabel("8자리 번호")
            Toggle("이 기기 등록 (자동 재연결)", isOn: $pairing.remembers)
        } header: { Text("8자리 번호") } footer: {
            Text(pairing.remembers ? "컴퓨터에 보이는 번호를 입력하세요. 등록하면 다음부터 번호 없이 연결해요."
                 : "컴퓨터에 보이는 번호를 입력하세요. 이번 한 번만 연결해요.")
        }
        .listRowBackground(IOSStyle.surface)
    }

    // MARK: Long code

    private var legacy: some View {
        Section {
            DisclosureGroup("긴 연결 코드 사용 (Windows)") {
                SecureField("knot-native:v1:…", text: $longCode)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                    .onChange(of: longCode) { _, next in model.review(next) }
                PasteButton(payloadType: String.self) { texts in
                    Task { @MainActor in longCode = texts.first ?? "" }
                }
                if let target = model.target {
                    LabeledContent("주소", value: target.address)
                    VStack(alignment: .leading, spacing: 6) {
                        Text("인증서 지문")
                        Text(target.pin).font(.footnote.monospaced()).foregroundStyle(.secondary).textSelection(.enabled)
                    }
                    Button("이 코드로 연결") { model.connectReviewed(); dismiss() }
                } else if !longCode.isEmpty {
                    Text("연결 코드를 확인할 수 없어요. 호스트에서 새 코드를 만들어 주세요.").font(.footnote).foregroundStyle(.secondary)
                }
            }
        } footer: { Text("한 번만 쓸 수 있고 저장하지 않아요. 호스트 화면의 지문과 같은지 확인한 뒤 연결하세요.") }
        .listRowBackground(IOSStyle.surface)
    }
}
