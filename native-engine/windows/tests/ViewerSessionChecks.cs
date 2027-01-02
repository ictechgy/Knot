// SPDX-License-Identifier: GPL-3.0-only
using System;
using System.Collections.Generic;
using System.Net;
using System.Runtime.InteropServices;
using System.Threading;

namespace Knot.NativePreview
{
    internal static partial class NativeChecks
    {
        private static void ViewerSessionChecks()
        {
            Check(ViewerNativeDecoder.MaximumPictureBytes == 33177600 && (ulong)ViewerNativeDecoder.MaximumPictureBytes == MediaLimits.MaximumPixels * 4);
            Check(ViewerInputPump.MaximumQueued == 256);
            stage = "viewer-session-viewport"; ViewerViewportChecks();
            stage = "viewer-session-mailbox"; ViewerMailboxChecks();
            stage = "viewer-session-keyboard"; ViewerKeyboardChecks();
            stage = "viewer-session-input-pump"; ViewerInputPumpChecks();
            stage = "viewer-session-saved-hosts"; ViewerSavedHostsChecks();
            stage = "viewer-session-inert"; ViewerSessionInertChecks();
            stage = "viewer-session-invitation"; ViewerSessionInvitation();
            stage = "viewer-session-end"; ViewerSessionEndings();
            stage = "viewer-session-wheel"; ViewerSessionWheel("windows"); ViewerSessionWheel("macos");
            stage = "viewer-session-number"; ViewerSessionNumberAndSavedHost();
        }

        // Returns one solid picture for every access unit it is given.
        private sealed class SolidDecoder : IViewerDecoder
        {
            private Action<ViewerPicture> picture;
            internal MediaConfig Video;
            internal Action Failed;
            internal volatile int Pictures, Disposals, Late;
            public void Open(MediaConfig video, Action<ViewerPicture> picture, Action failed) { Video = video; Failed = failed; this.picture = picture; }
            public bool Submit(ViewerVideoFrame frame)
            {
                if (Disposals != 0) ++Late;
                byte[] pixels = new byte[8 * 4 * 4];
                for (int i = 0; i < pixels.Length; ++i) pixels[i] = i % 4 == 3 ? (byte)255 : (byte)frame.Sequence;
                ++Pictures; picture(new ViewerPicture(8, 4, 32, 128, ViewerPixelFormat.Bgra32, frame.CaptureMicroseconds, pixels)); return true;
            }
            public void Dispose() { ++Disposals; }
        }
        // Stands in for the window: records what it was told, and when.
        private sealed class SessionWindow : IDisposable
        {
            internal readonly SolidDecoder Decoder = new SolidDecoder();
            internal readonly ViewerSessionController Session;
            internal readonly List<ViewerStatus> Seen = new List<ViewerStatus>();
            internal int PicturesReady, DecodersMade;
            internal SessionWindow(ViewerSavedHosts hosts = null, int discoveryPort = EnrollmentProtocol.DiscoveryPort, int trustedPort = TrustedDeviceServer.Port)
            {
                Session = new ViewerSessionController(ViewerName, delegate { ViewerStatus now = Session.Status; lock (Seen) Seen.Add(now); },
                    delegate { Interlocked.Increment(ref PicturesReady); }, delegate { Interlocked.Increment(ref DecodersMade); return Decoder; },
                    hosts ?? new ViewerSavedHosts(new MemoryTrustStorage(), true), true, discoveryPort, trustedPort);
            }
            internal ViewerPhase Phase { get { return Session.Status.Phase; } }
            internal void Until(ViewerPhase phase) { WaitFor(delegate { return Phase == phase; }); }
            internal void CheckForward(params ViewerPhase[] required)
            {
                lock (Seen)
                {
                    for (int i = 1; i < Seen.Count; ++i) Check(Seen[i].Phase >= Seen[i - 1].Phase || Seen[i].Phase == ViewerPhase.Idle);
                    foreach (ViewerPhase phase in required) { ViewerPhase wanted = phase; Check(Seen.Exists(delegate(ViewerStatus seen) { return seen.Phase == wanted; })); }
                }
            }
            public void Dispose() { Session.Dispose(); }
        }

