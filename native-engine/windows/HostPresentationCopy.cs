// SPDX-License-Identifier: GPL-3.0-only
using System;

namespace Knot.NativePreview
{
    internal sealed class HostHelpStep
    {
        internal readonly string Title, Description;
        internal HostHelpStep(string title, string description) { Title = title; Description = description; }
    }

    internal sealed class HostPresentationCopy
    {
        internal readonly bool Idle, NumberReady;
        internal readonly string Privacy, Badge, Step, Title, Description, ShareButtonText;
        internal readonly string FormattedEnrollmentCode, EnrollmentAccessibleName;
        internal readonly string ShareScopeText, FileFolderValue, FileFolderHint;

        internal static readonly HostHelpStep[] HelpSteps = new HostHelpStep[]
        {
            new HostHelpStep("01  Windows에서 공유 시작",
                "‘화면 공유 시작’을 누르면 8자리 번호가 나타나요. Mac과 같은 Wi-Fi 또는 Tailscale에 연결되어 있어야 해요."),
            new HostHelpStep("02  Mac에서 이 PC 선택",
                "Mac에서 ‘주변 PC 찾기’를 눌러 이 PC를 고르세요. 자동 검색이 안 되면 ‘주소로 찾기’에 이 PC의 IP를 입력하세요."),
            new HostHelpStep("03  8자리 번호 입력",
                "화면에 표시된 8자리 번호를 Mac에 입력하면 바로 연결돼요. 번호는 2분 동안 한 번만 사용할 수 있어요."),
            new HostHelpStep("파일·폴더 주고받기",
                "Mac의 ‘파일’이나 드래그 앤 드롭으로 공유 폴더의 파일을 옮길 수 있어요. 최대 8GiB까지 원본을 유지해 복사해요.")
        };

        internal const string LegacyHelpNotice = "긴 연결코드(호환 모드)는 Mac에 코드를 붙여 넣은 뒤 Windows에서 직접 허용해 연결해요.";
        internal const string ScopeNotice = "번호는 2분·1회용이며, Mac에서 PC를 저장하면 다음부터 번호 없이 다시 연결돼요.\r\n\r\n지원 환경: 로그인된 Windows 11 SDR 기본 화면과 하드웨어 H.264 인코더. HDR·다중 모니터·잠금 화면 원격 제어는 아직 지원하지 않아요.\r\n\r\n소리 공유를 켜면 Windows 재생 소리만 전달해요(마이크 제외). 연결이 끝난 뒤 키가 눌린 것처럼 남으면 해당 키를 한 번 눌러 주세요.";

        private HostPresentationCopy(bool idle, bool numberReady, string privacy, string badge, string step, string title,
            string description, string shareButtonText, string formattedCode, string accessibleCode,
            string shareScopeText, string fileFolderValue, string fileFolderHint)
        {
            Idle = idle; NumberReady = numberReady; Privacy = privacy; Badge = badge; Step = step;
            Title = title; Description = description; ShareButtonText = shareButtonText;
            FormattedEnrollmentCode = formattedCode; EnrollmentAccessibleName = accessibleCode;
            ShareScopeText = shareScopeText; FileFolderValue = fileFolderValue; FileFolderHint = fileFolderHint;
        }

        internal static string NetworkSummary(AdapterChoice selected)
        {
            if (selected == null) return "사용 가능한 연결 경로가 없어요";
            return selected.FriendlyName + "  ·  " + selected.Address + (selected.IsOverlay ? "  ·  Tailscale" : "");
        }

        internal static string HostIdentityText(string advertisedName, AdapterChoice selected)
        {
            return advertisedName + "\r\n" + (selected == null ? "연결 주소 없음" : selected.Address.ToString());
        }

        internal static string ReadBuildVersion(Func<NativeUpdateConfiguration> readConfiguration)
        {
            try { NativeUpdateConfiguration config = readConfiguration(); return config == null ? null : config.Version; }
            catch (System.IO.InvalidDataException) { return null; }
            catch (System.IO.IOException) { return null; }
            catch (FormatException) { return null; }
        }

