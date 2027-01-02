// SPDX-License-Identifier: GPL-3.0-only
// Test-only half of PreviewForm: inert state setters and layout probes for the
// offscreen renderer. The shipped executable does not contain it.
using System;
using System.Drawing;
using System.Windows.Forms;

namespace Knot.NativePreview
{
    internal sealed partial class PreviewForm
    {
        internal void SetFixturePresentation(HostViewSnapshot snapshot, bool showHelp)
        {
            if (!fixtureMode) throw new InvalidOperationException("Synthetic presentation is unavailable in the production form.");
            fixture = snapshot; ShowHelp(showHelp); ApplyCurrentPresentation();
        }
        internal bool FixtureMode { get { return fixtureMode; } }
        internal void SetFixtureAudioConsent(bool allowed)
        {
            if (!fixtureMode) throw new InvalidOperationException("Synthetic audio consent requires the inert fixture.");
            allowAudio.Checked = allowed; ApplyCurrentPresentation();
        }
        internal bool FixtureAudioConsentMatches(bool allowed, bool runPresent)
        { return fixtureMode && allowAudio.Checked == allowed && allowAudio.Enabled == !runPresent; }
        internal bool FixtureAudioStartConsent(bool ownerInitiated)
        {
            if (!fixtureMode) throw new InvalidOperationException("Synthetic consent requires the inert fixture.");
            return PrepareAudioForStart(ownerInitiated);
        }
        internal bool FixtureAudioConsentFits { get { return !allowAudio.Visible || scroll.ClientRectangle.Contains(BoundsWithin(allowAudio, scroll)); } }
        internal void SetFixtureCertificateCompatibility(bool required)
        {
            if (!fixtureMode) throw new InvalidOperationException("Synthetic compatibility state requires the inert fixture.");
            session.CertificateCompatibilityRequired = required; ApplyCurrentPresentation();
        }
        internal void SetFixtureEnrollmentCode(string code)
        {
            if (!fixtureMode || code == null || code.Length != 8) throw new InvalidOperationException("Synthetic code requires the inert fixture.");
            foreach (char c in code) if (c < '0' || c > '9') throw new InvalidOperationException("Invalid synthetic code.");
            fixtureCode = code;
        }
        internal string DisplayedEnrollmentCode { get { return enrollmentCode.Text; } }
        internal string DisplayedHostIdentity { get { return hostIdentity.Text; } }
        internal bool FixtureNumberGuidanceVisible { get { return hostIdentity.Visible && numberLifetime.Visible && stateDescription.Text == PreviewCopy.NumberInstruction; } }
        internal bool FixtureOnboardingVisible { get { return stateDescription.Visible && stateDescription.Text == PreviewCopy.Onboarding; } }
        internal bool FixtureFileFolderVisible { get { return filesCard.Visible && fileFolderValue.Visible && allowFiles.Checked; } }
        internal string DisplayedFileFolder { get { return fileFolderValue.Text; } }
        internal bool FixtureFileServiceUnavailable { get { return session.RawFileStatus.Length != 0 && fileFolderHint.Text == session.RawFileStatus && !openFileFolder.Enabled; } }
        internal void SetFixtureFileStatus(string value)
        {
            if (!fixtureMode) throw new InvalidOperationException("Synthetic file status is unavailable in the production form.");
            session.RawFileStatus = value; ApplyCurrentPresentation();
        }
        internal bool FixtureOnboardingActionFits { get { return (!share.Visible || scroll.ClientRectangle.Contains(BoundsWithin(share, scroll))) && (!shareScope.Visible || scroll.ClientRectangle.Contains(BoundsWithin(shareScope, scroll))); } }
        internal bool FixtureCertificateConversionVisible { get { return !helpVisible && session.CertificateCompatibilityRequired && share.Visible && share.Enabled &&
            share.Text == PreviewCopy.CertificateConversionAction && stateTitle.Text == PreviewCopy.CertificateConversionTitle &&
            stateDescription.Text == PreviewCopy.CertificateConversionDisclosure; } }
        internal string FixtureAppBuildVersion { get { return buildVersion ?? ""; } }
        internal bool FixtureBuildVersionVisible
        {
            get
            {
                return buildVersion != null && topBuildVersion != null && topBuildVersion.Visible && topBuildVersion.Text.Contains(buildVersion) &&
                    topBuildVersion.Parent.ClientRectangle.Contains(topBuildVersion.Bounds) && ClientRectangle.Contains(BoundsWithin(topBuildVersion, this));
            }
        }
        internal string DisplayedStatus { get { return status.Text; } }
        internal bool HelpVisible { get { return helpVisible; } }
        internal string DisplayedPin { get { return pin.Text; } }
        internal bool ApprovalVisible { get { return approve.Visible; } }
        internal bool StopVisible { get { return stop.Visible; } }
        internal bool ShareVisible { get { return share.Visible; } }
        internal bool ShareEnabled { get { return share.Visible && share.Enabled; } }
        internal bool CopyVisible { get { return copy.Visible; } }
        internal bool CopyEnabled { get { return copy.Visible && copy.Enabled; } }
        internal bool ApprovalEnabled { get { return approve.Visible && approve.Enabled && decline.Visible && decline.Enabled; } }
        internal bool FixtureBrandPainted { get { return brandMark != null && brandMark.Visible && brandMark.DrawCalls > 0; } }
        internal bool FixtureCompactMode { get { return compactMode; } }
        internal bool FixtureQualityEditable { get { return qualityProfiles.Enabled; } }
        internal float FixtureLogicalWidth { get { return ClientSize.Width / CurrentLayoutScale; } }
        private static Rectangle BoundsWithin(Control child, Control ancestor)
        {
            Point point = Point.Empty;
            for (Control cursor = child; cursor != ancestor; cursor = cursor.Parent)
            {
                if (cursor == null) throw new InvalidOperationException("Control does not belong to the fixture ancestor.");
                point.Offset(cursor.Left, cursor.Top);
            }
            return new Rectangle(point, child.Size);
        }
        internal bool FixtureFooterFits
        {
            get { return ClientRectangle.Contains(BoundsWithin(footer, this)) && footer.ClientRectangle.Contains(BoundsWithin(status, footer)) && status.ClientSize.Height >= StatusTextHeight(status.ClientSize.Width) && (!stop.Visible || footer.ClientRectangle.Contains(BoundsWithin(stop, footer))); }
        }
        internal bool FixtureConsentFits
        {
            get
            {
                return trustPanel.Visible && pin.ClientSize.Height >= trustPanel.RequiredPinHeight &&
                    scroll.ClientRectangle.Contains(BoundsWithin(pin, scroll)) && scroll.ClientRectangle.Contains(BoundsWithin(requestName, scroll)) &&
                    scroll.ClientRectangle.Contains(BoundsWithin(requestAddress, scroll)) && scroll.ClientRectangle.Contains(BoundsWithin(approve, scroll)) &&
                    scroll.ClientRectangle.Contains(BoundsWithin(decline, scroll));
            }
        }
        internal bool FixtureEnrollmentCodeFits
        {
            get { return !enrollmentCode.Visible || scroll.ClientRectangle.Contains(BoundsWithin(enrollmentCode, scroll)) && enrollmentCode.ClientSize.Height >= enrollmentCode.Font.GetHeight(96f) && scroll.ClientRectangle.Contains(BoundsWithin(hostIdentity, scroll)) && scroll.ClientRectangle.Contains(BoundsWithin(numberLifetime, scroll)); }
        }
        internal void PrepareFixtureLayout()
        {
            if (!fixtureMode) throw new InvalidOperationException("Synthetic layout preparation is unavailable in production.");
            ApplyResponsiveLayout(); PerformLayout(); UpdateWrapWidths();
        }
        internal string FixtureLayoutDiagnostic
        {
            get { return "client=" + ClientSize + ",compact=" + compactMode + ",header=" + header.Bounds + ",footer=" + footer.Bounds + ",status=" + status.Bounds + ",statusTextHeight=" + StatusTextHeight(status.ClientSize.Width) + ",scroll=" + scroll.ClientRectangle + ",name=" + BoundsWithin(requestName, scroll) + ",pin=" + BoundsWithin(pin, scroll) + ",approve=" + BoundsWithin(approve, scroll) + ",decline=" + BoundsWithin(decline, scroll); }
        }
    }
}
