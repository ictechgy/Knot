// SPDX-License-Identifier: GPL-3.0-only
using System;
using System.Collections.Generic;
using System.Net;
using System.Net.NetworkInformation;

namespace Knot.NativePreview
{
    internal static partial class NativeChecks
    {
        private static void ShareLifecycleChecks()
        {
            HostWindowStateChecks();
            int starts = 0;
            Func<bool> startOk = delegate { ++starts; return true; };
            Func<bool> startFail = delegate { ++starts; return false; };
            Func<bool> hasDev = delegate { return true; };
            Func<bool> noDev = delegate { return false; };
            Func<bool> brokenStore = delegate { throw new InvalidOperationException("dpapi"); };
            Func<bool> adapterOk = delegate { return true; };
            Func<bool> adapterMissing = delegate { return false; };

            Check(ShareLifecycle.TryResume(true, true, true, hasDev, adapterOk, startOk) == ShareResumeOutcome.Closing);
            Check(ShareLifecycle.TryResume(false, false, true, hasDev, adapterOk, startOk) == ShareResumeOutcome.OwnerStopped);
            Check(ShareLifecycle.TryResume(true, false, false, hasDev, adapterOk, startOk) == ShareResumeOutcome.NotEligible);
            Check(ShareLifecycle.TryResume(true, false, true, noDev, adapterOk, startOk) == ShareResumeOutcome.NoRegisteredDevices);
            Check(ShareLifecycle.TryResume(true, false, true, brokenStore, adapterOk, startOk) == ShareResumeOutcome.StoreUnavailable);
            Check(ShareLifecycle.TryResume(true, false, true, hasDev, adapterMissing, startOk) == ShareResumeOutcome.AdapterUnavailable);
            Check(starts == 0);

            Check(ShareLifecycle.TryResume(true, false, true, hasDev, adapterOk, startFail) == ShareResumeOutcome.StartFailed);
            Check(ShareLifecycle.TryResume(true, false, true, hasDev, adapterOk, startOk) == ShareResumeOutcome.Started);
            Check(starts == 2);

            int delay;
            Check(ShareLifecycle.ShouldRetry(ShareResumeOutcome.AdapterUnavailable, 0, out delay) && delay == 1000);
            Check(ShareLifecycle.ShouldRetry(ShareResumeOutcome.StartFailed, 1, out delay) && delay == 2000);
            Check(ShareLifecycle.ShouldRetry(ShareResumeOutcome.AdapterUnavailable, 2, out delay) && delay == 4000);
            Check(ShareLifecycle.ShouldRetry(ShareResumeOutcome.StoreUnavailable, 3, out delay) && delay == 8000);
            Check(ShareLifecycle.ShouldRetry(ShareResumeOutcome.StartFailed, 5, out delay) && delay == 30000);
            Check(ShareLifecycle.ShouldRetry(ShareResumeOutcome.AdapterUnavailable, 20, out delay) && delay == 30000);
            Check(!ShareLifecycle.ShouldRetry(ShareResumeOutcome.AdapterUnavailable, -1, out delay));
            Check(!ShareLifecycle.ShouldRetry(ShareResumeOutcome.NoRegisteredDevices, 0, out delay));
            Check(!ShareLifecycle.ShouldRetry(ShareResumeOutcome.OwnerStopped, 0, out delay));
            Check(!ShareLifecycle.ShouldRetry(ShareResumeOutcome.Started, 0, out delay));

            List<AdapterChoice> choices = new List<AdapterChoice>();
            choices.Add(new AdapterChoice(IPAddress.Parse("192.168.1.10"), "LAN", NetworkInterfaceType.Ethernet, true));
            choices.Add(new AdapterChoice(IPAddress.Parse("100.64.0.5"), "Tailscale", NetworkInterfaceType.Tunnel, false));
            Check(ShareLifecycle.SelectPreferredAdapterIndex(choices, IPAddress.Parse("100.64.0.5")) == 1);
            Check(ShareLifecycle.SelectPreferredAdapterIndex(choices, IPAddress.Parse("192.168.1.99"), "Tailscale") == 1);
            Check(ShareLifecycle.SelectPreferredAdapterIndex(choices, IPAddress.Parse("192.168.1.99")) == 0);
            Check(ShareLifecycle.SelectPreferredAdapterIndex(new List<AdapterChoice>(), IPAddress.Parse("192.168.1.10")) == -1);

            bool renewal, compat;
            string cryptoMsg = ShareLifecycle.StartFailureGuidance(
                new System.Security.Cryptography.CryptographicException("denied"), out renewal, out compat);
            Check(!renewal && !compat && cryptoMsg.Contains("인증서를 자동으로 교체하지 않습니다"));
            string genericMsg = ShareLifecycle.StartFailureGuidance(
                new InvalidOperationException("bind"), out renewal, out compat);
            Check(!renewal && !compat && genericMsg.Contains("48631"));

            Check(HostGuidance.For("trusted-storage") == HostServer.Guidance("trusted-storage"));
            Check(HostGuidance.TransportEnded(true).Contains("Waiting to reconnect"));
            Check(HostGuidance.TransportEnded(false).Contains("new invitation"));

            HostViewSnapshot enrollInvite = new HostViewSnapshot(
                HostViewPhase.Invitation, true, true, "pin", "", "", "status", true, true);
            HostPresentationCopy inviteCopy = HostPresentationCopy.Build(
                enrollInvite, "12345678", true, true, false, false, "Knot Files", @"C:\Shared", "");
            Check(inviteCopy.NumberReady && inviteCopy.FormattedEnrollmentCode == "1234 5678");
            Check(inviteCopy.EnrollmentAccessibleName == "연결번호 1 2 3 4 5 6 7 8");
            Check(inviteCopy.Privacy.Contains("Windows 재생 소리"));
            Check(inviteCopy.ShareScopeText.Contains("Knot Files") && inviteCopy.ShareScopeText.Contains("마이크 제외"));
            HostViewSnapshot waiting = new HostViewSnapshot(
                HostViewPhase.RegisteredWaiting, true, true, "", "", "", "waiting", false, true);
            HostPresentationCopy waitingCopy = HostPresentationCopy.Build(
                waiting, "", false, false, false, false, "Knot Files", @"C:\Shared", "err");
            Check(!waitingCopy.NumberReady && waitingCopy.Step == "등록된 Mac 연결 대기" && waitingCopy.FileFolderHint == "err");
            HostViewSnapshot idleView = new HostViewSnapshot(
                HostViewPhase.Idle, true, false, "", "", "", "", false, true);
            HostPresentationCopy renewalCopy = HostPresentationCopy.Build(
                idleView, "", false, false, true, true, "Knot Files", @"C:\Shared", "");
            Check(renewalCopy.ShareButtonText == PreviewCopy.CertificateRenewalAction && renewalCopy.Title == PreviewCopy.CertificateRenewalTitle);
            Check(HostPresentationCopy.NetworkSummary(null) == "사용 가능한 연결 경로가 없어요");
            Check(HostPresentationCopy.NetworkSummary(choices[1]).Contains("Tailscale"));

            bool rFlag = false, cFlag = true;
            string certMsg;
            Check(!ShareLifecycle.PrepareCertificateBeforeShare(ref rFlag, ref cFlag, false,
                delegate { }, delegate { throw new CertificateRenewalRequiredException(); }, out certMsg));
            Check(rFlag && !cFlag && certMsg.Contains("만료 인증서 갱신하고 공유"));
            Check(ShareLifecycle.PrepareCertificateBeforeShare(ref rFlag, ref cFlag, false,
                delegate { }, delegate { }, out certMsg));
            Check(!rFlag && !cFlag && certMsg == null);
            rFlag = true;
            Check(!ShareLifecycle.PrepareCertificateBeforeShare(ref rFlag, ref cFlag, false,
                delegate { throw new InvalidOperationException("fail"); }, delegate { }, out certMsg));
            Check(rFlag && certMsg.Contains("만료 인증서 갱신을 완료하지 못해"));
            Check(ShareLifecycle.PrepareCertificateBeforeShare(ref rFlag, ref cFlag, true,
                delegate { throw new InvalidOperationException("must not run"); }, delegate { }, out certMsg));

            AdapterChoice resolvedAdapter; FileSharingOptions resolvedScope;
            NativeUpdateResumeState expired = new NativeUpdateResumeState(true, @"C:\KnotShared", "100.64.0.5", 100);
            Check(!ShareLifecycle.TryResolveUpdateResume(expired, 200, choices, hasDev, out resolvedAdapter, out resolvedScope));
            NativeUpdateResumeState validResume = new NativeUpdateResumeState(false, @"C:\KnotShared", "100.64.0.5", 500);
            Check(!ShareLifecycle.TryResolveUpdateResume(validResume, 200, choices, noDev, out resolvedAdapter, out resolvedScope));
            Check(ShareLifecycle.TryResolveUpdateResume(validResume, 200, choices, hasDev, out resolvedAdapter, out resolvedScope));
            Check(resolvedAdapter != null && resolvedAdapter.Address.ToString() == "100.64.0.5" && resolvedScope.RootName == "KnotShared");

            HostLayoutMetrics wideIdle = HostLayoutMetrics.Compute(1040, 740, 1f, HostViewPhase.Idle, false);
            Check(!wideIdle.Compact && !wideIdle.ShowRail && wideIdle.ShowTwoColumnCards && wideIdle.ShowIllustration && wideIdle.SidebarWidth == 0 && wideIdle.FooterMinHeight == 56);
            HostLayoutMetrics compactSharing = HostLayoutMetrics.Compute(800, 600, 1f, HostViewPhase.Sharing, true);
            Check(compactSharing.Compact && !compactSharing.ShowRail && !compactSharing.ShowTwoColumnCards && !compactSharing.ShowNetworkCard && !compactSharing.ShowStateTitle && compactSharing.SidebarWidth == 0);
            HostLayoutMetrics scaledCompact = HostLayoutMetrics.Compute(1400, 900, 2f, HostViewPhase.Invitation, true);
            Check(scaledCompact.Compact && scaledCompact.ShowStateDescription && scaledCompact.EnrollmentCodeHeight == 92);

            int stateNotifies = 0;
            HostSessionController controller = new HostSessionController(
                delegate(Action a) { a(); }, delegate { ++stateNotifies; }, delegate(bool _) { }, delegate(bool _) { });
            controller.InitializeStartupState(true);
            HostViewSnapshot startSnap = controller.BuildSnapshot(true, false);
            Check(startSnap.Phase == HostViewPhase.Idle && startSnap.EnrollmentMode && !startSnap.RunPresent);
            controller.FailShareStart("failed-start");
            Check(controller.BuildSnapshot(true, false).Phase == HostViewPhase.Failed && stateNotifies == 1);
            controller.InitializeStartupState(false);
            Check(controller.BuildSnapshot(false, true).Phase == HostViewPhase.Failed && !controller.BuildSnapshot(false, true).EnrollmentMode);
        }
    }
}