        private static void ViewerViewportChecks()
        {
            ViewerViewport wide = new ViewerViewport(1000, 1000, 1920, 1080), tall = new ViewerViewport(1000, 300, 800, 600), exact = new ViewerViewport(1280, 720, 1280, 720);
            Check(wide.Left == 0 && wide.Width == 1000 && wide.Height == 562 && wide.Top == 219);
            Check(tall.Top == 0 && tall.Height == 300 && tall.Width == 400 && tall.Left == 300);
            Check(exact.Left == 0 && exact.Top == 0 && exact.Width == 1280 && exact.Height == 720);
            foreach (ViewerViewport view in new ViewerViewport[] { wide, tall, exact })
            {
                int right = view.Left + view.Width - 1, bottom = view.Top + view.Height - 1;
                Check(view.NormalizedX(view.Left) == 0 && view.NormalizedY(view.Top) == 0 && view.NormalizedX(right) == 65535 && view.NormalizedY(bottom) == 65535);
                Check(view.NormalizedX(-5000) == 0 && view.NormalizedX(5000) == 65535 && view.NormalizedY(-5000) == 0 && view.NormalizedY(5000) == 65535);
                Check(Math.Abs(view.NormalizedX(view.Left + view.Width / 2) - 32768) < 200 && view.Contains(view.Left, bottom) && !view.Contains(right + 1, bottom) && !view.Contains(right, view.Top - 1));
            }
            foreach (int[] empty in new int[][] { new int[] { 0, 10, 10, 10 }, new int[] { 10, 0, 10, 10 }, new int[] { 10, 10, 0, 10 } })
            { ViewerViewport none = new ViewerViewport(empty[0], empty[1], empty[2], empty[3]); Check(none.Width == 0 && !none.Contains(0, 0) && none.NormalizedX(5) == 0); }
            ViewerViewport sliver = new ViewerViewport(1, 1, 3840, 2160); Check(sliver.Width == 1 && sliver.Height == 1 && sliver.NormalizedX(0) == 0);
        }

        private static ViewerPicture SolidPicture(byte value, uint width = 4, uint height = 2)
        {
            byte[] pixels = new byte[width * height * 4 + 16]; // A reused decoder buffer may be larger.
            for (int i = 0; i < pixels.Length; ++i) pixels[i] = value;
            return new ViewerPicture(width, height, width * 4, width * height * 4, ViewerPixelFormat.Bgra32, value, pixels);
        }
        private static void ViewerMailboxChecks()
        {
            ViewerPictureMailbox mailbox = new ViewerPictureMailbox();
            ViewerPicture source = SolidPicture(1);
            Check(mailbox.Take() == null && mailbox.Publish(source)); // First picture: tell the window once.
            source.Pixels[0] = 99; // The decoder reuses its buffer; the copy must not change.
            for (byte value = 2; value <= 200; ++value) Check(!mailbox.Publish(SolidPicture(value)));
            ViewerImage image = mailbox.Take();
            Check(image.Width == 4 && image.Height == 2 && image.Stride == 16 && image.Pixels.Length == 32 && image.Pixels[0] == 200 && image.Pixels[31] == 200);
            Check(image.CaptureMicroseconds == 200 && mailbox.Dropped == 199 && mailbox.Take() == null);
            // A picture still being painted is never overwritten.
            Check(mailbox.Publish(SolidPicture(7)) && !mailbox.Publish(SolidPicture(8)) && image.Pixels[0] == 200);
            ViewerImage next = mailbox.Take(); Check(!ReferenceEquals(next, image) && next.Pixels[0] == 8);
            mailbox.Return(image); mailbox.Return(next);
            Check(mailbox.Publish(SolidPicture(9, 6, 2)) && mailbox.Take().Width == 6);
            ViewerPicture good = SolidPicture(1);
            ViewerPicture[] refused = { null,
                new ViewerPicture(4, 2, 16, 32, ViewerPixelFormat.Nv12, 0, good.Pixels), new ViewerPicture(4, 2, 20, 40, ViewerPixelFormat.Bgra32, 0, good.Pixels),
                new ViewerPicture(4, 2, 16, 31, ViewerPixelFormat.Bgra32, 0, good.Pixels), new ViewerPicture(4, 2, 16, 32, ViewerPixelFormat.Bgra32, 0, new byte[31]),
                new ViewerPicture(0, 2, 0, 0, ViewerPixelFormat.Bgra32, 0, good.Pixels), new ViewerPicture(65536, 65536, 262144, 0, ViewerPixelFormat.Bgra32, 0, good.Pixels),
                new ViewerPicture(3840, 2162, 15360, 33208320, ViewerPixelFormat.Bgra32, 0, good.Pixels) };
            foreach (ViewerPicture picture in refused) { ViewerPicture bad = picture; ViewerFails(ViewerFailureKind.Local, delegate { mailbox.Publish(bad); }); }
            mailbox.Close(); Check(!mailbox.Publish(good) && mailbox.Take() == null);

            // Rows of a locked bitmap may be padded; the padding stays untouched.
            ViewerImage small = new ViewerImage(2, 2);
            for (int i = 0; i < small.Pixels.Length; ++i) small.Pixels[i] = (byte)(i + 1);
            byte[] target = new byte[24]; GCHandle pinned = GCHandle.Alloc(target, GCHandleType.Pinned);
            try { small.CopyTo(pinned.AddrOfPinnedObject(), 12); } finally { pinned.Free(); }
            for (int i = 0; i < 24; ++i) Check(target[i] == (i % 12 >= 8 ? 0 : i / 12 * 8 + i % 12 + 1));
        }

