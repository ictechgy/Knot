// SPDX-License-Identifier: GPL-3.0-only
using System;
using System.IO;
using System.Net.Sockets;
using System.Threading;

namespace Knot.NativePreview
{
    internal sealed partial class HostServer
    {
        internal void ApplyClipboardShortcut(byte operation)
        {
            bool attempted = false;
            try
            {
                lock (gate)
                {
                    if (!active || isStopped || input == null) throw new ProtocolException("closed");
                    if (videoInputSuspended) return;
                    attempted = true;
                    try { input.ClipboardShortcut(operation); }
                    catch
                    {
                        // Publish the failure before releasing the host lock so
                        // concurrent transport EOF cannot finish a resumable run
                        // before this clipboard worker reaches Stop.
                        RecordTerminalFailure("input");
                        throw;
                    }
                }
            }
            catch
            {
                // The optional clipboard worker may catch content/OS access
                // failures, but it must never swallow failed input injection or
                // key release and leave the authoritative input session alive.
                if (attempted)
                {
                    try { if (!Stopping) Notify(Guidance("input")); }
                    finally { Stop(); }
                }
                throw;
            }
        }

        private void ReadInput()
        {
            InputRateLimiter rate = new InputRateLimiter();
            try
            {
                while (!Stopping)
                {
                    Packet packet = NativeProtocol.ReadClient(stream, false);
                    long now = inputClock();
                    if (!rate.TryConsume()) throw new ProtocolException("input", "input-rate");
                    Interlocked.Exchange(ref lastRead, now);
                    if (packet.Kind == 0x30) { if (clipboard == null) throw new ProtocolException("protocol"); clipboard.Handle(packet.Payload); }
                    else if (packet.Kind == 0x35) { if (videoControl == null) throw new ProtocolException("protocol"); videoControl.Submit(VideoControlProtocol.Request(packet.Payload)); }
                    else if (packet.Kind == 0x32 || packet.Kind == 0x33) { if (quality == null) throw new ProtocolException("protocol"); quality.Handle(packet); }
                    else { if (packet.Kind == 0x24 && clipboard != null) clipboard.Cancel(); input.Accept(packet); }
                }
            }
            catch (ProtocolException error) { RecordTerminalFailure(error.Code); if (!Stopping) Notify(Guidance(error.GuidanceCategory)); Stop(); }
            catch (IOException) { NotifyTransportEnded(); Stop(); }
            catch (SocketException) { NotifyTransportEnded(); Stop(); }
            catch (ObjectDisposedException) { Stop(); }
            catch (Exception) { RecordTerminalFailure(); if (!Stopping) Notify("Session stopped. Check the host before reconnecting."); Stop(); }
        }

        private string[] CaptureExplorerDrag(string nonce)
        {
            InputSession owned;
            lock (gate)
            {
                if (!active || isStopped || videoInputSuspended || !claimedFiles || files == null || !(inputSink is WindowsInputSink))
                    throw new FileTransferException("denied");
                owned = input;
            }
            if (owned == null) throw new FileTransferException("denied");
            return WindowsDragBridge.Capture(owned.AcquireExplorerDrag(nonce), delegate
            {
                lock (gate) return active && !isStopped && !videoInputSuspended && claimedFiles && input == owned;
            });
        }

        private void CancelExplorerDrag(string nonce)
        {
            InputSession owned;
            lock (gate) owned = input;
            if (owned != null) owned.CancelExplorerDrag(nonce);
        }
    }
}
