// SPDX-License-Identifier: GPL-3.0-only
using System;
using System.Diagnostics;
using System.Threading;

namespace Knot.NativePreview
{
    // Every callback runs on the one reader thread, in wire order, with no lock
    // held. An implementation must hand work to its own UI thread without
    // waiting for it: a thread inside Close is waiting for this reader.
    internal interface IViewerSink
    {
        void OnReady(ViewerReady ready);
        void OnVideo(ViewerVideoFrame frame);
        // Exactly once for every Connect that returned, and always last.
        void OnEnded(ViewerFailureException reason);
    }

    // One claim of one invitation: connect, wait for approval, stream, end. A
    // new session always takes a new invitation and therefore a new instance.
    internal sealed class ViewerClient : IDisposable
    {
        internal const int SilenceBudgetSeconds = 10;
        internal const int ApprovalTimeoutSeconds = 125;
        // The host's person decides within this window, and the host sends a
        // heartbeat every two seconds meanwhile.
        private const int ApprovalSilenceSeconds = 65;
        private const int HeartbeatMilliseconds = 2000, WatchdogMilliseconds = 250, ConnectMilliseconds = 10000,
            ReleaseMilliseconds = 500, JoinMilliseconds = 5000;

        private readonly object gate = new object();
        // Serializes every write, together with the record of what is held, so
        // the packet order and the ownership record always agree.
        private readonly object writeGate = new object();
        private readonly ViewerInvitation invitation;
        private readonly byte[] hello;
        private readonly IViewerSink sink;
        private readonly Func<long> clock;
        private readonly ViewerSecureChannel channel;
        private readonly ViewerReceiveState receive = new ViewerReceiveState(false, true);
        private readonly ViewerInputOwnership ownership = new ViewerInputOwnership();
        private readonly ManualResetEvent ended = new ManualResetEvent(false);
        private readonly Thread reader, heartbeat;
        private Timer watchdog;
        private volatile ViewerReady ready;
        private ViewerFailureException failure;
        private bool started, running, closing;
        private long connectedAt, lastIncoming;

        internal ViewerClient(ViewerInvitation invitation, string viewerName, IViewerSink sink, Func<long> clock = null)
        {
            if (invitation == null || sink == null) throw new ArgumentNullException();
            this.invitation = invitation; this.sink = sink; this.clock = clock ?? Stopwatch.GetTimestamp;
            hello = invitation.Hello(viewerName, false, true);
            channel = new ViewerSecureChannel(invitation.CertificateSHA256);
            reader = new Thread(ReadLoop); reader.IsBackground = true; reader.Name = "Knot native viewer reader";
            heartbeat = new Thread(HeartbeatLoop); heartbeat.IsBackground = true; heartbeat.Name = "Knot native viewer heartbeat";
        }
        internal ViewerReady Ready { get { return ready; } }
        internal bool IsStreaming { get { lock (gate) return ready != null && failure == null && !closing; } }

        // Blocks for the connection, the pinned handshake and Hello only. Hello,
        // which carries the token, is written after the pin has been verified.
        internal void Connect()
        {
            lock (gate)
            {
                if (started) throw new InvalidOperationException("A viewer connection is used once.");
                started = true;
            }
            try
            {
                using (ConnectionDeadline budget = new ConnectionDeadline(ConnectMilliseconds, channel.Close))
                {
                    channel.Open(invitation.Address, invitation.Port);
                    ViewerWire.WriteClient(channel.Stream, new Packet(ViewerWire.HelloKind, hello));
                    if (!budget.TryComplete()) throw new ViewerFailureException(ViewerFailureKind.Transport);
                }
                lock (gate)
                {
                    if (closing) throw new ViewerFailureException(ViewerFailureKind.Closed);
                    connectedAt = clock(); Interlocked.Exchange(ref lastIncoming, connectedAt);
                    running = true; reader.Start(); heartbeat.Start();
                    watchdog = new Timer(delegate { CheckDeadlines(); }, null, WatchdogMilliseconds, WatchdogMilliseconds);
                }
            }
            catch (Exception error)
            {
                ViewerFailureException reason = ViewerFailureException.From(error);
                lock (gate) if (closing) reason = new ViewerFailureException(ViewerFailureKind.Closed);
                End(reason); throw reason;
            }
            finally { Array.Clear(hello, 0, hello.Length); }
        }

