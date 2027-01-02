// SPDX-License-Identifier: GPL-3.0-only
using System;

namespace Knot.NativePreview
{
    internal enum ViewerVideoOutcome { Preparing = 0, Applied = 1, Rejected = 2, RolledBack = 3 }

    // One host-confirmed 0x36 status. Actual is what the encoder runs, which is
    // distinct from the bounds the viewer asked for.
    internal sealed class ViewerVideoControlStatus
    {
        private const byte InitializationFailed = 4;
        internal readonly byte Operation, Reason;
        internal readonly ulong RequestId, Epoch, NextSequence;
        internal readonly ViewerVideoOutcome Outcome;
        internal readonly bool Paused;
        internal readonly MediaConfig Actual;
        internal ViewerVideoControlStatus(byte[] bytes)
        {
            if (bytes == null || bytes.Length != 45 || bytes[0] != 1 || bytes[1] < 1 || bytes[1] > 3 ||
                bytes[18] > 3 || bytes[19] > 4 || bytes[20] > 1) throw new ProtocolException("protocol");
            Operation = bytes[1]; RequestId = NativeProtocol.U64(bytes, 2); Epoch = NativeProtocol.U64(bytes, 10);
            Outcome = (ViewerVideoOutcome)bytes[18]; Reason = bytes[19]; Paused = bytes[20] == 1;
            Actual = new MediaConfig { Width = NativeProtocol.U32(bytes, 21), Height = NativeProtocol.U32(bytes, 25),
                Fps = NativeProtocol.U32(bytes, 29), Bitrate = NativeProtocol.U32(bytes, 33) };
            NextSequence = NativeProtocol.U64(bytes, 37);
            bool succeeded = Outcome == ViewerVideoOutcome.Preparing || Outcome == ViewerVideoOutcome.Applied;
            if (RequestId == 0 || !MediaLimits.ValidConfig(Actual) || succeeded != (Reason == 0) ||
                Outcome == ViewerVideoOutcome.RolledBack && Reason != InitializationFailed) throw new ProtocolException("protocol");
        }
    }

    // Ordered reset barriers, checked before any frame reaches a decoder. Only
    // the writer may register the next request, immediately before sending it.
    internal sealed class ViewerVideoControlState
    {
        private const byte Profile = 1, Pause = 2, Resume = 3;
        private MediaConfig actual, acceptedBounds;
        private VideoControlRequest pending;
        private ulong lastRequestId, firstSequence;
        private bool started, preparing;
        internal ulong Epoch { get; private set; }
        internal bool Paused { get; private set; }
        internal MediaConfig Actual { get { return actual; } }

        private static bool Same(MediaConfig a, MediaConfig b)
        { return a.Width == b.Width && a.Height == b.Height && a.Fps == b.Fps && a.Bitrate == b.Bitrate; }
        private static void Require(bool condition) { if (!condition) throw new ProtocolException("protocol"); }

        internal void Start(MediaConfig profile) { actual = profile; acceptedBounds = profile; started = true; }
        internal void Expect(VideoControlRequest request)
        {
            Require(request != null && started && pending == null && firstSequence == 0 && request.Id > lastRequestId &&
                (lastRequestId != 0 || request.Id == 1) && (request.Operation == Pause || request.Operation == Resume ||
                request.Operation == Profile && VideoControlProtocol.Allowed(request.Config)));
            pending = request; lastRequestId = request.Id; preparing = false;
        }
        internal void Accept(ViewerVideoControlStatus status, ulong sequence)
        {
            Require(pending != null && status.RequestId == pending.Id && status.Operation == pending.Operation);
            bool unchanged = status.Epoch == Epoch && status.NextSequence == 0 && Same(status.Actual, actual);
            if (status.Outcome == ViewerVideoOutcome.Preparing)
            {
                Require(!preparing && unchanged && status.Paused == Paused);
                preparing = true; return;
            }
            if (status.Outcome == ViewerVideoOutcome.Rejected) Require(unchanged && status.Paused == Paused);
            else Apply(status, sequence, unchanged);
            pending = null; preparing = false;
        }
        private void Apply(ViewerVideoControlStatus status, ulong sequence, bool unchanged)
        {
            bool applied = status.Outcome == ViewerVideoOutcome.Applied;
            if (applied && pending.Operation == Profile)
                Require(status.Actual.Width <= pending.Config.Width && status.Actual.Height <= pending.Config.Height &&
                    status.Actual.Fps <= pending.Config.Fps && status.Actual.Bitrate <= pending.Config.Bitrate);
            if (status.Paused) Require(applied && pending.Operation == Pause && unchanged && (Paused || preparing));
            else if (status.Epoch == Epoch) Require(applied && !Paused && unchanged && pending.Operation == Resume);
            else
            {
                Require(preparing && Epoch != ulong.MaxValue && status.Epoch == Epoch + 1 && sequence != ulong.MaxValue &&
                    status.NextSequence == sequence + 1 && pending.Operation != Pause && (applied || pending.Operation == Profile));
                if (!applied || pending.Operation == Resume)
                    Require(status.Actual.Width == actual.Width && status.Actual.Height == actual.Height &&
                        status.Actual.Fps <= acceptedBounds.Fps && status.Actual.Bitrate <= acceptedBounds.Bitrate);
                Epoch = status.Epoch; firstSequence = status.NextSequence;
            }
            if (applied && pending.Operation == Profile) acceptedBounds = pending.Config;
            actual = status.Actual; Paused = status.Paused;
        }
        internal void AcceptQuality(uint fps, uint bitrate) { actual.Fps = fps; actual.Bitrate = bitrate; }
        // AnnexB.Validate already tied an IDR to its SPS and PPS.
        internal void AcceptVideo(ulong sequence, bool keyframe)
        {
            Require(!Paused);
            if (firstSequence == 0) return;
            Require(sequence == firstSequence && keyframe);
            firstSequence = 0;
        }
    }
}
