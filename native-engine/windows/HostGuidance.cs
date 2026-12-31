// SPDX-License-Identifier: GPL-3.0-only
using System;
using System.Net;

namespace Knot.NativePreview
{
    /// <summary>
    /// Pure UI-less host constructor validation and operator-facing guidance mapping.
    /// Extracted from HostServer so host error/status policy can be tested without sockets or WinForms.
    /// </summary>
    internal static class HostGuidance
    {
        internal static void ValidateConstructorOptions(
            IPAddress address,
            int port,
            bool allowLoopback,
            bool enrollmentMode,
            bool hasAfterEnrollmentHook,
            bool allowRegisteredFixture,
            bool hasCustomTrustedStore,
            bool hasCustomClipboard,
            bool hasCustomPausedDesktopPolicy)
        {
            if (!NativeProtocol.IsPrivate(address) && !(allowLoopback && IPAddress.IsLoopback(address)))
                throw new ArgumentException("Choose a private IPv4 or Tailscale address.");
            if (port < 0 || port > 65535 || port == 0 && !allowLoopback)
                throw new ArgumentException("Invalid listener port.");
            if (hasAfterEnrollmentHook && (!allowLoopback || !enrollmentMode))
                throw new ArgumentException("Construction fault injection requires owned loopback enrollment mode.");
            if (allowRegisteredFixture && (!allowLoopback || !enrollmentMode))
                throw new ArgumentException("Test registered state requires owned loopback enrollment mode.");
            if ((hasCustomTrustedStore && (!allowLoopback || !enrollmentMode || !IPAddress.IsLoopback(address))) ||
                (hasCustomClipboard && (!allowLoopback || !IPAddress.IsLoopback(address))))
                throw new ArgumentException("Custom child adapters require owned loopback mode.");
            if (hasCustomPausedDesktopPolicy && (!allowLoopback || !IPAddress.IsLoopback(address)))
                throw new ArgumentException("Custom desktop policy requires owned loopback mode.");
        }

        internal static string For(string code)
        {
            switch (code)
            {
                case "expired": return "Invitation expired. Click Share for a fresh invitation.";
                case "auth": return "Invitation authentication failed. Click Share for a fresh invitation.";
                case "trusted-storage": return "Registered device storage could not be verified. Sharing stopped; check Windows account and storage access before sharing again.";
                case "declined": return "Host declined the viewer request. Click Share for a fresh invitation.";
                case "encoder": return "Hardware H.264 encoding is unavailable or failed. Check the graphics driver and encoder availability; then create a fresh invitation.";
                case "display": return "Display unsupported. Use a logged-in, unlocked primary SDR display without rotation or HDR.";
                case "device": return "The graphics device was lost or could not be initialized. Check the display and graphics driver; then create a fresh invitation.";
                case "capture": return "Desktop capture could not continue. Check that the primary desktop is available; then create a fresh invitation.";
                case "input-rate": return "Input rate exceeded the bounded allowance (500 envelopes/second average, burst 1000). Sharing stopped; create a fresh invitation.";
                case "input": return "Remote input could not be applied safely. Sharing stopped; create a fresh invitation.";
                case "timeout": return "Session timed out. Click Share for a fresh invitation.";
                default: return "Session stopped. Click Share for a fresh invitation.";
            }
        }

        internal static string TransportEnded(bool mayResume)
        {
            return mayResume
                ? "Connection ended. Waiting to reconnect a registered device."
                : "Connection ended. Create a new invitation.";
        }
    }
}
