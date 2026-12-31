// SPDX-License-Identifier: GPL-3.0-only
import Testing
@testable import KnotNativePreview

@Suite struct PreviewWindowPresentationTests {
    @Test @MainActor func phaseTitlePrioritizesReconnectApprovalAndEnrollmentStates() {
        #expect(NativePreviewPresentation.phaseTitle(
            sessionPhase: .idle, hasPendingReconnect: true, numberAuthorized: false,
            active: false, enrollmentPhase: .idle, enrollmentBusy: false) == "재연결 준비 중")
        #expect(NativePreviewPresentation.phaseTitle(
            sessionPhase: .approval, hasPendingReconnect: false, numberAuthorized: true,
            active: true, enrollmentPhase: .idle, enrollmentBusy: false) == "화면 준비 중")
        #expect(NativePreviewPresentation.phaseTitle(
            sessionPhase: .idle, hasPendingReconnect: false, numberAuthorized: false,
            active: false, enrollmentPhase: .discovering, enrollmentBusy: true) == "PC 찾는 중")
        #expect(NativePreviewPresentation.phaseTitle(
            sessionPhase: .idle, hasPendingReconnect: false, numberAuthorized: false,
            active: false, enrollmentPhase: .authenticating, enrollmentBusy: true) == "번호 확인 중")
        #expect(NativePreviewPresentation.phaseTitle(
            sessionPhase: .idle, hasPendingReconnect: false, numberAuthorized: false,
            active: false, enrollmentPhase: .failed, enrollmentBusy: false) == "연결 확인 필요")
    }

    @Test func connectionStepAndDiscoveryTitleTrackSearchState() {
        #expect(NativePreviewPresentation.connectionStep(hasSelected: false, hasCandidates: false) == 1)
        #expect(NativePreviewPresentation.connectionStep(hasSelected: false, hasCandidates: true) == 2)
        #expect(NativePreviewPresentation.connectionStep(hasSelected: true, hasCandidates: true) == 3)

        #expect(NativePreviewPresentation.discoveryTitle(
            enrollmentPhase: .discovering, hasCandidates: false, hasSearched: false) == "주변 Windows PC를 찾고 있어요")
        #expect(NativePreviewPresentation.discoveryTitle(
            enrollmentPhase: .idle, hasCandidates: true, hasSearched: true) == "연결할 Windows PC를 선택하세요")
        #expect(NativePreviewPresentation.discoveryTitle(
            enrollmentPhase: .failed, hasCandidates: false, hasSearched: true) == "연결 준비를 확인해주세요")
        #expect(NativePreviewPresentation.discoveryTitle(
            enrollmentPhase: .idle, hasCandidates: false, hasSearched: true) == "공유 중인 PC가 보이지 않아요")
        #expect(NativePreviewPresentation.discoveryTitle(
            enrollmentPhase: .idle, hasCandidates: false, hasSearched: false) == "먼저 Windows에서 공유를 시작하세요")
    }

    @Test func audioControlMapsAllStatesAndHelpMetadataIsComplete() {
        let playing = NativePreviewPresentation.audioControl(state: .playing, muted: false, status: "ok")
        #expect(playing.title == "음소거" && playing.symbol == "speaker.wave.2" && playing.isEnabled)
        let muted = NativePreviewPresentation.audioControl(state: .playing, muted: true, status: "muted")
        #expect(muted.title == "소리 켜기" && muted.symbol == "speaker.slash" && muted.isEnabled)
        let unavailable = NativePreviewPresentation.audioControl(state: .unavailable, muted: false, status: "err")
        #expect(unavailable.title == "소리 다시 연결" && unavailable.isEnabled && unavailable.guidance.contains("Windows 재생 소리"))
        let connecting = NativePreviewPresentation.audioControl(state: .connecting, muted: false, status: "connecting")
        #expect(connecting.title == "소리 연결 중" && !connecting.isEnabled)
        let stopped = NativePreviewPresentation.audioControl(state: .stopped, muted: false, status: "off")
        #expect(stopped.title == "소리 꺼짐" && !stopped.isEnabled)

        #expect(NativePreviewPresentation.helpSteps.count == 3)
        #expect(NativePreviewPresentation.helpNoticeParagraphs.count == 6)
    }
}
