// SPDX-License-Identifier: GPL-3.0-only
using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Threading;

namespace Knot.NativePreview
{
    internal enum ViewerInputKind { Key, Text, Pointer, Wheel, ReleaseAll }

    internal sealed class ViewerInput
    {
        internal readonly ViewerInputKind Kind;
        internal bool Down, Extended;
        internal byte Action;
        internal ushort Scan, X, Y;
        internal string Text;
        internal int Vertical, Horizontal;
        internal ViewerInput(ViewerInputKind kind) { Kind = kind; }
        // Motion may be merged with newer motion. Everything else is an edge
        // that has to arrive, in order.
        internal bool IsMotion { get { return Kind == ViewerInputKind.Wheel || Kind == ViewerInputKind.Pointer && Action == 0; } }
    }

    // Carries input from the UI thread to the socket, so a stalled network never
    // freezes the window. Hosts end a session above 500 packets a second; motion
    // is merged to stay far below that while clicks and keys keep their order.
    internal sealed class ViewerInputPump
    {
        internal const int MaximumQueued = 256;
        private const int MotionMilliseconds = 8, MaximumWheel = 1200;
        private readonly object gate = new object();
        private readonly List<ViewerInput> queue = new List<ViewerInput>();
        private readonly Action<ViewerInput> send;
        private readonly Thread worker;
        private bool started, stopped;

        internal ViewerInputPump(Action<ViewerInput> send)
        {
            if (send == null) throw new ArgumentNullException("send");
            this.send = send;
            worker = new Thread(Run); worker.IsBackground = true; worker.Name = "Knot native viewer input";
        }
        internal int Queued { get { lock (gate) return queue.Count; } }
        internal void Start() { lock (gate) { if (started || stopped) return; started = true; worker.Start(); } }

        // Never blocks. False means the input was not taken.
        internal bool Post(ViewerInput input)
        {
            lock (gate)
            {
                if (stopped) return false;
                if (input.IsMotion && Merge(input)) return true;
                // Some edges would be lost. Letting go of everything is the only
                // state that cannot leave a key or a button stuck on the host.
                if (queue.Count >= MaximumQueued) { Release(); return false; }
                queue.Add(input); Monitor.Pulse(gate); return true;
            }
        }
        // Input still waiting belongs to the focus that was just lost.
        internal void ReleaseAll() { lock (gate) if (!stopped) Release(); }
        private void Release() { queue.Clear(); queue.Add(new ViewerInput(ViewerInputKind.ReleaseAll)); Monitor.Pulse(gate); }

        // Only motion after the last edge may change, or a click would move.
        private bool Merge(ViewerInput next)
        {
            for (int i = queue.Count - 1; i >= 0 && queue[i].IsMotion; --i)
            {
                ViewerInput waiting = queue[i];
                if (waiting.Kind != next.Kind) continue;
                waiting.X = next.X; waiting.Y = next.Y;
                waiting.Vertical = Clamp(waiting.Vertical + next.Vertical); waiting.Horizontal = Clamp(waiting.Horizontal + next.Horizontal);
                return true;
            }
            return false;
        }
        internal static int Clamp(int wheel) { return Math.Max(-MaximumWheel, Math.Min(MaximumWheel, wheel)); }

        private void Run()
        {
            Stopwatch motion = new Stopwatch();
            while (true)
            {
                ViewerInput next;
                lock (gate)
                {
                    while (!stopped && !Due(motion)) { }
                    if (stopped) return;
                    next = queue[0]; queue.RemoveAt(0);
                }
                if (next.IsMotion) motion.Restart();
                // Unsendable input is this viewer's own fault and only costs
                // itself. A failed write has already ended the session.
                try { send(next); } catch (ProtocolException) { }
            }
        }
        // Waits once and reports whether the head of the queue may leave now.
        private bool Due(Stopwatch motion)
        {
            if (queue.Count == 0) { Monitor.Wait(gate); return false; }
            int remaining = queue[0].IsMotion && motion.IsRunning ? MotionMilliseconds - (int)motion.ElapsedMilliseconds : 0;
            if (remaining <= 0) return true;
            Monitor.Wait(gate, remaining); return false;
        }
        internal void Stop(int joinMilliseconds)
        {
            bool join;
            lock (gate) { stopped = true; queue.Clear(); join = started; Monitor.PulseAll(gate); }
            if (join && Thread.CurrentThread != worker) worker.Join(joinMilliseconds);
        }
    }

    // Turns Windows keyboard messages into host input. A key travels as its scan
    // code; a character travels as text only when no physical key produced it,
    // so nothing is ever typed twice.
    internal sealed class ViewerKeyboard
    {
        private const int KeyDown = 0x100, KeyUp = 0x101, SystemKeyDown = 0x104, SystemKeyUp = 0x105;
        private const int Pause = 0x13, Hangul = 0x15, Hanja = 0x19, NumLock = 0x90, ImeProcessed = 0xE5, Packet = 0xE7;
        private readonly Func<bool, ushort, bool, bool> key;
        private readonly Func<string, bool> text;
        private char high;
        internal ViewerKeyboard(Func<bool, ushort, bool, bool> key, Func<string, bool> text) { this.key = key; this.text = text; }

        // True means the message is finished and must not reach the window.
        internal bool Message(int message, long virtualKey, long flags)
        {
            bool down = message == KeyDown || message == SystemKeyDown;
            if (!down && message != KeyUp && message != SystemKeyUp) return false;
            ushort scan = (ushort)((flags >> 16) & 0xFF);
            if (scan == 0 || virtualKey == Packet || virtualKey == ImeProcessed) return false;
            // Pause shares its scan code with Num Lock and has no single code of
            // its own. Num Lock itself is reported as extended but is not.
            if (virtualKey == Pause) return true;
            bool extended = ((flags >> 24) & 1) != 0 && virtualKey != NumLock;
            key(down, scan, extended);
            // Korean language keys may never report their release.
            if (down && (virtualKey == Hangul || virtualKey == Hanja)) key(false, scan, extended);
            return true;
        }
        internal void Character(char value)
        {
            if (char.IsHighSurrogate(value)) { high = value; return; }
            string typed = char.IsLowSurrogate(value) ? high == 0 ? "" : new string(new char[] { high, value }) : char.IsControl(value) ? "" : value.ToString();
            high = (char)0;
            if (typed.Length != 0) text(typed);
        }
    }
}