        private static void ViewerKeyboardChecks()
        {
            List<string> sent = new List<string>();
            ViewerKeyboard keyboard = new ViewerKeyboard(delegate(bool down, ushort scan, bool extended) { sent.Add((down ? "+" : "-") + scan + (extended ? "e" : "")); return true; },
                delegate(string text) { sent.Add(text); return true; });
            // Message, virtual key, lParam flags, whether it is finished, what is sent.
            object[][] cases = {
                new object[] { 0x100, 0x41, 0x001E0001L, true, "+30" }, new object[] { 0x101, 0x41, 0xC01E0001L, true, "-30" },
                new object[] { 0x104, 0x12, 0x21380001L, true, "+56e" }, new object[] { 0x105, 0x12, 0xC1380001L, true, "-56e" },
                new object[] { 0x100, 0x25, 0x014B0001L, true, "+75e" }, new object[] { 0x100, 0x90, 0x01450001L, true, "+69" },
                new object[] { 0x100, 0x13, 0x00450001L, true, "" }, new object[] { 0x100, 0x15, 0x00720001L, true, "+114 -114" },
                new object[] { 0x100, 0xE7, 0x00410001L, false, "" }, new object[] { 0x100, 0xE5, 0x001E0001L, false, "" },
                new object[] { 0x100, 0x41, 0x00000001L, false, "" }, new object[] { 0x102, 0x41, 0x001E0001L, false, "" } };
            foreach (object[] item in cases)
            {
                sent.Clear();
                Check(keyboard.Message((int)item[0], (int)item[1], (long)item[2]) == (bool)item[3] && string.Join(" ", sent.ToArray()) == (string)item[4]);
            }
            sent.Clear();
            foreach (char c in "가\r\t😀") keyboard.Character(c);
            keyboard.Character('\uDE00'); // A lone half of a pair is not a character.
            Check(string.Join(" ", sent.ToArray()) == "가 😀");
        }

