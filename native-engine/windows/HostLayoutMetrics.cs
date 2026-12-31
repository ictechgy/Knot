// SPDX-License-Identifier: GPL-3.0-only
using System;

namespace Knot.NativePreview
{
    internal sealed class HostLayoutMetrics
    {
        internal readonly bool Compact, Idle;
        internal readonly bool ShowRail, ShowIllustration, ShowStateStep, ShowStateTitle, ShowStateDescription;
        internal readonly bool ShowRequestWarning, ShowNetworkCard, ShowPrivacy;
        internal readonly float StateTitleFontSize, RequestNameFontSize, RequestAddressFontSize;
        internal readonly float TrustTitleFontSize, EnrollmentCodeFontSize, ActionFontSize, PinFontSize;
        internal readonly int EnrollmentCodeHeight, SidebarWidth;
        internal readonly int HeaderPadH, HeaderPadTop, HeaderPadBottom, BadgeTopMargin;
        internal readonly int BodyPadH, BodyPadBottom, CardPadding, CardBottomMargin;
        internal readonly int StateTitleBottomMargin, StateDescriptionBottomMargin, IdentityBottomMargin, TrustPanelBottomMargin;
        internal readonly int ActionMinHeight, ActionPadH, ActionPadV;
        internal readonly int FooterPadH, FooterPadV, FooterMinHeight, StatusRightMargin;
        internal readonly int TrustTitleGap, TrustMinPinHeight, TrustPadding;

        private static int Scale(float value, float factor) { return (int)Math.Round(value * factor); }

        private HostLayoutMetrics(bool compact, bool idle, HostViewPhase phase, bool runPresent, float layoutScale)
        {
            Compact = compact;
            Idle = idle;
            ShowRail = !compact;
            ShowIllustration = idle && !compact;
            ShowStateStep = !compact;
            ShowStateTitle = !compact || idle;
            ShowStateDescription = !compact || idle || phase == HostViewPhase.Invitation;
            ShowRequestWarning = phase == HostViewPhase.Request && !compact;
            ShowNetworkCard = !compact || !runPresent;
            ShowPrivacy = !compact || idle;

            StateTitleFontSize = compact ? 14f : 17f;
            RequestNameFontSize = compact ? 9.5f : 13f;
            RequestAddressFontSize = compact ? 9.5f : 10.5f;
            TrustTitleFontSize = compact ? 8.5f : 9f;
            EnrollmentCodeFontSize = compact ? 22f : 30f;
            ActionFontSize = compact ? 9.5f : 10.5f;
            PinFontSize = compact ? 9f : 10f;

            EnrollmentCodeHeight = Scale(compact ? 46 : 60, layoutScale);
            SidebarWidth = compact ? 0 : Scale(204, layoutScale);
            HeaderPadH = Scale(compact ? 16 : 32, layoutScale);
            HeaderPadTop = Scale(compact ? 8 : 28, layoutScale);
            HeaderPadBottom = Scale(compact ? 6 : 20, layoutScale);
            BadgeTopMargin = Scale(compact ? 4 : 12, layoutScale);
            BodyPadH = Scale(compact ? 16 : 32, layoutScale);
            BodyPadBottom = Scale(compact ? 12 : 20, layoutScale);
            CardPadding = Scale(compact ? 12 : 24, layoutScale);
            CardBottomMargin = Scale(compact ? 12 : 16, layoutScale);
            StateTitleBottomMargin = Scale(compact ? 8 : 10, layoutScale);
            StateDescriptionBottomMargin = Scale(compact ? 12 : 20, layoutScale);
            IdentityBottomMargin = Scale(compact ? 8 : 12, layoutScale);
            TrustPanelBottomMargin = Scale(compact ? 8 : 18, layoutScale);
            ActionMinHeight = Scale(compact ? 36 : 44, layoutScale);
            ActionPadH = Scale(compact ? 12 : 18, layoutScale);
            ActionPadV = Scale(compact ? 8 : 10, layoutScale);
            FooterPadH = Scale(compact ? 16 : 32, layoutScale);
            FooterPadV = Scale(compact ? 10 : 18, layoutScale);
            FooterMinHeight = Scale(compact ? 64 : 88, layoutScale);
            StatusRightMargin = Scale(compact ? 12 : 18, layoutScale);
            TrustTitleGap = Scale(compact ? 4 : 8, layoutScale);
            TrustMinPinHeight = Scale(24, layoutScale);
            TrustPadding = Scale(8, layoutScale);
        }

        internal static HostLayoutMetrics Compute(int clientWidth, int clientHeight, float layoutScale, HostViewPhase phase, bool runPresent)
        {
            float safeScale = layoutScale > 0f ? layoutScale : 1f;
            bool compact = clientWidth / safeScale < 920f || clientHeight / safeScale < 680f;
            bool idle = phase == HostViewPhase.Idle || phase == HostViewPhase.Stopped || phase == HostViewPhase.Failed;
            return new HostLayoutMetrics(compact, idle, phase, runPresent, safeScale);
        }
    }
}
