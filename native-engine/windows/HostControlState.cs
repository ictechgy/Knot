// SPDX-License-Identifier: GPL-3.0-only
namespace Knot.NativePreview
{
    internal enum HostBadgeTone { Quiet, Live, Warning }

    /// <summary>Which host window controls are shown and usable in one state. Holds no control or color.</summary>
    internal sealed class HostControlState
    {
        internal readonly HostBadgeTone BadgeTone;
        internal readonly bool OffersRenewal, OffersConversion;
        internal readonly bool ShowRequest, ShowPin, ShowCopy, CanCopy, ShowDecision, CanDecide, CanStop;
        internal readonly bool CanShare, CanEditChoices, ShowQuality, ShowFiles, ShowOpenFolder, CanOpenFolder;

        internal HostControlState(HostViewSnapshot view, bool legacyMode, bool renewalRequired, bool conversionRequired,
            bool allowFiles, bool detailsExpanded, string fileStatus)
        {
            HostViewPhase phase = view.Phase;
            bool run = view.RunPresent, legacyRun = !view.EnrollmentMode;
            bool idle = phase == HostViewPhase.Idle || phase == HostViewPhase.Stopped || phase == HostViewPhase.Failed;
            bool live = phase == HostViewPhase.Sharing || phase == HostViewPhase.Invitation || phase == HostViewPhase.RegisteredWaiting;
            BadgeTone = phase == HostViewPhase.Failed ? HostBadgeTone.Warning : live ? HostBadgeTone.Live : HostBadgeTone.Quiet;
            OffersRenewal = idle && !run && !legacyMode && renewalRequired;
            OffersConversion = idle && !run && !legacyMode && conversionRequired;
            ShowRequest = view.ViewerLabel.Length > 0 && (phase == HostViewPhase.Request || phase == HostViewPhase.Preparing || phase == HostViewPhase.Sharing);
            ShowPin = view.Pin.Length != 0 && (legacyRun || detailsExpanded);
            ShowCopy = legacyRun && phase == HostViewPhase.Invitation;
            CanCopy = ShowCopy && view.CanCopy && run;
            ShowDecision = legacyRun && phase == HostViewPhase.Request;
            CanDecide = ShowDecision && run;
            CanStop = run && phase != HostViewPhase.Stopping;
            CanShare = idle && view.HasAddress && !run;
            CanEditChoices = !run;
            ShowQuality = idle && !run;
            ShowFiles = idle || phase == HostViewPhase.Sharing;
            ShowOpenFolder = run && phase == HostViewPhase.Sharing && allowFiles;
            CanOpenFolder = fileStatus.Length == 0;
        }
    }
}