        private static ViewerInput Edge(ushort scan) { return new ViewerInput(ViewerInputKind.Key) { Down = true, Scan = scan }; }
        private static ViewerInput Motion(ushort x) { return new ViewerInput(ViewerInputKind.Pointer) { X = x, Y = 1 }; }
        private static ViewerInput Turn(int vertical, int horizontal) { return new ViewerInput(ViewerInputKind.Wheel) { Vertical = vertical, Horizontal = horizontal }; }
        private static void ViewerInputPumpChecks()
        {
            List<string> sent = new List<string>();
            using (ManualResetEvent entered = new ManualResetEvent(false)) using (ManualResetEvent open = new ManualResetEvent(false))
            {
                ViewerInputPump pump = new ViewerInputPump(delegate(ViewerInput input)
                {
                    entered.Set(); open.WaitOne();
                    lock (sent) sent.Add(input.Kind + ":" + input.Scan + ":" + input.X + ":" + input.Vertical + ":" + input.Horizontal);
                    if (input.Scan == 2) throw new ProtocolException("protocol"); // Costs only itself.
                });
                Func<int> count = delegate { lock (sent) return sent.Count; };
                pump.Start(); Check(pump.Post(Edge(1))); Check(entered.WaitOne(4000)); // The socket is now stalled.
                // Motion merges up to the last edge, never across it.
                for (ushort x = 1; x <= 500; ++x) Check(pump.Post(Motion(x)) && pump.Post(Turn(120, -1)));
                Check(pump.Queued == 2 && pump.Post(Edge(2)) && pump.Post(Motion(900)) && pump.Post(Motion(901)) && pump.Queued == 4);
                open.Set(); WaitFor(delegate { return count() == 5; });
                Check(string.Join(" ", sent.ToArray()) == "Key:1:0:0:0 Pointer:0:500:0:0 Wheel:0:0:1200:-500 Key:2:0:0:0 Pointer:0:901:0:0");

                // Losing focus discards what has not left yet.
                sent.Clear(); entered.Reset(); open.Reset(); pump.Post(Edge(3)); Check(entered.WaitOne(4000));
                pump.Post(Edge(4)); pump.Post(Motion(5)); pump.ReleaseAll(); Check(pump.Queued == 1);
                open.Set(); WaitFor(delegate { return count() == 2; }); Check(sent[0] == "Key:3:0:0:0" && sent[1] == "ReleaseAll:0:0:0:0");

                // Too many edges end in a release, never in an unbounded queue.
                sent.Clear(); entered.Reset(); open.Reset(); pump.Post(Edge(5)); Check(entered.WaitOne(4000));
                for (int i = 0; i < ViewerInputPump.MaximumQueued; ++i) Check(pump.Post(Edge(6)));
                Check(!pump.Post(Edge(7)) && pump.Queued == 1);
                open.Set(); WaitFor(delegate { return count() == 2; }); Check(sent[1] == "ReleaseAll:0:0:0:0");
                pump.Stop(4000); pump.ReleaseAll(); Check(!pump.Post(Edge(8)) && pump.Queued == 0 && count() == 2);
            }
            new ViewerInputPump(delegate { }).Stop(4000); // Never started.
        }

        private static ViewerTrustedDevice SavedHost(int number, string address = "127.0.0.1")
        { return new ViewerTrustedDevice(TrustId((byte)number), "Host " + number, address, new string[] { address, "10.0.0.9" }, number.ToString("x64"), EnrollmentProtocol.Random(32), true); }
        private static void ViewerSavedHostsChecks()
        {
            MemoryTrustStorage storage = new MemoryTrustStorage();
            ViewerSavedHosts hosts = new ViewerSavedHosts(storage, true);
            Check(hosts.List().Length == 0 && storage.Reads == 0);
            ViewerTrustedDevice first = SavedHost(1);
            hosts.Save(first); hosts.Save(SavedHost(2));
            ViewerTrustedDevice[] listed = new ViewerSavedHosts(storage, true).List();
            Check(listed.Length == 2 && listed[0].HostName == "Host 2" && listed[1].Id == first.Id && NativeProtocol.Equal(listed[1].Secret, first.Secret));
            Check(listed[1].CertificateSHA256 == first.CertificateSHA256 && string.Join(" ", listed[1].RecentAddresses) == "127.0.0.1 10.0.0.9" && listed[1].ToString() == "Host 1 · 127.0.0.1");
            hosts.Save(new ViewerTrustedDevice(TrustId(9), "Renamed", "10.0.0.1", new string[] { "10.0.0.1" }, first.CertificateSHA256, first.Secret, true));
            Check(hosts.List().Length == 2 && hosts.List()[0].HostName == "Renamed"); // The same certificate is the same host.
            hosts.Forget(TrustId(9)); hosts.Forget(TrustId(9)); Check(hosts.List().Length == 1);
            for (int i = 10; i < 10 + ViewerSavedHosts.Maximum + 3; ++i) hosts.Save(SavedHost(i));
            Check(hosts.List().Length == ViewerSavedHosts.Maximum && hosts.List()[0].HostName == "Host 28");
            byte[] bytes = storage.Read(); storage.Write(Join(bytes, new byte[1]));
            bool refused = false; try { hosts.List(); } catch (System.IO.IOException) { refused = true; } Check(refused);
            using (SessionWindow window = new SessionWindow(hosts)) Check(window.Session.SavedHosts().Length == 0); // Damage never blocks a number.
        }

