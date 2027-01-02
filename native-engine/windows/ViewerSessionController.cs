// SPDX-License-Identifier: GPL-3.0-only
using System;
using System.Net;
using System.Text;
using System.Threading;

namespace Knot.NativePreview
{
    // In the order one connection passes through them.
    internal enum ViewerPhase { Idle, Pairing, Connecting, Approval, Streaming, Failed }

    internal sealed class ViewerStatus
    {
        internal readonly ViewerPhase Phase;
        internal readonly string Text;
        internal ViewerStatus(ViewerPhase phase, string text) { Phase = phase; Text = text; }
        internal bool Active { get { return Phase != ViewerPhase.Idle && Phase != ViewerPhase.Failed; } }
    }

    internal static class ViewerStatusCopy
    {
        internal const string Idle = "연결 안 됨", Finding = "연결할 PC를 찾고 있어요", Checking = "번호를 확인하고 있어요",
            Saved = "저장한 PC에 연결하고 있어요", Connecting = "안전하게 연결하고 있어요", Approval = "상대 PC의 허용을 기다리고 있어요",
            Preparing = "화면을 준비하고 있어요", Streaming = "연결됨", Remembered = "연결됨 · 이 PC를 기억했어요",
            NotRemembered = "연결됨 · 이 PC를 기억하지는 못했어요";
        internal const string BadInput = "8자리 번호나 초대 코드를 확인해주세요", BadAddress = "PC 주소를 확인해주세요",
            NotFound = "번호를 보여주는 PC를 찾지 못했어요", Several = "여러 PC가 번호를 보여주고 있어요. 주소를 입력해주세요",
            Decoder = "이 PC에서 화면을 표시하지 못했어요";

        internal static string Failure(ViewerFailureException reason)
        {
            switch (reason.HostCode)
            {
                case "declined": return "상대 PC에서 연결을 거절했어요";
                case "busy": return "상대 PC가 다른 연결을 사용하고 있어요";
                case "capture": case "encoder": return "상대 PC에서 화면을 보내지 못했어요";
                case "closed": return "상대 PC가 연결을 끝냈어요";
            }
            switch (reason.Kind)
            {
                case ViewerFailureKind.Transport: return "상대 PC와 통신하지 못했어요";
                case ViewerFailureKind.CertificatePinMismatch: case ViewerFailureKind.CertificatePolicy: return "상대 PC의 인증서가 달라 연결하지 않았어요";
                case ViewerFailureKind.Trust: return "등록이 해제된 PC예요. 새 번호로 연결해주세요";
                case ViewerFailureKind.Busy: return "상대 PC가 다른 연결을 사용하고 있어요";
                case ViewerFailureKind.Authentication: return "번호가 맞지 않아요. 새 번호로 다시 시도해주세요";
                case ViewerFailureKind.Expired: return "번호나 코드가 만료됐어요";
                case ViewerFailureKind.ApprovalTimeout: return "상대 PC에서 허용하지 않아 연결을 끝냈어요";
                case ViewerFailureKind.SilenceTimeout: return "상대 PC의 응답이 끊겼어요";
                case ViewerFailureKind.HostError: return reason.HostCode == "auth" || reason.HostCode == "expired" ? "번호나 코드가 만료됐어요" : "상대 PC가 연결을 끝냈어요";
                case ViewerFailureKind.Setup: case ViewerFailureKind.Local: return "이 PC에서 연결을 준비하지 못했어요";
                default: return "상대 PC와 연결 방식이 맞지 않아요";
            }
        }
    }

    // One viewer window's connection, without any window code. Constructing it
    // opens no socket, library or store. Both callbacks run on background
    // threads and must only hand work to the window without waiting for it.
    internal sealed class ViewerSessionController : IDisposable
    {
        private const int ReadyMilliseconds = ViewerClient.ApprovalTimeoutSeconds * 1000, JoinMilliseconds = 3000;
        private readonly object gate = new object();
        private readonly string viewerName;
        private readonly Action changed, pictureReady;
        private readonly Func<IViewerDecoder> decoders;
        private readonly ViewerSavedHosts hosts;
        private readonly bool allowLoopback;
        private readonly int discoveryPort, trustedPort;
        private ViewerStatus status = new ViewerStatus(ViewerPhase.Idle, ViewerStatusCopy.Idle);
        private Attempt current;
        private bool disposed;