        // False means nothing was sent: not streaming, or an up nobody owns.
        // Hosts end a session above 500 packets a second, so a caller that
        // forwards raw pointer motion has to coalesce it first.
        internal bool SendKey(bool down, ushort scan, bool extended)
        {
            Packet packet = ViewerInputEncoder.Key(down, scan, extended);
            lock (writeGate) return IsStreaming && ownership.AdmitKey(down, scan, extended) && Write(packet);
        }
        internal bool SendText(string text)
        {
            Packet packet = ViewerInputEncoder.Text(text);
            lock (writeGate) return IsStreaming && Write(packet);
        }
        internal bool SendPointer(byte action, ushort x, ushort y)
        {
            Packet packet = ViewerInputEncoder.Pointer(action, x, y);
            lock (writeGate) return IsStreaming && ownership.AdmitPointer(action) && Write(packet);
        }
        internal bool SendWheel(int vertical, int horizontal)
        {
            ViewerReady current = ready;
            Packet packet = ViewerInputEncoder.Wheel(vertical, horizontal, current == null ? null : current.HostOS);
            lock (writeGate) return IsStreaming && Write(packet);
        }
        // For focus loss. Later ups for the same keys are then unowned and dropped.
        internal bool SendReleaseAll() { lock (writeGate) return IsStreaming && Write(ownership.Release()); }

        // Requires writeGate. A failed write ends the session for everyone.
        private bool Write(Packet packet)
        {
            try { ViewerWire.WriteClient(channel.Stream, packet); return true; }
            catch (Exception error) { End(ViewerFailureException.From(error)); return false; }
        }
        private void HeartbeatLoop()
        {
            // Sent while waiting for approval too, like the macOS viewer.
            while (!ended.WaitOne(HeartbeatMilliseconds))
                lock (writeGate) if (!Write(ViewerInputEncoder.Heartbeat())) return;
        }
        private void ReadLoop()
        {
            try
            {
                while (true)
                {
                    Packet packet = ViewerWire.ReadServer(channel.Stream, ready != null);
                    Interlocked.Exchange(ref lastIncoming, clock());
                    ViewerVideoFrame frame = receive.Accept(packet);
                    if (receive.HostErrorCode != null) { End(new ViewerFailureException(ViewerFailureKind.HostError, receive.HostErrorCode)); break; }
                    lock (gate) if (failure != null) break;
                    if (packet.Kind == ViewerWire.ReadyKind) { ready = receive.Ready; Deliver(delegate { sink.OnReady(receive.Ready); }); }
                    else if (frame != null) Deliver(delegate { sink.OnVideo(frame); });
                }
            }
            catch (Exception error) { End(ViewerFailureException.From(error)); }
            ViewerFailureException reason;
            lock (gate) reason = failure;
            try { sink.OnEnded(reason); } catch (Exception) { }
        }
        // A sink's own exception is a fault of this process, never of the host.
        private static void Deliver(Action callback)
        {
            try { callback(); }
            catch (Exception) { throw new ViewerFailureException(ViewerFailureKind.Local); }
        }

        private static double Seconds(long from, long to) { return (to - (double)from) / Stopwatch.Frequency; }
        // Never takes writeGate: a blocked write is one of the things it ends.
        internal void CheckDeadlines()
        {
            long now = clock();
            bool waiting = ready == null;
            if (waiting && Seconds(connectedAt, now) >= ApprovalTimeoutSeconds) End(new ViewerFailureException(ViewerFailureKind.ApprovalTimeout));
            else if (Seconds(Interlocked.Read(ref lastIncoming), now) >= (waiting ? ApprovalSilenceSeconds : SilenceBudgetSeconds))
                End(new ViewerFailureException(ViewerFailureKind.SilenceTimeout));
        }
        // The first reason wins; the socket errors it causes are only echoes.
        private void End(ViewerFailureException reason)
        {
            Timer owned;
            lock (gate) { if (failure == null) failure = reason; owned = watchdog; watchdog = null; }
            channel.Close(); ended.Set();
            if (owned != null) owned.Dispose();
        }

        // Returns with the socket closed and, unless called from a callback,
        // with OnEnded delivered. A host also releases held input on its own.
        internal void Close()
        {
            bool release, join;
            lock (gate) { release = !closing && ready != null && failure == null; closing = true; join = running; }
            if (release)
            {
                using (new ConnectionDeadline(ReleaseMilliseconds, channel.Close))
                {
                    if (Monitor.TryEnter(writeGate, ReleaseMilliseconds))
                        try { if (ownership.Holding) Write(ownership.Release()); } finally { Monitor.Exit(writeGate); }
                }
            }
            End(new ViewerFailureException(ViewerFailureKind.Closed));
            if (!join) return;
            if (Thread.CurrentThread != reader) reader.Join(JoinMilliseconds);
            if (Thread.CurrentThread != heartbeat) heartbeat.Join(JoinMilliseconds);
        }
        public void Dispose() { Close(); }
    }
}