        private static void ViewerSessionInertChecks()
        {
            MemoryTrustStorage storage = new MemoryTrustStorage(); storage.Write(new byte[] { 1 });
            // Production defaults: constructing and disposing touches nothing.
            using (ViewerSessionController real = new ViewerSessionController(ViewerName, delegate { throw new InvalidOperationException(); }, delegate { throw new InvalidOperationException(); }))
            { Check(real.Status.Phase == ViewerPhase.Idle && real.WaitClosed(0)); real.Disconnect(); real.ReleaseAll(); }
            using (SessionWindow window = new SessionWindow(new ViewerSavedHosts(storage, true)))
            {
                ViewerSessionController session = window.Session;
                Check(window.Phase == ViewerPhase.Idle && session.Status.Text == ViewerStatusCopy.Idle && window.DecodersMade == 0 && storage.Reads == 0 && session.TakePicture() == null);
                ViewerViewport view = new ViewerViewport(100, 100, 100, 100);
                Check(!session.Key(true, 30, false) && !session.Text("a") && !session.Wheel(120, 0) && !session.Pointer(1, view, 5, 5, false));
                session.ReturnPicture(null); session.ReleaseAll(); session.Disconnect(); Check(window.Seen.Count == 0);
                foreach (string entry in new string[] { null, "", "1234567", "123456789", "1234567a", "１２３４５６７８", "knot-native:v1:", "knot-native:v2:AAAA", "http://10.0.0.1" })
                { Check(!session.Connect(entry) && window.Phase == ViewerPhase.Failed && session.Status.Text == ViewerStatusCopy.BadInput); }
                foreach (string address in new string[] { "8.8.8.8", "192.168.1", "host", "::1" })
                { Check(!session.Connect("1234 5678", address) && session.Status.Text == ViewerStatusCopy.BadAddress); }
                Check(window.DecodersMade == 0 && storage.Reads == 0);
                session.Dispose(); Check(!session.Connect("12345678", "127.0.0.1"));
            }
            foreach (ViewerFailureKind kind in Enum.GetValues(typeof(ViewerFailureKind))) Check(ViewerStatusCopy.Failure(new ViewerFailureException(kind)).Length > 0);
            Check(ViewerStatusCopy.Failure(new ViewerFailureException(ViewerFailureKind.HostError, "declined")) != ViewerStatusCopy.Failure(new ViewerFailureException(ViewerFailureKind.HostError, "busy")));
        }

        private static void ViewerSessionInvitation()
        {
            FakeInput input = new FakeInput();
            using (HostServer host = new HostServer(IPAddress.Loopback, 0, new AnnexMediaFactory(), input, true, null))
            using (SessionWindow window = new SessionWindow())
            {
                ++tlsFixtures; host.ApprovalRequested = delegate { host.RespondToApproval(true); }; host.Start();
                ViewerSessionController session = window.Session; string invitation = host.GetInvitation();
                // Pasted text often arrives wrapped.
                Check(session.Connect("  " + invitation.Substring(0, 40) + "\r\n" + invitation.Substring(40) + "\n") && !session.Connect(invitation));
                window.Until(ViewerPhase.Streaming); WaitFor(delegate { return window.PicturesReady > 0 && window.Decoder.Pictures > 5; });
                Check(window.Decoder.Video.Width == 1280 && window.DecodersMade == 1);
                // Nobody painted yet: one notice, one waiting picture, the rest dropped.
                Check(window.PicturesReady == 1 && session.DroppedPictures > 3);
                ViewerImage image = session.TakePicture();
                Check(image.Width == 8 && image.Height == 4 && image.Stride == 32 && image.Pixels.Length == 128 && image.Pixels[0] == image.Pixels[126] && image.Pixels[127] == 255);
                session.ReturnPicture(image); WaitFor(delegate { return window.PicturesReady > 1; });

                ViewerViewport view = new ViewerViewport(200, 100, 100, 100); // Letterboxed left and right of 50..149.
                Check(!session.Pointer(0, view, 10, 50, false) && !session.Pointer(1, view, 10, 50, false) && !session.Pointer(1, new ViewerViewport(), 10, 50, false));
                Check(session.Key(true, 30, false) && session.Text("안녕 😀") && session.Pointer(1, view, 50, 99, false) && session.Wheel(120, 0));
                WaitFor(delegate { return HostSaw(input, "wheel"); });
                Check(HostSaw(input, "key:30:down") && HostSaw(input, "pointer:1") && input.LastText == "안녕 😀" && !HostSaw(input, "key:30:up"));
                Check(session.Pointer(0, view, 5000, 50, true)); // A drag past the edge stays on the edge.
                session.ReleaseAll(); WaitFor(delegate { return HostSaw(input, "key:30:up") && HostSaw(input, "pointer:2"); });

                // Leaving while a key and a button are held lets go of both.
                Check(session.Key(true, 42, false) && session.Pointer(3, view, 100, 50, false)); WaitFor(delegate { return HostSaw(input, "pointer:3"); });
                session.Disconnect(); Check(window.Phase == ViewerPhase.Idle && session.Status.Text == ViewerStatusCopy.Idle);
                Check(!session.Key(true, 31, false) && session.TakePicture() == null); WaitFor(delegate { return HostSaw(input, "key:42:up") && HostSaw(input, "pointer:4"); });
                Check(session.WaitClosed(4000) && window.Decoder.Disposals == 1 && window.Decoder.Late == 0 && session.TakePicture() == null);
                window.CheckForward(ViewerPhase.Pairing, ViewerPhase.Connecting, ViewerPhase.Streaming);
                foreach (ViewerStatus seen in window.Seen) Check(!seen.Text.Contains("knot-native") && seen.Text.Length < 40); // Never shows the capability.
                host.Stop(); Check(host.WaitStopped(4000));
            }
        }