        internal ViewerSessionController(string viewerName, Action changed, Action pictureReady, Func<IViewerDecoder> decoders = null, ViewerSavedHosts hosts = null,
            bool allowLoopback = false, int discoveryPort = EnrollmentProtocol.DiscoveryPort, int trustedPort = TrustedDeviceServer.Port)
        {
            EnrollmentProtocol.ValidName(viewerName);
            if (changed == null || pictureReady == null) throw new ArgumentNullException();
            this.viewerName = viewerName; this.changed = changed; this.pictureReady = pictureReady;
            this.decoders = decoders ?? delegate { return new ViewerNativeDecoder(ViewerPixelFormat.Bgra32); };
            this.hosts = hosts ?? new ViewerSavedHosts(new ProtectedViewerHostStorage());
            this.allowLoopback = allowLoopback; this.discoveryPort = discoveryPort; this.trustedPort = trustedPort;
        }
        internal ViewerStatus Status { get { lock (gate) return status; } }
        internal long DroppedPictures { get { Attempt attempt = Current; return attempt == null ? 0 : attempt.Pictures.Dropped; } }
        private Attempt Current { get { lock (gate) return current; } }

        // Opens the saved-host store, so only on the person's request. Damaged or
        // busy storage is an empty list: a number still connects.
        internal ViewerTrustedDevice[] SavedHosts()
        { try { return hosts.List(); } catch (Exception) { return new ViewerTrustedDevice[0]; } }

        // An 8-digit number or a pasted invitation. Without either, the chosen
        // saved host. The address only narrows where a number is looked for.
        // False means no connection was started; Status says why.
        internal bool Connect(string entry, string address = null, ViewerTrustedDevice saved = null, bool remember = false)
        {
            string text = Compact(entry);
            Attempt attempt = new Attempt(this, remember);
            if (text.Length == 0 && saved != null) attempt.Saved = saved;
            else if (text.StartsWith(ViewerInvitation.Prefix, StringComparison.Ordinal))
            {
                try { attempt.Invitation = ViewerInvitation.Parse(text, allowLoopback); }
                catch (ProtocolException) { return Refuse(ViewerStatusCopy.BadInput); }
            }
            else if (IsNumber(text.Replace("-", "")))
            {
                string target = saved != null ? saved.Address : (address ?? "").Trim();
                if (target.Length != 0 && !ViewerAddress.TryParse(target, allowLoopback, out attempt.Target)) return Refuse(ViewerStatusCopy.BadAddress);
                attempt.Number = text.Replace("-", "");
            }
            else return Refuse(ViewerStatusCopy.BadInput);
            lock (gate)
            {
                if (disposed || status.Active) return false;
                current = attempt;
                status = new ViewerStatus(ViewerPhase.Pairing, attempt.Saved != null ? ViewerStatusCopy.Saved :
                    attempt.Number != null ? ViewerStatusCopy.Finding : ViewerStatusCopy.Connecting);
            }
            changed(); attempt.Start(); return true;
        }
        private bool Refuse(string text)
        {
            lock (gate) { if (disposed || status.Active) return false; status = new ViewerStatus(ViewerPhase.Failed, text); }
            changed(); return false;
        }
        // Copied text often carries line breaks or grouping spaces.
        private static string Compact(string entry)
        {
            StringBuilder text = new StringBuilder();
            foreach (char c in entry ?? "") if (!char.IsWhiteSpace(c)) text.Append(c);
            return text.ToString();
        }
        private static bool IsNumber(string text)
        {
            if (text.Length != 8) return false;
            foreach (char c in text) if (c < '0' || c > '9') return false;
            return true;
        }

        // Returns at once. Held input is released and the socket, decoder and
        // threads are closed in the background.
        internal void Disconnect() { Attempt attempt = Current; if (attempt != null) attempt.Finish(new ViewerFailureException(ViewerFailureKind.Closed), null); }
        public void Dispose()
        {
            Attempt attempt;
            lock (gate) { if (disposed) return; disposed = true; attempt = current; }
            if (attempt == null) return;
            attempt.Finish(new ViewerFailureException(ViewerFailureKind.Closed), null); attempt.Join(JoinMilliseconds);
        }
        // For a caller that must see the whole teardown, such as a check.
        internal bool WaitClosed(int milliseconds) { Attempt attempt = Current; return attempt == null || attempt.Join(milliseconds); }

