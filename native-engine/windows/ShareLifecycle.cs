// SPDX-License-Identifier: GPL-3.0-only
using System;
using System.Collections.Generic;
using System.Net;
using System.Net.NetworkInformation;
using System.Threading;

namespace Knot.NativePreview
{
    internal enum ShareResumeOutcome
    {
        Started,
        OwnerStopped,
        Closing,
        NotEligible,
        NoRegisteredDevices,
        StoreUnavailable,
        AdapterUnavailable,
        StartFailed
    }

    /// <summary>
    /// Pure UI-less network adapter selection, resume, and bounded transient bind-retry policy.
    /// Keeps WinForms free of resume state transitions and never authorizes identity rotation.
    /// </summary>
    internal static class ShareLifecycle
    {
        internal static readonly int[] TransientRetryDelaysMs = new int[] { 1000, 2000, 4000, 8000, 15000, 30000 };

        internal static List<AdapterChoice> PrivateAddresses()
        {
            List<AdapterChoice> result = new List<AdapterChoice>();
            foreach (NetworkInterface adapter in NetworkInterface.GetAllNetworkInterfaces())
            {
                if (adapter.OperationalStatus != OperationalStatus.Up) continue;
                IPInterfaceProperties properties = adapter.GetIPProperties(); bool gateway = false;
                foreach (GatewayIPAddressInformation entry in properties.GatewayAddresses)
                    if (entry.Address.AddressFamily == System.Net.Sockets.AddressFamily.InterNetwork && !entry.Address.Equals(IPAddress.Any) && !IPAddress.IsLoopback(entry.Address)) gateway = true;
                foreach (UnicastIPAddressInformation entry in properties.UnicastAddresses)
                    if (NativeProtocol.IsPrivate(entry.Address)) result.Add(new AdapterChoice(entry.Address, adapter.Name, adapter.NetworkInterfaceType, gateway));
            }
            return AdapterChoice.Ordered(result);
        }

        internal static int SelectPreferredAdapterIndex(List<AdapterChoice> choices, IPAddress preferred, string preferredName = null)
        {
            if (choices == null || choices.Count == 0) return -1;
            if (preferred != null)
            {
                for (int i = 0; i < choices.Count; ++i)
                    if (choices[i].Address.Equals(preferred)) return i;
            }
            if (!string.IsNullOrEmpty(preferredName))
            {
                for (int i = 0; i < choices.Count; ++i)
                    if (string.Equals(choices[i].FriendlyName, preferredName, StringComparison.OrdinalIgnoreCase)) return i;
            }
            return 0;
        }

        internal static ShareResumeOutcome TryResume(
            bool ownerRequested,
            bool closing,
            bool transportEligible,
            Func<bool> hasRegisteredDevices,
            Func<bool> ensureAdapter,
            Func<bool> startHost)
        {
            if (closing) return ShareResumeOutcome.Closing;
            if (!ownerRequested) return ShareResumeOutcome.OwnerStopped;
            if (!transportEligible) return ShareResumeOutcome.NotEligible;
            bool hasDevices;
            try
            {
                hasDevices = hasRegisteredDevices == null
                    ? NativeTrustedDevices.List().Count != 0
                    : hasRegisteredDevices();
            }
            catch
            {
                return ShareResumeOutcome.StoreUnavailable;
            }
            if (!hasDevices) return ShareResumeOutcome.NoRegisteredDevices;
            if (ensureAdapter != null && !ensureAdapter()) return ShareResumeOutcome.AdapterUnavailable;
            if (startHost == null) return ShareResumeOutcome.StartFailed;
            return startHost() ? ShareResumeOutcome.Started : ShareResumeOutcome.StartFailed;
        }

        internal static bool ShouldRetry(ShareResumeOutcome outcome, int attempt, out int delayMs)
        {
            delayMs = 0;
            if (attempt < 0) return false;
            if (outcome != ShareResumeOutcome.AdapterUnavailable &&
                outcome != ShareResumeOutcome.StartFailed &&
                outcome != ShareResumeOutcome.StoreUnavailable)
                return false;
            int idx = attempt < TransientRetryDelaysMs.Length ? attempt : TransientRetryDelaysMs.Length - 1;
            delayMs = TransientRetryDelaysMs[idx];
            return true;
        }