        private static void ViewerSessionEndings()
        {
            using (HostServer host = new HostServer(IPAddress.Loopback, 0, new FakeMediaFactory(), new FakeInput(), true, null))
            using (SessionWindow window = new SessionWindow())
            {
                ++tlsFixtures; host.ApprovalRequested = delegate { host.RespondToApproval(false); }; host.Start();
                Check(window.Session.Connect(host.GetInvitation())); window.Until(ViewerPhase.Failed);
                Check(window.Session.Status.Text == ViewerStatusCopy.Failure(new ViewerFailureException(ViewerFailureKind.HostError, "declined")) && window.Session.WaitClosed(4000) && window.DecodersMade == 0);
            }
            using (ScriptedHost host = new ScriptedHost())
            using (SessionWindow window = new SessionWindow())
            {
                Check(window.Session.Connect(ScriptedText(host))); window.Until(ViewerPhase.Approval);
                Check(window.Session.Status.Text == ViewerStatusCopy.Approval && !window.Session.Key(true, 30, false));
                host.Send(2, Bytes(ViewerReadyBase + "}")); window.Until(ViewerPhase.Streaming);
                // A decoder that breaks ends the session with its own reason, once.
                window.Decoder.Failed(); window.Decoder.Failed(); Check(window.Phase == ViewerPhase.Failed && window.Session.Status.Text == ViewerStatusCopy.Decoder);
                Check(window.Session.WaitClosed(4000) && window.Decoder.Disposals == 1);
            }
            using (ScriptedHost host = new ScriptedHost())
            using (SessionWindow window = new SessionWindow())
            {
                // Closing the window while a host still decides neither waits for it nor reports a failure.
                Check(window.Session.Connect(ScriptedText(host))); window.Until(ViewerPhase.Approval);
                window.Session.Dispose(); Check(window.Phase == ViewerPhase.Idle && window.Session.WaitClosed(0) && window.DecodersMade == 0); WaitFor(delegate { return host.Finished; });
            }
        }
        private static string ScriptedText(ScriptedHost host)
        { ViewerInvitation offer = host.Invitation(); return ViewerInvitationText("127.0.0.1", offer.Port.ToString(), offer.CertificateSHA256, offer.Token); }

        private static void ViewerSessionWheel(string hostOS)
        {
            using (ScriptedHost host = new ScriptedHost())
            using (SessionWindow window = new SessionWindow())
            {
                Check(window.Session.Connect(ScriptedText(host))); window.Until(ViewerPhase.Approval);
                host.Send(2, Bytes(ViewerReadyBase + ",\"capabilitiesVersion\":1,\"hostOS\":\"" + hostOS + "\",\"hostCodecs\":\"h264\",\"pointerModes\":\"absolute\"}"));
                window.Until(ViewerPhase.Streaming); Check(window.Session.Wheel(120, 240) && window.Session.Key(true, 30, false));
                int horizontal = hostOS == "macos" ? -240 : 240; byte[] expected = new byte[13];
                expected[0] = ViewerInputEncoder.WheelKind; expected[4] = 8;
                NativeProtocol.Put32(expected, 5, 120); NativeProtocol.Put32(expected, 9, unchecked((uint)horizontal));
                WaitFor(delegate { return Contains(host.Received, expected); });
            }
        }
        private static bool Contains(byte[] bytes, byte[] wanted)
        {
            for (int i = 0; i + wanted.Length <= bytes.Length; ++i) { int n = 0; while (n < wanted.Length && bytes[i + n] == wanted[n]) ++n; if (n == wanted.Length) return true; }
            return false;
        }