        // Nothing after the end: a late picture must not reappear in a cleared window.
        internal ViewerImage TakePicture() { Attempt attempt = Status.Phase == ViewerPhase.Streaming ? Current : null; return attempt == null ? null : attempt.Pictures.Take(); }
        internal void ReturnPicture(ViewerImage image) { Attempt attempt = Current; if (attempt != null && image != null) attempt.Pictures.Return(image); }

        // Input is taken only while streaming, and never blocks the caller.
        private bool Post(ViewerInput input) { Attempt attempt = Status.Phase == ViewerPhase.Streaming ? Current : null; return attempt != null && attempt.Input.Post(input); }
        internal bool Key(bool down, ushort scan, bool extended) { return Post(new ViewerInput(ViewerInputKind.Key) { Down = down, Scan = scan, Extended = extended }); }
        internal bool Text(string text) { return Post(new ViewerInput(ViewerInputKind.Text) { Text = text }); }
        // Windows convention: positive is away from the person, and right.
        internal bool Wheel(int vertical, int horizontal)
        { return Post(new ViewerInput(ViewerInputKind.Wheel) { Vertical = ViewerInputPump.Clamp(vertical), Horizontal = ViewerInputPump.Clamp(horizontal) }); }
        // A press or a move has to be on the picture. A release always counts,
        // and dragging past an edge stays on that edge.
        internal bool Pointer(byte action, ViewerViewport view, int x, int y, bool dragging)
        {
            if (view.Width == 0 || !view.Contains(x, y) && (action % 2 == 1 || action == 0 && !dragging)) return false;
            return Post(new ViewerInput(ViewerInputKind.Pointer) { Action = action, X = view.NormalizedX(x), Y = view.NormalizedY(y) });
        }
        // For focus loss. Input still waiting is discarded with it.
        internal void ReleaseAll() { Attempt attempt = Current; if (attempt != null) attempt.Input.ReleaseAll(); }

        private bool Move(Attempt attempt, ViewerPhase phase, string text)
        {
            lock (gate)
            {
                // Streaming can begin on the reader thread before the connecting
                // thread reports that it waits. Status never goes backwards.
                if (current != attempt || !status.Active || phase < status.Phase) return false;
                status = new ViewerStatus(phase, text);
            }
            changed(); return true;
        }
        private void End(Attempt attempt, string failure)
        {
            lock (gate)
            {
                if (current != attempt || !status.Active) return;
                status = failure == null ? new ViewerStatus(ViewerPhase.Idle, ViewerStatusCopy.Idle) : new ViewerStatus(ViewerPhase.Failed, failure);
            }
            changed();
        }

        // Everything one connection owns. Its own thread sets the connection up,
        // waits for the end and then closes each part exactly once.
        private sealed class Attempt : IViewerSink
        {
            internal string Number;
            internal IPAddress Target;
            internal ViewerInvitation Invitation;
            internal ViewerTrustedDevice Saved;
            internal readonly ViewerPictureMailbox Pictures = new ViewerPictureMailbox();
            internal readonly ViewerInputPump Input;
            private readonly object gate = new object();
            private readonly ViewerSessionController owner;
            private readonly bool remember;
            private readonly ManualResetEvent ready = new ManualResetEvent(false), finished = new ManualResetEvent(false);
            private readonly Thread worker;
            private ViewerTrustClient trust;
            private ViewerClient client;
            private IViewerDecoder decoder;
            private bool ended;

            internal Attempt(ViewerSessionController owner, bool remember)
            {
                this.owner = owner; this.remember = remember; Input = new ViewerInputPump(Send);
                worker = new Thread(Run); worker.IsBackground = true; worker.Name = "Knot native viewer session";
            }
            internal void Start() { worker.Start(); }
            internal bool Join(int milliseconds) { return Thread.CurrentThread == worker || worker.Join(milliseconds); }

