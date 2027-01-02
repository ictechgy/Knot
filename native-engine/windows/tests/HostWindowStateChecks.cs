// SPDX-License-Identifier: GPL-3.0-only
using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Net;
using System.Net.NetworkInformation;

namespace Knot.NativePreview
{
    internal static partial class NativeChecks
    {
        // Pure window state, startup ownership and shell injection. No window,
        // clipboard, explorer process, store or listener is opened.
        private static void HostWindowStateChecks()
        {
            HostControlState idle = WindowState(HostViewPhase.Idle, false, true);
            Check(idle.BadgeTone == HostBadgeTone.Quiet && idle.CanShare && idle.CanEditChoices && idle.ShowQuality && idle.ShowFiles);
            Check(!idle.ShowCopy && !idle.ShowDecision && !idle.CanStop && !idle.ShowOpenFolder && !idle.ShowRequest);
            Check(!new HostControlState(new HostViewSnapshot(HostViewPhase.Failed, false, false, "", "", "", ""), false, false, false, true, false, "").CanShare);
            Check(WindowState(HostViewPhase.Failed, false, true).BadgeTone == HostBadgeTone.Warning);
            foreach (HostViewPhase phase in new HostViewPhase[] { HostViewPhase.Invitation, HostViewPhase.Sharing, HostViewPhase.RegisteredWaiting })
                Check(WindowState(phase, true, true).BadgeTone == HostBadgeTone.Live);

            // Copy and approval exist only for the long-code mode, and only while a run owns them.
            HostControlState invitation = WindowState(HostViewPhase.Invitation, true, false);
            Check(invitation.ShowCopy && invitation.CanCopy && invitation.CanStop && !invitation.CanShare && !invitation.CanEditChoices);
            Check(!WindowState(HostViewPhase.Invitation, true, true).ShowCopy && !WindowState(HostViewPhase.Invitation, false, false).CanCopy);
            HostControlState request = WindowState(HostViewPhase.Request, true, false);
            Check(request.ShowDecision && request.CanDecide && request.ShowRequest && request.ShowPin);
            Check(!WindowState(HostViewPhase.Request, true, true).ShowDecision && !WindowState(HostViewPhase.Request, false, false).CanDecide);
            Check(!WindowState(HostViewPhase.Stopping, true, true).CanStop);

            // The short-number mode shows the pin only after the owner opens the details.
            HostViewSnapshot sharing = new HostViewSnapshot(HostViewPhase.Sharing, true, true, "pin", "Mac", "192.168.50.20", "", true, true);
            Check(!new HostControlState(sharing, false, false, false, true, false, "").ShowPin);
            HostControlState open = new HostControlState(sharing, false, true, true, true, true, "");
            Check(open.ShowPin && open.ShowOpenFolder && open.CanOpenFolder && open.ShowFiles && !open.ShowQuality);
            Check(!open.OffersRenewal && !open.OffersConversion);
            Check(!new HostControlState(sharing, false, false, false, false, true, "").ShowOpenFolder);
            Check(!new HostControlState(sharing, false, false, false, true, true, "unavailable").CanOpenFolder);

            // Certificate replacement is offered only before a short-number run.
            HostViewSnapshot before = new HostViewSnapshot(HostViewPhase.Idle, true, false, "", "", "", "", false, true);
            HostControlState offer = new HostControlState(before, false, true, true, true, false, "");
            Check(offer.OffersRenewal && offer.OffersConversion);
            HostControlState longCode = new HostControlState(before, true, true, true, true, false, "");
            Check(!longCode.OffersRenewal && !longCode.OffersConversion);

            HostStartupOwnerChecks();
            PreferredAdapterChecks();
            ShellInjectionChecks();
        }

        private static HostControlState WindowState(HostViewPhase phase, bool run, bool enrollment)
        {
            return new HostControlState(new HostViewSnapshot(phase, true, run, run ? "pin" : "", run ? "Mac" : "", "", "", true, enrollment),
                !enrollment, false, false, true, false, "");
        }

        private sealed class InertOwner : IDisposable { public void Dispose() { } }

        private static void HostStartupOwnerChecks()
        {
            string refusal;
            using (InertOwner lease = new InertOwner())
                Check(ReferenceEquals(HostStartup.AcquireOwner(delegate { return lease; }, out refusal), lease) && refusal == null);
            Check(HostStartup.AcquireOwner(delegate { return null; }, out refusal) == null && refusal.StartsWith("Knot이 이미 실행 중", StringComparison.Ordinal));
            Check(HostStartup.AcquireOwner(delegate { throw new System.Security.Cryptography.CryptographicException(); }, out refusal) == null && refusal.Contains("확인하지 못했어요"));
            Check(HostStartup.AcquireOwner(delegate { throw new UnauthorizedAccessException(); }, out refusal) == null && refusal.Contains("접근하지 못했어요"));
            // An unexpected failure is not an ownership refusal and must surface.
            bool surfaced = false;
            try { HostStartup.AcquireOwner(delegate { throw new InvalidOperationException(); }, out refusal); } catch (InvalidOperationException) { surfaced = true; }
            Check(surfaced);
        }

        private static void PreferredAdapterChecks()
        {
            List<AdapterChoice> latest = new List<AdapterChoice>();
            latest.Add(new AdapterChoice(IPAddress.Parse("192.168.50.12"), "Wi-Fi", NetworkInterfaceType.Wireless80211, true));
            latest.Add(new AdapterChoice(IPAddress.Parse("100.85.20.16"), "Tailscale", NetworkInterfaceType.Tunnel, false));
            HostSessionController controller = new HostSessionController(
                delegate(Action a) { a(); }, delegate { }, delegate(bool _) { }, delegate(bool _) { });
            Check(controller.PreferredAdapterIndex(latest, null) == 0 && controller.PreferredAdapterIndex(latest, latest[1]) == 1);
            // The adapter of the last run wins even after its address changed.
            controller.RememberPreferredAdapter(new AdapterChoice(IPAddress.Parse("100.85.20.99"), "Tailscale", NetworkInterfaceType.Tunnel, false));
            Check(controller.PreferredAdapterIndex(latest, latest[0]) == 1);
            Check(controller.PreferredAdapterIndex(new List<AdapterChoice>(), latest[0]) == -1);
        }

        private static void ShellInjectionChecks()
        {
            // A host that would offer the clipboard cannot be built without shell adapters.
            bool rejected = false;
            try
            {
                using (new HostServer(IPAddress.Loopback, 0, null, null, true, null, true, Stopwatch.GetTimestamp, "Synthetic shell",
                    syntheticClipboard: new SyntheticClipboard())) { }
            }
            catch (ArgumentException) { rejected = true; }
            Check(rejected);
        }
    }
}