        private static void ViewerSessionNumberAndSavedHost()
        {
            NativeTrustedDeviceStore store = new NativeTrustedDeviceStore(new MemoryTrustStorage());
            ViewerSavedHosts hosts = new ViewerSavedHosts(new MemoryTrustStorage(), true);
            using (HostServer host = ViewerTrustHost(store))
            using (SessionWindow window = new SessionWindow(hosts, host.DiscoveryPort, host.TrustedPort))
            {
                host.Start(); discoveryFixtures += 2; enrollmentFixtures += 2; tlsFixtures += 2; ViewerSessionController session = window.Session;
                string code = host.EnrollmentCode, wrong = code.Substring(0, 7) + (code[7] == '0' ? '1' : '0');
                Check(session.Connect(wrong, "127.0.0.1", null, true)); window.Until(ViewerPhase.Failed);
                Check(session.Status.Text == ViewerStatusCopy.Failure(new ViewerFailureException(ViewerFailureKind.Authentication)) && session.WaitClosed(4000) && !store.HasDevices);
                // The same window tries again, typed the way the host shows it.
                Check(session.Connect(code.Substring(0, 4) + " " + code.Substring(4), " 127.0.0.1 ", null, true)); window.Until(ViewerPhase.Streaming);
                WaitFor(delegate { return session.Status.Text == ViewerStatusCopy.Remembered; });
                ViewerTrustedDevice saved = hosts.List()[0];
                Check(host.IsActive && saved.HostName == "Synthetic Windows" && saved.CertificateSHA256 == host.Pin && store.List()[saved.Id] == ViewerName);
                session.Disconnect(); Check(session.WaitClosed(4000) && window.Decoder.Disposals == 1);
                foreach (ViewerStatus seen in window.Seen) Check(!seen.Text.Contains(code));
                host.Stop(); Check(host.WaitStopped(4000));
            }
            // A host run serves one session, so reconnecting meets the next run.
            // Its certificate is fresh here; a real host keeps the one it registered.
            using (HostServer host = ViewerTrustHost(store))
            using (SessionWindow window = new SessionWindow(hosts, host.DiscoveryPort, host.TrustedPort))
            {
                host.Start(); tlsFixtures += 4; ViewerSessionController session = window.Session;
                ViewerTrustedDevice known = hosts.List()[0];
                // Another certificate at the same address gets no proof, and costs no saved host.
                Check(session.Connect("", "ignored", known)); window.Until(ViewerPhase.Failed);
                Check(session.Status.Text == ViewerStatusCopy.Failure(new ViewerFailureException(ViewerFailureKind.CertificatePinMismatch)) && session.WaitClosed(4000) && hosts.List().Length == 1);
                // A registration the pinned host itself no longer knows is forgotten.
                ViewerTrustedDevice revoked = new ViewerTrustedDevice(TrustId(1), "Revoked", "127.0.0.1", new string[] { "127.0.0.1" }, host.Pin, known.Secret, true);
                hosts.Save(revoked); Check(session.Connect("", null, revoked)); window.Until(ViewerPhase.Failed);
                Check(session.Status.Text == ViewerStatusCopy.Failure(new ViewerFailureException(ViewerFailureKind.Trust)) && session.WaitClosed(4000) && hosts.List().Length == 1);
                ViewerTrustedDevice saved = new ViewerTrustedDevice(known.Id, known.HostName, "127.0.0.1", new string[] { "127.0.0.1" }, host.Pin, known.Secret, true);
                Check(session.Connect(" ", null, saved)); window.Until(ViewerPhase.Streaming); WaitFor(delegate { return host.IsActive; });
                Check(session.Status.Text == ViewerStatusCopy.Streaming && hosts.List().Length == 2 && hosts.List()[0].Id == saved.Id && hosts.List()[0].CertificateSHA256 == host.Pin);
                session.Disconnect(); Check(session.WaitClosed(4000)); host.Stop(); Check(host.WaitStopped(4000));
            }
            // Nobody answers on that address: no number leaves this PC.
            using (SessionWindow window = new SessionWindow(hosts, 1))
            { Check(window.Session.Connect("12345678", "127.0.0.1")); window.Until(ViewerPhase.Failed); Check(window.Session.Status.Text == ViewerStatusCopy.NotFound); }
        }
    }
}