            private void Run()
            {
                try { Open(); }
                catch (Exception error) { Finish(ViewerFailureException.From(error), null); }
                // By now the client is closed, so no callback can reach the decoder.
                finished.WaitOne();
                Input.Stop(JoinMilliseconds);
                IViewerDecoder owned;
                lock (gate) owned = decoder;
                if (owned != null) owned.Dispose();
                Pictures.Close();
            }
            private void Open()
            {
                ViewerEnrollment enrollment = null;
                string hostName = null, preparing = ViewerStatusCopy.Preparing;
                if (Number != null || Saved != null)
                {
                    lock (gate) { if (ended) return; trust = new ViewerTrustClient(owner.viewerName, owner.allowLoopback, owner.trustedPort); }
                    if (Number != null) { enrollment = Pair(out hostName); if (enrollment == null) return; Invitation = enrollment.Invitation; }
                    else Invitation = Reconnect();
                }
                else preparing = ViewerStatusCopy.Approval;
                owner.Move(this, ViewerPhase.Connecting, ViewerStatusCopy.Connecting);
                lock (gate) { if (ended) return; client = new ViewerClient(Invitation, owner.viewerName, this); }
                client.Connect();
                owner.Move(this, ViewerPhase.Approval, preparing);
                if (enrollment == null || !remember) return;
                // Registration is allowed only inside the session it vouches for.
                if (WaitHandle.WaitAny(new WaitHandle[] { finished, ready }, ReadyMilliseconds) != 1) return;
                bool saved = false;
                try { owner.hosts.Save(trust.Register(enrollment, hostName)); saved = true; } catch (Exception) { }
                owner.Move(this, ViewerPhase.Streaming, saved ? ViewerStatusCopy.Remembered : ViewerStatusCopy.NotRemembered);
            }
            // A wrong guess costs the host's number an attempt, so the number is
            // tried only when exactly one host is showing one.
            private ViewerEnrollment Pair(out string hostName)
            {
                hostName = null;
                ViewerEnrollmentCandidate[] found = trust.Discover(Target, port: owner.discoveryPort);
                if (found.Length != 1) { Finish(new ViewerFailureException(ViewerFailureKind.Transport), found.Length == 0 ? ViewerStatusCopy.NotFound : ViewerStatusCopy.Several); return null; }
                owner.Move(this, ViewerPhase.Pairing, ViewerStatusCopy.Checking);
                hostName = found[0].Name;
                string number = Number; Number = null;
                return trust.Enroll(found[0], number);
            }
            private ViewerInvitation Reconnect()
            {
                ViewerReconnect reconnect;
                try { reconnect = trust.ConnectWithFallback(Saved); }
                catch (ViewerFailureException error)
                {
                    // The pinned host itself answered that this registration is gone.
                    if (error.Kind == ViewerFailureKind.Trust) try { owner.hosts.Forget(Saved.Id); } catch (Exception) { }
                    throw;
                }
                try { owner.hosts.Save(reconnect.Device); } catch (Exception) { }
                return reconnect.Invitation;
            }

            public void OnReady(ViewerReady answer)
            {
                IViewerDecoder opened = owner.decoders();
                lock (gate)
                {
                    if (!ended) { decoder = opened; opened = null; }
                }
                if (opened != null) { opened.Dispose(); return; }
                decoder.Open(answer.Video, Show, delegate { Finish(new ViewerFailureException(ViewerFailureKind.Local), ViewerStatusCopy.Decoder); });
                Input.Start(); owner.Move(this, ViewerPhase.Streaming, ViewerStatusCopy.Streaming); ready.Set();
            }
            public void OnVideo(ViewerVideoFrame frame) { decoder.Submit(frame); }
            public void OnEnded(ViewerFailureException reason) { Finish(reason, null); }
            private void Show(ViewerPicture picture) { if (Pictures.Publish(picture)) owner.pictureReady(); }

            private void Send(ViewerInput input)
            {
                switch (input.Kind)
                {
                    case ViewerInputKind.Key: client.SendKey(input.Down, input.Scan, input.Extended); break;
                    case ViewerInputKind.Text: client.SendText(input.Text); break;
                    case ViewerInputKind.Pointer: client.SendPointer(input.Action, input.X, input.Y); break;
                    case ViewerInputKind.Wheel: client.SendWheel(input.Vertical, input.Horizontal); break;
                    default: client.SendReleaseAll(); break;
                }
            }
            // The first reason wins and is shown at once. Closing may wait for the
            // network, so it never runs on the window's or the reader's thread.
            // It happens once: a second Close would cut off the held-input release.
            internal void Finish(ViewerFailureException reason, string text)
            {
                lock (gate) { if (ended) return; ended = true; }
                owner.End(this, reason.Kind == ViewerFailureKind.Closed ? null : text ?? ViewerStatusCopy.Failure(reason));
                ThreadPool.QueueUserWorkItem(delegate
                {
                    try { if (trust != null) trust.Close(); if (client != null) client.Close(); } finally { finished.Set(); }
                });
            }
        }
    }
}
