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
            Check(!ShareLifecycle.ShouldRetry(ShareResumeOutcome.AdapterUnavailable, 3, out delay));
            Check(!ShareLifecycle.ShouldRetry(ShareResumeOutcome.StoreUnavailable, 0, out delay));
            Check(!ShareLifecycle.ShouldRetry(ShareResumeOutcome.NoRegisteredDevices, 0, out delay));
            Check(!ShareLifecycle.ShouldRetry(ShareResumeOutcome.OwnerStopped, 0, out delay));
            Check(!ShareLifecycle.ShouldRetry(ShareResumeOutcome.Started, 0, out delay));

            List<AdapterChoice> choices = new List<AdapterChoice>();
            choices.Add(new AdapterChoice(IPAddress.Parse("192.168.1.10"), "LAN", NetworkInterfaceType.Ethernet, true));
            choices.Add(new AdapterChoice(IPAddress.Parse("100.64.0.5"), "Tailscale", NetworkInterfaceType.Tunnel, false));
            Check(ShareLifecycle.SelectPreferredAdapterIndex(choices, IPAddress.Parse("100.64.0.5")) == 1);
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
        }
    }
}
