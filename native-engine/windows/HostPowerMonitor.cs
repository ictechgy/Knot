// SPDX-License-Identifier: GPL-3.0-only
using System;
using System.Net.NetworkInformation;
using System.Runtime.InteropServices;
using System.Threading;
using Microsoft.Win32;

namespace Knot.NativePreview
{
    /// <summary>
    /// Core OS power, lock-unlock, and network-change observer for Windows host sharing.
    /// Keeps the PC awake (ES_SYSTEM_REQUIRED only, display may still dim) while sharing
    /// is requested and notifies the controller on resume, unlock, or IP changes.
    /// Zero WinForms or Drawing dependencies; only instantiated by the live host window.
    /// </summary>
    internal sealed class HostPowerMonitor : IDisposable
    {
        private const uint EsContinuous = 0x80000000u;
        private const uint EsSystemRequired = 0x00000001u;

        [DllImport("kernel32.dll")]
        private static extern uint SetThreadExecutionState(uint esFlags);

        private readonly Action onEnvironmentRecovered;
        private readonly object gate = new object();
        private bool disposed;
        private bool awakeRequested;
        private bool subscribed;

        internal HostPowerMonitor(Action onEnvironmentRecovered)
        {
            this.onEnvironmentRecovered = onEnvironmentRecovered;
            try
            {
                SystemEvents.PowerModeChanged += HandlePowerModeChanged;
                SystemEvents.SessionSwitch += HandleSessionSwitch;
                NetworkChange.NetworkAddressChanged += HandleNetworkAddressChanged;
                subscribed = true;
            }
            catch
            {
                // Non-interactive or restricted session environments may refuse event hooks.
            }
        }

        internal void SetKeepAwake(bool active)
        {
            lock (gate)
            {
                if (disposed || awakeRequested == active) return;
                awakeRequested = active;
            }
            try
            {
                SetThreadExecutionState(active ? (EsContinuous | EsSystemRequired) : EsContinuous);
            }
            catch
            {
            }
        }

        private void HandlePowerModeChanged(object sender, PowerModeChangedEventArgs e)
        {
            if (e != null && e.Mode == PowerModes.Resume)
                NotifyRecovered();
        }

        private void HandleSessionSwitch(object sender, SessionSwitchEventArgs e)
        {
            if (e != null && (e.Reason == SessionSwitchReason.SessionUnlock || e.Reason == SessionSwitchReason.ConsoleConnect))
                NotifyRecovered();
        }

        private void HandleNetworkAddressChanged(object sender, EventArgs e)
        {
            NotifyRecovered();
        }

        private void NotifyRecovered()
        {
            lock (gate) { if (disposed) return; }
            Action callback = onEnvironmentRecovered;
            if (callback != null)
            {
                ThreadPool.QueueUserWorkItem(delegate {
                    try { callback(); } catch { }
                });
            }
        }

        public void Dispose()
        {
            bool wasSubscribed;
            bool wasAwake;
            lock (gate)
            {
                if (disposed) return;
                disposed = true;
                wasSubscribed = subscribed;
                subscribed = false;
                wasAwake = awakeRequested;
                awakeRequested = false;
            }
            if (wasSubscribed)
            {
                try { SystemEvents.PowerModeChanged -= HandlePowerModeChanged; } catch { }
                try { SystemEvents.SessionSwitch -= HandleSessionSwitch; } catch { }
                try { NetworkChange.NetworkAddressChanged -= HandleNetworkAddressChanged; } catch { }
            }
            if (wasAwake)
            {
                try { SetThreadExecutionState(EsContinuous); } catch { }
            }
        }
    }
}