        internal static Timer ScheduleTransientRetry(ShareResumeOutcome outcome, int attempt, Action onRetry)
        {
            int delayMs;
            if (onRetry == null || !ShouldRetry(outcome, attempt, out delayMs)) return null;
            Timer retry = null;
            retry = new Timer(delegate {
                if (retry != null) retry.Dispose();
                onRetry();
            }, null, delayMs, Timeout.Infinite);
            return retry;
        }

        internal static string StartFailureGuidance(Exception error, out bool renewalRequired, out bool compatibilityRequired)
        {
            renewalRequired = false;
            compatibilityRequired = false;
            if (error is CertificateRenewalRequiredException)
            {
                renewalRequired = true;
                return "저장된 공유 인증서가 만료됐어요. ‘만료 인증서 갱신하고 공유’를 누르면 이전 Mac 등록을 해제하고 새 인증서를 만들어요. Mac에서도 이전 PC를 지우고 새 번호로 등록해주세요.";
            }
            if (error is CertificateCompatibilityException)
            {
                compatibilityRequired = true;
                return "기존 인증서의 키 또는 유효기간이 Mac 보안 기준에 맞지 않아요. ‘호환 인증서로 전환하고 공유’를 눌러 새 번호로 연결하세요.";
            }
            if (error is System.Security.Cryptography.CryptographicException)
                return "저장된 공유 인증서를 확인하지 못했어요. 인증서를 자동으로 교체하지 않습니다. Windows 사용자 계정과 인증서 저장소 접근을 확인해주세요.";
            if (error is PairingSetupException)
                return EnrollmentGuidance.For(EnrollmentFailure.Setup);
            return "화면 공유를 시작하지 못했어요. 선택한 네트워크와 TCP 48631·48632, UDP 48633의 연결 허용 여부를 확인해주세요.";
        }

        internal static bool PrepareCertificateBeforeShare(
            ref bool renewalRequired,
            ref bool compatibilityRequired,
            bool legacyMode,
            Action renew,
            Action convert,
            out string failureGuidance)
        {
            failureGuidance = null;
            if (legacyMode) return true;
            if (renewalRequired)
            {
                try
                {
                    renew();
                    renewalRequired = false;
                    compatibilityRequired = false;
                    return true;
                }
                catch
                {
                    failureGuidance = "만료 인증서 갱신을 완료하지 못해 공유를 시작하지 않았어요. 등록 초기화가 진행됐을 수 있으므로, 갱신 후 Mac에서 이전 PC를 지우고 새 번호로 다시 등록해주세요.";
                    return false;
                }
            }
            if (compatibilityRequired)
            {
                try
                {
                    convert();
                    compatibilityRequired = false;
                    return true;
                }
                catch (CertificateRenewalRequiredException)
                {
                    compatibilityRequired = false;
                    renewalRequired = true;
                    failureGuidance = "저장된 공유 인증서가 만료됐어요. 갱신 안내를 확인한 뒤 ‘만료 인증서 갱신하고 공유’를 눌러주세요. 아직 인증서와 등록 기기는 변경하지 않았어요.";
                    return false;
                }
                catch
                {
                    failureGuidance = "인증서 전환을 완료하지 못해 공유를 시작하지 않았어요. 등록 초기화가 진행됐을 수 있으므로, 전환 후 새 번호로 다시 등록해주세요.";
                    return false;
                }
            }
            return true;
        }

        internal static bool TryResolveUpdateResume(
            NativeUpdateResumeState resume,
            long utcNowTicks,
            List<AdapterChoice> availableAdapters,
            Func<bool> hasRegisteredDevices,
            out AdapterChoice adapter,
            out FileSharingOptions scope)
        {
            adapter = null;
            scope = null;
            if (resume == null || resume.UntilTicks <= utcNowTicks) return false;
            AdapterChoice restored = NativePreferences.SelectResumeAdapter(resume.Address, availableAdapters);
            if (restored == null) return false;
            bool hasDevices = hasRegisteredDevices == null
                ? NativeTrustedDevices.List().Count != 0
                : hasRegisteredDevices();
            if (!hasDevices) return false;
            scope = new FileSharingOptions(resume.FileRootPath);
            adapter = restored;
            return true;
        }
    }
}