        internal static HostPresentationCopy Build(HostViewSnapshot view, string rawEnrollmentCode,
            bool allowFiles, bool allowAudio, bool certificateRenewal, bool certificateConversion,
            string fileRootName, string fileRootPath, string rawFileStatus)
        {
            bool idle = view.Phase == HostViewPhase.Idle || view.Phase == HostViewPhase.Stopped || view.Phase == HostViewPhase.Failed;
            string privacy = PreviewCopy.Privacy(view.EnrollmentMode, allowFiles);
            if (allowAudio) privacy += " Windows 재생 소리도 포함해요. 마이크는 공유하지 않아요.";
            string badge = "●  " + PreviewCopy.Phase(view.Phase);
            string step = view.Phase == HostViewPhase.Failed ? "공유 준비 확인" : idle ? "01  화면 공유" : view.Phase == HostViewPhase.Invitation ? "02  Mac에 코드 보내기" : "03  연결 확인";
            string title = view.Phase == HostViewPhase.Failed ? "공유 준비를 확인해주세요" : view.Phase == HostViewPhase.Stopped ? "새 코드로 다시 연결하세요" : idle ? "Mac에서 이 화면을 사용하세요" : view.Phase == HostViewPhase.Invitation ? "연결 코드를 Mac에 보내세요" : view.Phase == HostViewPhase.Request ? "이 Mac의 연결을 허용할까요?" : view.Phase == HostViewPhase.Sharing ? "Windows 화면을 전송하고 있어요" : view.Phase == HostViewPhase.Stopping ? "화면 공유를 마치고 있어요" : "Windows 화면을 준비하고 있어요";
            string description = view.Phase == HostViewPhase.Failed ? view.Status : view.Phase == HostViewPhase.Stopped ? "이전 연결의 권한은 끝났어요.\r\n공유를 시작하면 새 연결 코드가 만들어져요." : idle ? "공유를 시작하면 연결 코드가 만들어져요.\r\nMac에서 코드를 확인한 뒤 이 PC에서 연결을 허용해주세요." : view.Phase == HostViewPhase.Invitation ? "Mac의 Knot Native Preview에 붙여 넣으세요.\r\n연결 코드는 2분 동안 한 번만 사용할 수 있어요." : view.Phase == HostViewPhase.Request ? "직접 연결을 요청한 Mac인지 이름과 주소를 확인해주세요." : view.Phase == HostViewPhase.Sharing ? "이 PC의 화면과 입력이 공유 중이에요.\r\n등록한 Mac은 저장한 PC로 다시 연결할 수 있어요." : view.Phase == HostViewPhase.Stopping ? "이번 연결의 권한을 종료하고 있어요. 정리가 끝나면 새 코드를 만들 수 있어요." : "연결은 허용됐어요. 인코더와 전송 준비가 끝날 때까지 잠시 기다려주세요.";
            if (view.EnrollmentMode)
            {
                if (idle)
                {
                    step = "1 / 3  Windows에서 공유 시작";
                    title = view.Phase == HostViewPhase.Failed ? "공유 준비를 확인해주세요" : view.Phase == HostViewPhase.Stopped ? "새 번호로 다시 연결하세요" : PreviewCopy.ShareTitle;
                    if (view.Phase != HostViewPhase.Failed) description = PreviewCopy.Onboarding;
                }
                else if (view.Phase == HostViewPhase.Invitation)
                {
                    step = "2 → 3 / 3  Mac에서 PC 선택 → 번호 입력";
                    title = PreviewCopy.NumberTitle;
                    description = PreviewCopy.NumberInstruction;
                }
            }
            if (view.Phase == HostViewPhase.RegisteredWaiting)
            {
                step = "등록된 Mac 연결 대기";
                title = "등록된 Mac의 재연결을 기다려요";
                description = "일회용 번호는 끝났지만 등록한 Mac은 ‘내 PC’에서 연결할 수 있어요. 새 Mac을 등록하려면 공유를 중지한 뒤 다시 시작해주세요.";
            }
            string shareButtonText = certificateRenewal ? PreviewCopy.CertificateRenewalAction : certificateConversion ? PreviewCopy.CertificateConversionAction : "화면 공유 시작";
            if (certificateRenewal) { title = PreviewCopy.CertificateRenewalTitle; description = PreviewCopy.CertificateRenewalDisclosure; }
            else if (certificateConversion) { title = PreviewCopy.CertificateConversionTitle; description = PreviewCopy.CertificateConversionDisclosure; }

            bool numberReady = view.EnrollmentMode && view.Phase == HostViewPhase.Invitation;
            string code = numberReady && rawEnrollmentCode != null ? rawEnrollmentCode : "";
            string formattedCode = code.Length == 8 ? code.Substring(0, 4) + " " + code.Substring(4) : "";
            string accessibleCode = code.Length == 8 ? "연결번호 " + string.Join(" ", Array.ConvertAll<char, string>(code.ToCharArray(), delegate(char c) { return c.ToString(); })) : "8자리 일회용 연결번호";
            string shareScopeText = allowFiles ? "화면·입력 + 공유 폴더 ‘" + fileRootName + "’ + 직접 끌어온 탐색기 항목" : "허용 범위: 화면과 입력 · 파일 공유 꺼짐";
            if (allowAudio) shareScopeText += " · Windows 재생 소리 (마이크 제외)";
            string folderValue = allowFiles ? fileRootPath : "파일 공유 꺼짐 · 화면과 입력만 허용해요";
            string statusText = rawFileStatus ?? "";
            string folderHint = statusText.Length != 0 ? statusText : view.Phase == HostViewPhase.Sharing ?
                "Mac의 ‘파일’에서 파일·폴더를 주고받으세요. 탐색기에서 선택한 항목을 화면 밖 Finder로 직접 끌어올 수도 있어요." :
                "Mac에서 보낸 파일·폴더는 여기에 복사돼요. 이 폴더 목록과 직접 끌어온 탐색기 항목만 Mac에 제공해요.";
            return new HostPresentationCopy(idle, numberReady, privacy, badge, step, title, description, shareButtonText,
                formattedCode, accessibleCode, shareScopeText, folderValue, folderHint);
        }
    }
}
