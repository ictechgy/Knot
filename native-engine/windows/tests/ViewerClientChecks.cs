// SPDX-License-Identifier: GPL-3.0-only
using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.IO;
using System.Net;
using System.Net.Security;
using System.Net.Sockets;
using System.Security.Authentication;
using System.Threading;

namespace Knot.NativePreview
{
    internal static partial class NativeChecks
    {
        private const string ViewerName = "Synthetic viewer";
        private const string ViewerReadyBase = "{\"v\":1,\"codec\":\"h264-annexb\",\"width\":1280,\"height\":720,\"fps\":60,\"bitrate\":12000000,\"hardwareEncoder\":true";

        private static void ViewerClientChecks()
        {
            Check(ViewerClient.SilenceBudgetSeconds == 10 && ViewerClient.ApprovalTimeoutSeconds == 125 && ViewerEndpointPlanner.MaximumAddresses == 4);
            stage = "viewer-invitation"; ViewerInvitationChecks();
            stage = "viewer-ready"; ViewerReadyChecks();
            stage = "viewer-receive-state"; ViewerReceiveStateChecks();
            stage = "viewer-video-control"; ViewerVideoControlChecks();
            stage = "viewer-endpoint-planner"; ViewerEndpointPlannerChecks();
            stage = "viewer-input-encoder"; ViewerInputEncoderChecks();
            stage = "viewer-decoder-inert"; ViewerDecoderInertChecks();
            stage = "viewer-loopback"; ViewerLoopback(false); ViewerLoopback(true);
            stage = "viewer-declined"; ViewerDeclined();
            stage = "viewer-pin-mismatch"; ViewerPinMismatch();
            stage = "viewer-deadlines"; ViewerApprovalDeadlines(); ViewerSilenceDeadline(); ViewerProtocolViolation();
            stage = "viewer-enrollment"; ViewerEnrollmentAndReconnect();
        }
        private static void ViewerFails(ViewerFailureKind kind, Action action)
        {
            ViewerFailureKind actual = ViewerFailureKind.None;
            try { action(); } catch (ViewerFailureException error) { actual = error.Kind; }
            Check(actual == kind);
        }

        private static string ViewerInvitationText(string address, string port, string pin, string token, string extra = "")
        {
            return ViewerInvitation.Prefix + NativeProtocol.Base64Url(Bytes("{\"v\":1,\"address\":\"" + address + "\",\"port\":" + port +
                ",\"certificateSHA256\":\"" + pin + "\",\"token\":\"" + token + "\"" + extra + "}"));
        }
        private static void ViewerInvitationChecks()
        {
            string pin = new string('a', 64), token = TrustId(7);
            using (RunCertificate certificate = new RunCertificate())
            {
                Check(NativeCertificate.FingerprintHex(certificate.Certificate) == certificate.Pin);
                ViewerInvitation real = ViewerInvitation.Parse(new Invitation().Encode(IPAddress.Parse("192.168.50.2"), 48631, certificate.Pin));
                Check(real.Address.ToString() == "192.168.50.2" && real.Port == 48631 && real.CertificateSHA256 == certificate.Pin && real.Token.Length == 43);
                // The host's own parser reads back exactly what was offered.
                foreach (bool offered in new bool[] { false, true })
                {
                    byte[] claimed; bool files, control, capabilities;
                    Check(NativeProtocol.HelloName(real.Hello("거실 PC", offered, offered), out claimed, out files, out control, out capabilities) == "거실 PC");
                    Check(files && control == offered && capabilities == offered && NativeProtocol.Base64Url(claimed) == real.Token);
                }
                Reject(delegate { real.Hello("line\nbreak", false, true); });
                Reject(delegate { real.Hello("", false, true); });
            }
            foreach (string address in new string[] { "10.0.0.1", "172.16.0.1", "172.31.255.254", "192.168.0.1", "100.64.0.1", "100.127.255.254" })
                Check(ViewerInvitation.Parse(ViewerInvitationText(address, "1", pin, token)).Address.ToString() == address);
            foreach (string address in new string[] { "8.8.8.8", "172.32.0.1", "100.128.0.1", "169.254.1.1", "0.0.0.0", "127.0.0.1", "192.168.1", "192.168.001.1", "0xC0A80001", "::1", "fd00::1", "host", "" })
            {
                string refused = address;
                Reject(delegate { ViewerInvitation.Parse(ViewerInvitationText(refused, "48631", pin, token)); });
            }
            // Loopback is reachable only through the explicit opt-in, and the
            // opt-in admits nothing else.
            Check(ViewerInvitation.Parse(ViewerInvitationText("127.0.0.1", "65535", pin, token), true).Port == 65535);
            Reject(delegate { ViewerInvitation.Parse(ViewerInvitationText("8.8.8.8", "48631", pin, token), true); });
            foreach (string port in new string[] { "0", "65536", "-1", "\"48631\"" })
            {
                string refused = port;
                Reject(delegate { ViewerInvitation.Parse(ViewerInvitationText("10.0.0.1", refused, pin, token)); });
            }
            string valid = ViewerInvitationText("10.0.0.1", "48631", pin, token);
            string[] malformed = {
                null, "", "knot-native:v1:", valid + "=", valid + "\n", " " + valid, valid.Replace(":v1:", ":v2:"), valid.Replace("knot", "KNOT"), valid + "A",
                ViewerInvitationText("10.0.0.1", "48631", pin.ToUpperInvariant(), token), ViewerInvitationText("10.0.0.1", "48631", pin.Substring(1), token),
                ViewerInvitationText("10.0.0.1", "48631", pin, token.Substring(1)), ViewerInvitationText("10.0.0.1", "48631", pin, token.Substring(1) + "!"),
                ViewerInvitationText("10.0.0.1", "48631", pin, token, ",\"extra\":1"), ViewerInvitationText("10.0.0.1", "48631", pin, token, ",\"port\":1"),
                ViewerInvitation.Prefix + NativeProtocol.Base64Url(Bytes("{\"v\":2,\"address\":\"10.0.0.1\",\"port\":1,\"certificateSHA256\":\"" + pin + "\",\"token\":\"" + token + "\"}")),
                ViewerInvitation.Prefix + new string('A', 2048) };
            foreach (string text in malformed) { string refused = text; Reject(delegate { ViewerInvitation.Parse(refused); }); }
        }

        private static ViewerReady ParseReady(string fields) { return new ViewerReady(Bytes(ViewerReadyBase + fields + "}")); }
        private static void ViewerReadyChecks()
        {
            ViewerReady legacy = ParseReady("");
            Check(legacy.Video.Width == 1280 && legacy.Video.Height == 720 && legacy.Video.Fps == 60 && legacy.Video.Bitrate == 12000000);
            Check(legacy.Capabilities == null && legacy.HostOS == null && legacy.Files == null && legacy.ClipboardVersion == 0 && legacy.QualityVersion == 0 &&
                legacy.TrustedVersion == 0 && legacy.VideoControlVersion == 0);
            ViewerReady windows = new ViewerReady(HostCapabilities.WithOffer(Bytes(ViewerReadyBase + "}"), HostCapabilities.WindowsDefault));
            Check(windows.HostOS == "windows" && windows.Capabilities.HostCodecs == "h264" && windows.Capabilities.PointerModes == "absolute");
            string versions = ",\"clipboardVersion\":1,\"qualityVersion\":1,\"trustedVersion\":1,\"videoControlVersion\":1";
            string files = ",\"filesVersion\":2,\"filePort\":48634,\"fileToken\":\"" + TrustId(3) + "\",\"fileRootName\":\"Shared\"";
            ViewerReady mac = ParseReady(versions + files + ",\"capabilitiesVersion\":1,\"hostOS\":\"macos\",\"hostCodecs\":\"h264,hevc\",\"pointerModes\":\"absolute,relative\"");
            Check(mac.HostOS == "macos" && mac.ClipboardVersion == 1 && mac.QualityVersion == 1 && mac.TrustedVersion == 1 && mac.VideoControlVersion == 1);
            Check(mac.Files.Port == 48634 && mac.Files.Token == TrustId(3) && mac.Files.RootName == "Shared");
            string[] refused = {
                ",\"unknown\":1", ",\"v\":1", ",\"clipboardVersion\":2", ",\"clipboardVersion\":true", ",\"videoControlVersion\":1", ",\"filesVersion\":2",
                files.Replace("48634", "48633"), files.Replace("\"filesVersion\":2", "\"filesVersion\":1"), files.Replace(TrustId(3), "short"), files.Replace("Shared", "\\u202e"),
                ",\"capabilitiesVersion\":1", ",\"capabilitiesVersion\":1,\"hostOS\":\"windows\",\"hostCodecs\":\"h264\"",
                ",\"capabilitiesVersion\":2,\"hostOS\":\"windows\",\"hostCodecs\":\"h264\",\"pointerModes\":\"absolute\"",
                ",\"capabilitiesVersion\":1,\"hostOS\":\"linux\",\"hostCodecs\":\"h264\",\"pointerModes\":\"absolute\"",
                ",\"capabilitiesVersion\":1,\"hostOS\":\"macos\",\"hostCodecs\":\"h264,h264\",\"pointerModes\":\"absolute\"" };
            foreach (string fields in refused) { string value = fields; Reject(delegate { ParseReady(value); }); }
            string[][] edits = {
                new string[] { "\"v\":1", "\"v\":2" }, new string[] { "h264-annexb", "hevc-annexb" }, new string[] { "1280", "1281" }, new string[] { "1280", "14" },
                new string[] { "1280", "3842" }, new string[] { "720", "2162" }, new string[] { "\"fps\":60", "\"fps\":61" }, new string[] { "\"fps\":60", "\"fps\":0" },
                new string[] { "12000000", "999999" }, new string[] { "12000000", "40000001" }, new string[] { "true", "false" }, new string[] { "true", "1" }, new string[] { "\"fps\":60,", "" } };
            foreach (string[] edit in edits) { string value = ViewerReadyBase.Replace(edit[0], edit[1]) + "}"; Reject(delegate { new ViewerReady(Bytes(value)); }); }
            Reject(delegate { new ViewerReady(new byte[0]); });
        }

        private static byte[] ViewerUnit(bool keyframe)
        { return keyframe ? Join(Join(NalFixture(1, 7, 4), NalFixture(1, 8, 4)), NalFixture(1, 5, 32)) : NalFixture(1, 1, 32); }
        private static byte[] ViewerVideo(ulong sequence, byte flags, byte[] unit)
        {
            byte[] payload = new byte[17 + unit.Length];
            NativeProtocol.Put64(payload, 0, sequence); NativeProtocol.Put64(payload, 8, sequence * 1000); payload[16] = flags;
            Buffer.BlockCopy(unit, 0, payload, 17, unit.Length); return payload;
        }
        private static ViewerReceiveState ViewerStreaming(bool control, string fields)
        {
            ViewerReceiveState state = new ViewerReceiveState(control, true);
            Check(state.Accept(new Packet(4, new byte[0])) == null && state.Accept(new Packet(2, Bytes(ViewerReadyBase + fields + "}"))) == null && state.Ready != null);
            return state;
        }
        private static byte[] ViewerQuality(uint fps, uint bitrate, byte last)
        { byte[] value = new byte[9]; NativeProtocol.Put32(value, 0, fps); NativeProtocol.Put32(value, 4, bitrate); value[8] = last; return value; }
        private static void ViewerReceiveStateChecks()
        {
            string capabilities = ",\"capabilitiesVersion\":1,\"hostOS\":\"windows\",\"hostCodecs\":\"h264\",\"pointerModes\":\"absolute\"";
            string control = ",\"qualityVersion\":1,\"videoControlVersion\":1", optional = ",\"qualityVersion\":1,\"clipboardVersion\":1";
            Reject(delegate { new ViewerReceiveState(true, false).Accept(new Packet(2, Bytes(ViewerReadyBase + capabilities + "}"))); });
            Reject(delegate { new ViewerReceiveState(false, true).Accept(new Packet(2, Bytes(ViewerReadyBase + control + "}"))); });
            Check(ViewerStreaming(true, control + capabilities).Ready.HostOS == "windows");

            ViewerReceiveState state = ViewerStreaming(false, optional);
            ViewerVideoFrame first = state.Accept(new Packet(3, ViewerVideo(1, 1, ViewerUnit(true))));
            Check(first.Sequence == 1 && first.CaptureMicroseconds == 1000 && first.IsKeyframe && NativeProtocol.Equal(first.AccessUnit, ViewerUnit(true)));
            Check(!state.Accept(new Packet(3, ViewerVideo(2, 0, ViewerUnit(false)))).IsKeyframe);
            Check(state.Accept(new Packet(3, ViewerVideo(9, 0, ViewerUnit(false)))).Sequence == 9 && state.Sequence == 9);
            Check(state.Accept(new Packet(0x34, ViewerQuality(30, 8000000, 1))) == null && state.VideoControl.Actual.Fps == 30 && state.VideoControl.Actual.Bitrate == 8000000);
            ClipboardRequest copied = new ClipboardRequest(1, new byte[16], "");
            Check(state.Accept(new Packet(0x31, ClipboardProtocol.Response(copied, 0, "복사"))) == null);
            Check(state.Accept(new Packet(127, NativeProtocol.Error("timeout"))) == null && state.HostErrorCode == "timeout");
            Reject(delegate { state.Accept(new Packet(4, new byte[0])); }); // An authored error is the last packet.

            byte[] clipboardWrite = ClipboardProtocol.Response(copied, 0, "x"); clipboardWrite[0] = 2;
            Packet[] violations = {
                new Packet(2, Bytes(ViewerReadyBase + "}")), new Packet(3, ViewerVideo(1, 1, ViewerUnit(true))), new Packet(3, ViewerVideo(0, 1, ViewerUnit(true))),
                new Packet(3, ViewerVideo(2, 2, ViewerUnit(false))), new Packet(3, ViewerVideo(2, 1, ViewerUnit(false))), new Packet(3, ViewerVideo(2, 0, ViewerUnit(true))),
                new Packet(3, ViewerVideo(2, 1, NalFixture(1, 5, 32))), new Packet(3, ViewerVideo(2, 0, new byte[] { 9, 9, 9, 9, 9 })), new Packet(3, new byte[17]),
                new Packet(4, new byte[1]), new Packet(0x34, ViewerQuality(61, 8000000, 0)), new Packet(0x34, ViewerQuality(30, 999999, 0)), new Packet(0x34, ViewerQuality(30, 8000000, 2)),
                new Packet(0x34, new byte[8]), new Packet(0x36, new byte[45]), new Packet(0x31, new byte[18]), new Packet(0x31, clipboardWrite),
                new Packet(127, Bytes("{\"code\":\"unknown\"}")), new Packet(127, Bytes("{\"code\":\"auth\",\"detail\":1}")), new Packet(1, new byte[1]), new Packet(0x25, new byte[0]) };
            foreach (Packet violation in violations)
            {
                Packet refused = violation;
                ViewerReceiveState live = ViewerStreaming(false, optional);
                live.Accept(new Packet(3, ViewerVideo(1, 1, ViewerUnit(true))));
                Reject(delegate { live.Accept(refused); });
                Reject(delegate { live.Accept(new Packet(4, new byte[0])); }); // Fails closed: nothing revives it.
            }
            foreach (byte kind in new byte[] { 0x31, 0x34, 0x36 })
            {
                byte refused = kind; byte[] payload = kind == 0x34 ? ViewerQuality(30, 8000000, 0) : kind == 0x36 ? new byte[45] : ClipboardProtocol.Response(copied, 0, "");
                Reject(delegate { ViewerStreaming(false, "").Accept(new Packet(refused, payload)); }); // Not offered by this host.
            }
            Reject(delegate { new ViewerReceiveState(false, true).Accept(new Packet(3, ViewerVideo(1, 1, ViewerUnit(true)))); });
            Reject(delegate { ViewerStreaming(false, "").Accept(new Packet(3, ViewerVideo(2, 1, ViewerUnit(true)))); });

            // Lengths are refused from the header alone: none of these streams
            // contains the payload that its header announces.
            foreach (byte[] header in new byte[][] {
                new byte[] { 2, 0, 0, 0, 0 }, new byte[] { 2, 0, 0, 16, 1 }, new byte[] { 3, 0, 0, 0, 17 }, new byte[] { 3, 0, 64, 0, 1 }, new byte[] { 3, 255, 255, 255, 255 },
                new byte[] { 4, 0, 0, 0, 1 }, new byte[] { 0x34, 0, 0, 0, 8 }, new byte[] { 0x36, 0, 0, 0, 46 }, new byte[] { 0x31, 0, 0, 0, 17 }, new byte[] { 127, 0, 0, 0, 129 }, new byte[] { 0x20, 0, 0, 0, 4 } })
            { byte[] bytes = header; Reject(delegate { ViewerWire.ReadServer(new MemoryStream(bytes), true); }); }
            Reject(delegate { ViewerWire.ReadServer(new MemoryStream(new byte[] { 3, 0, 1, 0, 0 }), false); }); // No video buffer before Ready.
        }

        private static VideoControlRequest ViewerControl(byte operation, ulong id, uint width = 0, uint height = 0, uint fps = 0, uint bitrate = 0)
        { return new VideoControlRequest { Operation = operation, Id = id, Config = new MediaConfig { Width = width, Height = height, Fps = fps, Bitrate = bitrate } }; }
        private static Packet ViewerControlStatus(VideoControlRequest request, ulong epoch, byte outcome, byte reason, bool paused, uint width, uint height, ulong next)
        {
            MediaInfo info = new MediaInfo { Width = width, Height = height, Fps = 60, Bitrate = 12000000 };
            return new Packet(0x36, VideoControlProtocol.Status(request, epoch, outcome, reason, paused, info, next));
        }
        private static void ViewerVideoControlChecks()
        {
            string control = ",\"qualityVersion\":1,\"videoControlVersion\":1";
            VideoControlRequest profile = ViewerControl(1, 1, 1920, 1080, 60, 20000000), pause = ViewerControl(2, 2), resume = ViewerControl(3, 3);
            ViewerReceiveState state = ViewerStreaming(true, control);
            state.Accept(new Packet(3, ViewerVideo(1, 1, ViewerUnit(true))));
            state.ExpectVideoControl(profile);
            state.Accept(ViewerControlStatus(profile, 0, 0, 0, false, 1280, 720, 0));
            state.Accept(new Packet(3, ViewerVideo(2, 0, ViewerUnit(false)))); // The old epoch drains first.
            state.Accept(ViewerControlStatus(profile, 1, 1, 0, false, 1920, 1080, 3));
            Check(state.VideoControl.Epoch == 1 && state.VideoControl.Actual.Width == 1920 && !state.VideoControl.Paused);
            state.Accept(new Packet(3, ViewerVideo(3, 1, ViewerUnit(true))));
            state.ExpectVideoControl(pause);
            state.Accept(ViewerControlStatus(pause, 1, 0, 0, false, 1920, 1080, 0));
            state.Accept(ViewerControlStatus(pause, 1, 1, 0, true, 1920, 1080, 0));
            Check(state.VideoControl.Paused);
            state.ExpectVideoControl(resume);
            state.Accept(ViewerControlStatus(resume, 1, 0, 0, true, 1920, 1080, 0));
            state.Accept(ViewerControlStatus(resume, 2, 1, 0, false, 1920, 1080, 4));
            Check(state.Accept(new Packet(3, ViewerVideo(4, 1, ViewerUnit(true)))).Sequence == 4);

            Reject(delegate { ViewerStreaming(true, control).Accept(ViewerControlStatus(profile, 0, 0, 0, false, 1280, 720, 0)); }); // Unsolicited.
            Reject(delegate { ViewerStreaming(true, control).ExpectVideoControl(ViewerControl(2, 2)); }); // The first id is always 1.
            Reject(delegate { ViewerStreaming(false, "").ExpectVideoControl(profile); });
            Packet[] afterPreparing = {
                ViewerControlStatus(profile, 0, 0, 0, false, 1280, 720, 0), ViewerControlStatus(profile, 2, 1, 0, false, 1920, 1080, 2), ViewerControlStatus(profile, 1, 1, 0, false, 1920, 1080, 3),
                ViewerControlStatus(profile, 1, 1, 0, false, 2560, 1440, 2), ViewerControlStatus(profile, 1, 3, 4, false, 1920, 1080, 2), ViewerControlStatus(profile, 1, 3, 1, false, 1280, 720, 2),
                ViewerControlStatus(profile, 0, 1, 0, true, 1280, 720, 0), ViewerControlStatus(profile, 0, 2, 0, false, 1280, 720, 0), ViewerControlStatus(ViewerControl(1, 2), 1, 1, 0, false, 1920, 1080, 2) };
            foreach (Packet status in afterPreparing)
            {
                Packet refused = status; ViewerReceiveState live = ViewerStreaming(true, control);
                live.Accept(new Packet(3, ViewerVideo(1, 1, ViewerUnit(true)))); live.ExpectVideoControl(profile);
                live.Accept(ViewerControlStatus(profile, 0, 0, 0, false, 1280, 720, 0));
                Reject(delegate { live.Accept(refused); });
            }
        }

        private static void ViewerEndpointPlannerChecks()
        {
            string[] four = { "192.168.0.2", "10.0.0.2", "100.64.0.2", "172.16.0.2" };
            Check(string.Join(" ", ViewerEndpointPlanner.Validate(four[0], four)) == string.Join(" ", four));
            Check(string.Join(" ", ViewerEndpointPlanner.RecordAuthenticated("10.0.0.9", four)) == "10.0.0.9 192.168.0.2 10.0.0.2 100.64.0.2");
            Check(string.Join(" ", ViewerEndpointPlanner.RecordAuthenticated(four[2], four)) == "100.64.0.2 192.168.0.2 10.0.0.2 172.16.0.2");
            Check(string.Join(" ", ViewerEndpointPlanner.ProbeCandidates(four[0], four)) == string.Join(" ", four));
            Check(string.Join(" ", ViewerEndpointPlanner.ProbeCandidates(four[0], four, "10.0.0.9")) == "10.0.0.9 192.168.0.2 10.0.0.2 100.64.0.2");
            Check(string.Join(" ", ViewerEndpointPlanner.ProbeCandidates(four[0], new string[] { four[0], "8.8.8.8", "bad", four[1] }, "8.8.4.4")) == "192.168.0.2 10.0.0.2");
            Check(ViewerEndpointPlanner.ProbeCandidates("127.0.0.1", null).Length == 0 && ViewerEndpointPlanner.ProbeCandidates("127.0.0.1", null, null, true).Length == 1);
            Reject(delegate { ViewerEndpointPlanner.Validate(four[0], new string[] { four[0], four[1], four[2], four[3], "10.0.0.5" }); });
            Reject(delegate { ViewerEndpointPlanner.Validate(four[0], new string[] { four[0], four[0] }); });
            Reject(delegate { ViewerEndpointPlanner.Validate(four[1], four); });
            Reject(delegate { ViewerEndpointPlanner.Validate(four[0], new string[0]); });
            foreach (string address in new string[] { "8.8.8.8", "127.0.0.1", "::1", "10.0.0.01", "", null })
            {
                string refused = address;
                Reject(delegate { ViewerEndpointPlanner.Normalize(refused, four); });
                Reject(delegate { ViewerEndpointPlanner.RecordAuthenticated(four[0], new string[] { four[0], refused }); });
            }
        }

        // Records exact injected values, which the shared FakeInput does not.
        private sealed class RecordingInput : IInputSink
        {
            internal readonly List<string> Events = new List<string>();
            private bool Add(string value) { Events.Add(value); return true; }
            public bool Key(ushort scan, bool extended, bool down) { return Add("key " + scan + " " + extended + " " + down); }
            public bool Text(string text) { return Add("text " + text); }
            public bool ReleaseUnicode() { return true; }
            public bool Pointer(byte action, ushort x, ushort y, CaptureRectangle rectangle) { return Add("pointer " + action + " " + x + " " + y); }
            public bool ReleaseButton(byte button) { return Add("release " + button); }
            public bool Wheel(int vertical, int horizontal) { return Add("wheel " + vertical + " " + horizontal); }
        }
        private static void ViewerInputEncoderChecks()
        {
            RecordingInput sink = new RecordingInput();
            InputSession host = new InputSession(sink, new CaptureRectangle(0, 0, 1280, 720));
            string text = new string('한', 341) + "a"; // Exactly 1024 UTF-8 bytes.
            object[][] cases = {
                new object[] { ViewerInputEncoder.Key(true, 30, false), "20-01-00-1E-00", "key 30 False True" },
                new object[] { ViewerInputEncoder.Key(true, 255, true), "20-01-00-FF-01", "key 255 True True" },
                new object[] { ViewerInputEncoder.Key(false, 30, false), "20-00-00-1E-00", "key 30 False False" },
                new object[] { ViewerInputEncoder.Text("é😀"), "21-C3-A9-F0-9F-98-80", "text é😀" },
                new object[] { ViewerInputEncoder.Text(text), null, "text " + text },
                new object[] { ViewerInputEncoder.Pointer(0, 0, 65535), "22-00-00-00-FF-FF", "pointer 0 0 65535" },
                new object[] { ViewerInputEncoder.Pointer(3, 258, 772), "22-03-01-02-03-04", "pointer 3 258 772" },
                new object[] { ViewerInputEncoder.Wheel(120, 240, "windows"), "23-00-00-00-78-00-00-00-F0", "wheel 120 240" },
                new object[] { ViewerInputEncoder.Wheel(120, 240, "macos"), "23-00-00-00-78-FF-FF-FF-10", "wheel 120 -240" },
                new object[] { ViewerInputEncoder.Wheel(-1200, -1200, "macos"), "23-FF-FF-FB-50-00-00-04-B0", "wheel -1200 1200" },
                new object[] { ViewerInputEncoder.Wheel(0, -120, null), "23-00-00-00-00-FF-FF-FF-88", "wheel 0 -120" },
                new object[] { ViewerInputEncoder.Heartbeat(), "25", null } };
            foreach (object[] item in cases)
            {
                Packet packet = (Packet)item[0];
                MemoryStream wire = new MemoryStream(); ViewerWire.WriteClient(wire, packet);
                byte[] bytes = wire.ToArray();
                Check(NativeProtocol.U32(bytes, 1) == (uint)packet.Payload.Length && bytes.Length == packet.Payload.Length + 5);
                string exact = BitConverter.ToString(bytes, 0, 1) + (packet.Payload.Length == 0 ? "" : "-" + BitConverter.ToString(packet.Payload));
                Check(item[1] == null || exact == (string)item[1]);
                wire.Position = 0; sink.Events.Clear(); host.Accept(NativeProtocol.ReadClient(wire, false));
                Check(item[2] == null ? sink.Events.Count == 0 : sink.Events.Count == 1 && sink.Events[0] == (string)item[2]);
            }
            sink.Events.Clear(); host.Accept(ViewerInputEncoder.ReleaseAll());
            Check(ViewerInputEncoder.ReleaseAll().Kind == 0x24 && sink.Events.Count == 2 && sink.Events.Contains("key 255 True False") && sink.Events.Contains("release 2"));
            Reject(delegate { ViewerInputEncoder.Key(true, 0, false); }); Reject(delegate { ViewerInputEncoder.Key(true, 256, false); });
            foreach (string value in new string[] { null, "", "a\0", "\ud800", new string('a', 513), new string('한', 342) }) { string refused = value; Reject(delegate { ViewerInputEncoder.Text(refused); }); }
            Reject(delegate { ViewerInputEncoder.Pointer(7, 0, 0); });
            Reject(delegate { ViewerInputEncoder.Wheel(1201, 0, "windows"); }); Reject(delegate { ViewerInputEncoder.Wheel(0, int.MinValue, "macos"); });
            Reject(delegate { ViewerInputEncoder.Wheel(0, 0, "linux"); });

            ViewerInputOwnership held = new ViewerInputOwnership();
            Check(!held.AdmitKey(false, 30, false) && held.AdmitKey(true, 30, false) && held.AdmitKey(true, 30, false) && held.AdmitKey(true, 30, true) && held.HeldKeys == 2);
            Check(!held.AdmitPointer(2) && held.AdmitPointer(0) && held.AdmitPointer(1) && held.AdmitPointer(5) && held.HeldButtons == 2 && held.AdmitPointer(2) && held.HeldButtons == 1);
            Check(held.Release().Kind == 0x24 && !held.Holding && !held.AdmitKey(false, 30, false) && !held.AdmitPointer(6));
            for (ushort scan = 1; scan <= 128; ++scan) Check(held.AdmitKey(true, scan, false));
            Check(!held.AdmitKey(true, 129, false) && held.AdmitKey(true, 1, false) && held.AdmitKey(false, 1, false) && held.AdmitKey(true, 129, false));
        }

        private static void ViewerDecoderInertChecks()
        {
            IViewerDecoder decoder = new ViewerNativeDecoder(ViewerPixelFormat.Bgra32);
            Check(!decoder.Submit(new ViewerVideoFrame(ViewerVideo(1, 1, ViewerUnit(true)), 0)) && !((ViewerNativeDecoder)decoder).IsOpen);
            Reject(delegate { decoder.Open(new MediaConfig { Width = 15, Height = 720, Fps = 60, Bitrate = 12000000 }, delegate { }, delegate { }); });
            decoder.Dispose(); decoder.Dispose();
            bool closed = false;
            try { decoder.Open(new MediaConfig { Width = 1280, Height = 720, Fps = 60, Bitrate = 12000000 }, delegate { }, delegate { }); } catch (InvalidOperationException) { closed = true; }
            Check(closed && !((ViewerNativeDecoder)decoder).IsOpen);
        }

        private sealed class RecordingViewer : IViewerSink
        {
            internal readonly List<ulong> Frames = new List<ulong>();
            internal volatile ViewerReady Ready;
            internal volatile ViewerFailureException Ended;
            internal int Ends, Late;
            internal int FrameCount { get { lock (Frames) return Frames.Count; } }
            public void OnReady(ViewerReady ready) { if (Ended != null) ++Late; Ready = ready; }
            public void OnVideo(ViewerVideoFrame frame) { if (Ended != null || Ready == null) ++Late; lock (Frames) Frames.Add(frame.Sequence); }
            public void OnEnded(ViewerFailureException reason) { ++Ends; Ended = reason; }
            internal void CheckEnded(ViewerFailureKind kind, string code = null)
            { WaitFor(delegate { return Ended != null; }); Check(Ends == 1 && Late == 0 && Ended.Kind == kind && Ended.HostCode == code); }
        }
        // Real Annex-B access units through the real host writer, without capture.
        private sealed class AnnexMediaFactory : IMediaFactory
        {
            public IMediaSource Open() { return new Source(); }
            private sealed class Source : IMediaSource
            {
                private uint count;
                public MediaInfo Info { get { return new MediaInfo { Width = 1280, Height = 720, Fps = 60, Bitrate = 12000000, DesktopWidth = 1920, DesktopHeight = 1080, HardwareEncoder = 1 }; } }
                public int Read(byte[] buffer, out uint written, out uint flags, out ulong timestamp)
                {
                    Thread.Sleep(10); byte[] unit = ViewerUnit(count % 5 == 0);
                    Buffer.BlockCopy(unit, 0, buffer, 0, unit.Length);
                    written = (uint)unit.Length; flags = count % 5 == 0 ? 1u : 0u; timestamp = ++count * 10000UL; return 0;
                }
                public void Dispose() { }
            }
        }
        private static bool HostSaw(FakeInput input, string value) { lock (input.Events) return input.Events.Contains(value); }
        private static void ViewerLoopback(bool hostStops)
        {
            FakeInput input = new FakeInput(); RecordingViewer viewer = new RecordingViewer();
            using (HostServer host = new HostServer(IPAddress.Loopback, 0, new AnnexMediaFactory(), input, true, null))
            {
                ++tlsFixtures; host.ApprovalRequested = delegate { host.RespondToApproval(true); }; host.Start();
                using (ViewerClient client = new ViewerClient(ViewerInvitation.Parse(host.GetInvitation(), true), ViewerName, viewer))
                {
                    Check(!client.SendKey(true, 30, false)); // Nothing is sent before Ready.
                    client.Connect();
                    WaitFor(delegate { return viewer.FrameCount >= 7; });
                    Check(viewer.Ready.HostOS == "windows" && viewer.Ready.Capabilities.PointerModes == "absolute" && viewer.Ready.Video.Width == 1280 && client.IsStreaming);
                    Check(client.SendKey(true, 30, false) && client.SendPointer(0, 100, 200) && client.SendPointer(1, 100, 200) && client.SendText("안녕 😀") && client.SendWheel(120, -120));
                    Check(!client.SendKey(false, 31, false) && !client.SendPointer(4, 0, 0)); // Unowned ups never leave.
                    WaitFor(delegate { return HostSaw(input, "wheel"); });
                    Check(input.LastText == "안녕 😀" && HostSaw(input, "key:30:down") && HostSaw(input, "pointer:0") && HostSaw(input, "pointer:1") && !HostSaw(input, "key:30:up"));
                    // Focus loss releases everything; the late physical up is then unowned.
                    Check(client.SendReleaseAll() && !client.SendKey(false, 30, false));
                    WaitFor(delegate { return HostSaw(input, "key:30:up") && HostSaw(input, "pointer:2"); });
                    Check(client.SendKey(true, 42, false) && client.SendPointer(3, 1, 1));
                    WaitFor(delegate { return HostSaw(input, "pointer:3"); });
                    if (hostStops) host.Stop(); else client.Close();
                    WaitFor(delegate { return HostSaw(input, "key:42:up") && HostSaw(input, "pointer:4"); });
                    if (hostStops) { WaitFor(delegate { return viewer.Ended != null; }); Check(viewer.Ends == 1 && viewer.Late == 0 && viewer.Ended.Kind != ViewerFailureKind.Closed); }
                    else viewer.CheckEnded(ViewerFailureKind.Closed);
                    Check(!client.IsStreaming && !client.SendKey(true, 30, false) && !client.SendReleaseAll());
                }
                Check(viewer.Ends == 1);
                for (int i = 0; i < viewer.Frames.Count; ++i) Check(viewer.Frames[i] == (ulong)i + 1);
                host.Stop(); Check(host.WaitStopped(4000));
            }
        }
        private static void ViewerDeclined()
        {
            RecordingViewer viewer = new RecordingViewer();
            using (HostServer host = new HostServer(IPAddress.Loopback, 0, new FakeMediaFactory(), new FakeInput(), true, null))
            {
                ++tlsFixtures; host.ApprovalRequested = delegate { host.RespondToApproval(false); }; host.Start();
                using (ViewerClient client = new ViewerClient(ViewerInvitation.Parse(host.GetInvitation(), true), ViewerName, viewer))
                { client.Connect(); viewer.CheckEnded(ViewerFailureKind.HostError, "declined"); Check(viewer.Ready == null); }
            }
        }

        // A bare pinned-TLS peer that only does what a check tells it to. Every
        // application byte the viewer sends is kept.
        private sealed class ScriptedHost : IDisposable
        {
            private readonly RunCertificate certificate = new RunCertificate();
            private readonly TcpListener listener = new TcpListener(IPAddress.Loopback, 0);
            private readonly MemoryStream received = new MemoryStream();
            private readonly Thread worker;
            private volatile SslStream tls;
            internal volatile bool Finished;
            internal ScriptedHost()
            { ++tlsFixtures; listener.Start(1); worker = new Thread(Run); worker.IsBackground = true; worker.Start(); }
            internal ViewerInvitation Invitation(string pin = null)
            { return ViewerInvitation.Parse(ViewerInvitationText("127.0.0.1", ((IPEndPoint)listener.LocalEndpoint).Port.ToString(), pin ?? certificate.Pin, TrustId(5)), true); }
            internal byte[] Received { get { lock (received) return received.ToArray(); } }
            private void Run()
            {
                try
                {
                    using (TcpClient client = listener.AcceptTcpClient())
                    using (SslStream stream = new SslStream(client.GetStream(), false))
                    {
                        stream.AuthenticateAsServer(certificate.Certificate, false, SslProtocols.Tls12, false);
                        tls = stream; byte[] buffer = new byte[4096]; int count;
                        while ((count = stream.Read(buffer, 0, buffer.Length)) > 0) lock (received) received.Write(buffer, 0, count);
                    }
                }
                catch (IOException) { } catch (AuthenticationException) { } catch (SocketException) { } catch (ObjectDisposedException) { }
                Finished = true;
            }
            internal void Send(byte kind, byte[] payload) { NativeProtocol.Write(tls, kind, payload); tls.Flush(); }
            public void Dispose() { listener.Stop(); worker.Join(4000); certificate.Dispose(); }
        }
        private static void ViewerPinMismatch()
        {
            RecordingViewer viewer = new RecordingViewer();
            using (ScriptedHost host = new ScriptedHost())
            using (ViewerClient client = new ViewerClient(host.Invitation(new string('0', 64)), ViewerName, viewer))
            {
                ViewerFails(ViewerFailureKind.CertificatePinMismatch, client.Connect);
                WaitFor(delegate { return host.Finished; });
                Check(host.Received.Length == 0 && viewer.Ends == 0 && !client.IsStreaming); // Not one byte of Hello.
            }
            // The real host still accepts the same one-use token afterwards, so
            // the refused connection cannot have carried it.
            using (HostServer host = new HostServer(IPAddress.Loopback, 0, new FakeMediaFactory(), new FakeInput(), true, null))
            {
                tlsFixtures += 2; host.ApprovalRequested = delegate { host.RespondToApproval(true); }; host.Start();
                ViewerInvitation real = ViewerInvitation.Parse(host.GetInvitation(), true);
                string forged = ViewerInvitationText("127.0.0.1", real.Port.ToString(), (host.Pin[0] == '0' ? "1" : "0") + host.Pin.Substring(1), real.Token);
                using (ViewerClient client = new ViewerClient(ViewerInvitation.Parse(forged, true), ViewerName, viewer))
                    ViewerFails(ViewerFailureKind.CertificatePinMismatch, client.Connect);
                using (ViewerClient client = new ViewerClient(real, ViewerName, viewer))
                { client.Connect(); WaitFor(delegate { return viewer.Ready != null; }); }
                viewer.CheckEnded(ViewerFailureKind.Closed);
            }
        }

        // A hand-set clock. Counting the reader's own reads shows when a packet
        // has been accounted for, without waiting in real time.
        private sealed class ViewerClock
        {
            private long ticks;
            private int reads;
            internal int Reads { get { return Thread.VolatileRead(ref reads); } }
            internal void Set(int seconds) { Interlocked.Exchange(ref ticks, seconds * Stopwatch.Frequency); }
            internal long Now()
            {
                long now = Interlocked.Read(ref ticks);
                if (Thread.CurrentThread.Name == "Knot native viewer reader") Interlocked.Increment(ref reads);
                return now;
            }
        }
        private static void ViewerHears(ScriptedHost host, ViewerClock clock, byte kind, byte[] payload)
        { int before = clock.Reads; host.Send(kind, payload); WaitFor(delegate { return clock.Reads > before; }); }
        private static void ViewerApprovalDeadlines()
        {
            foreach (bool silent in new bool[] { true, false })
            {
                ViewerClock clock = new ViewerClock(); RecordingViewer viewer = new RecordingViewer();
                using (ScriptedHost host = new ScriptedHost())
                using (ViewerClient client = new ViewerClient(host.Invitation(), ViewerName, viewer, clock.Now))
                {
                    client.Connect(); WaitFor(delegate { return host.Received.Length > 5; });
                    byte[] claimed; bool files, control, capabilities; byte[] sent = host.Received, hello = new byte[NativeProtocol.U32(sent, 1)];
                    Buffer.BlockCopy(sent, 5, hello, 0, hello.Length);
                    Check(sent[0] == 1 && NativeProtocol.HelloName(hello, out claimed, out files, out control, out capabilities) == ViewerName && files && capabilities && !control);
                    clock.Set(64); client.CheckDeadlines(); Check(viewer.Ended == null);
                    if (silent) { clock.Set(65); client.CheckDeadlines(); viewer.CheckEnded(ViewerFailureKind.SilenceTimeout); continue; }
                    ViewerHears(host, clock, 4, new byte[0]);
                    clock.Set(124); client.CheckDeadlines(); Check(viewer.Ended == null);
                    ViewerHears(host, clock, 4, new byte[0]); // A talkative host cannot extend the wait.
                    clock.Set(125); client.CheckDeadlines(); viewer.CheckEnded(ViewerFailureKind.ApprovalTimeout);
                }
            }
        }
        private static void ViewerSilenceDeadline()
        {
            ViewerClock clock = new ViewerClock(); RecordingViewer viewer = new RecordingViewer();
            using (ScriptedHost host = new ScriptedHost())
            using (ViewerClient client = new ViewerClient(host.Invitation(), ViewerName, viewer, clock.Now))
            {
                client.Connect(); WaitFor(delegate { return host.Received.Length > 5; });
                int hello = host.Received.Length;
                clock.Set(50); ViewerHears(host, clock, 2, Bytes(ViewerReadyBase + "}"));
                WaitFor(delegate { return viewer.Ready != null; });
                Check(viewer.Ready.HostOS == null && client.IsStreaming);
                clock.Set(59); client.CheckDeadlines(); Check(viewer.Ended == null);
                ViewerHears(host, clock, 4, new byte[0]);
                clock.Set(68); client.CheckDeadlines(); Check(viewer.Ended == null);
                WaitFor(delegate { byte[] sent = host.Received; return sent.Length >= hello + 5 && sent[hello] == 0x25; }); // The viewer's own heartbeat.
                clock.Set(69); client.CheckDeadlines(); viewer.CheckEnded(ViewerFailureKind.SilenceTimeout);
            }
        }
        private static void ViewerProtocolViolation()
        {
            RecordingViewer viewer = new RecordingViewer();
            using (ScriptedHost host = new ScriptedHost())
            using (ViewerClient client = new ViewerClient(host.Invitation(), ViewerName, viewer))
            {
                client.Connect(); WaitFor(delegate { return host.Received.Length > 5; });
                host.Send(2, Bytes(ViewerReadyBase + "}")); host.Send(3, ViewerVideo(2, 1, ViewerUnit(true)));
                viewer.CheckEnded(ViewerFailureKind.Protocol); Check(viewer.Ready != null && viewer.FrameCount == 0);
            }
        }

        private static HostServer ViewerTrustHost(NativeTrustedDeviceStore store)
        {
            return new HostServer(IPAddress.Loopback, 0, new FakeMediaFactory(), new FakeInput(), true, null, true, Stopwatch.GetTimestamp,
                "Synthetic Windows", syntheticTrustedDevices: store);
        }
        private static void ViewerEnrollmentAndReconnect()
        {
            NativeTrustedDeviceStore store = new NativeTrustedDeviceStore(new MemoryTrustStorage());
            ViewerTrustedDevice registered;
            Reject(delegate { using (ViewerTrustClient strict = new ViewerTrustClient(ViewerName)) strict.Discover(IPAddress.Loopback, 1); });
            using (HostServer host = ViewerTrustHost(store))
            using (ViewerTrustClient trust = new ViewerTrustClient(ViewerName, true, host.TrustedPort))
            {
                host.Start(); ++discoveryFixtures; enrollmentFixtures += 2; tlsFixtures += 2;
                ViewerEnrollmentCandidate[] found = trust.Discover(IPAddress.Loopback, 3000, host.DiscoveryPort);
                Check(found.Length == 1 && found[0].Name == "Synthetic Windows" && found[0].Port == host.EnrollmentPort && found[0].Address.Equals(IPAddress.Loopback));
                string code = host.EnrollmentCode, wrong = code.Substring(0, 7) + (code[7] == '0' ? '1' : '0');
                foreach (string malformed in new string[] { null, "", "1234567", "123456789", "1234567a" }) { string refused = malformed; Reject(delegate { trust.Enroll(found[0], refused); }); }
                ViewerFails(ViewerFailureKind.Authentication, delegate { trust.Enroll(found[0], wrong); });
                ViewerEnrollment enrollment = trust.Enroll(found[0], code);
                Check(!enrollment.IsExpired && enrollment.Invitation.Port == host.Port && enrollment.Invitation.CertificateSHA256 == host.Pin);
                RecordingViewer viewer = new RecordingViewer();
                using (ViewerClient client = new ViewerClient(enrollment.Invitation, ViewerName, viewer))
                {
                    client.Connect(); WaitFor(delegate { return viewer.Ready != null && host.IsActive; });
                    registered = trust.Register(enrollment, found[0].Name);
                    Check(registered.Address == "127.0.0.1" && registered.CertificateSHA256 == host.Pin && store.List()[registered.Id] == ViewerName);
                    Check(NativeProtocol.Equal(store.Key(registered.Id), registered.Secret));
                    ViewerFails(ViewerFailureKind.Trust, delegate { trust.Register(enrollment, found[0].Name); }); // One registration per enrollment.
                }
                viewer.CheckEnded(ViewerFailureKind.Closed); host.Stop(); Check(host.WaitStopped(4000));
            }

            stage = "viewer-trusted-reconnect";
            using (HostServer host = ViewerTrustHost(store))
            using (ViewerTrustClient trust = new ViewerTrustClient(ViewerName, true, host.TrustedPort))
            {
                host.Start(); tlsFixtures += 6;
                // 127.0.0.2 has no listener. Had a refusal below moved on to it,
                // the result would be Transport instead of the refusal itself.
                string[] reachableFirst = { "127.0.0.1", "127.0.0.2" }, unreachableFirst = { "127.0.0.2", "127.0.0.1" };
                ViewerTrustedDevice stale = new ViewerTrustedDevice(registered.Id, "Host", "127.0.0.1", reachableFirst, registered.CertificateSHA256, registered.Secret, true);
                ViewerFails(ViewerFailureKind.CertificatePinMismatch, delegate { trust.ConnectWithFallback(stale); });
                ViewerTrustedDevice unknown = new ViewerTrustedDevice(TrustId(1), "Host", "127.0.0.1", reachableFirst, host.Pin, registered.Secret, true);
                ViewerFails(ViewerFailureKind.Trust, delegate { trust.ConnectWithFallback(unknown); });
                ViewerTrustedDevice forged = new ViewerTrustedDevice(registered.Id, "Host", "127.0.0.1", reachableFirst, host.Pin, new byte[32], true);
                ViewerFails(ViewerFailureKind.Trust, delegate { trust.ConnectWithFallback(forged); });
                ViewerTrustedDevice nowhere = new ViewerTrustedDevice(registered.Id, "Host", "127.0.0.2", new string[] { "127.0.0.2" }, host.Pin, registered.Secret, true);
                ViewerFails(ViewerFailureKind.Transport, delegate { trust.ConnectWithFallback(nowhere); });

                ViewerTrustedDevice roaming = new ViewerTrustedDevice(registered.Id, "Host", "127.0.0.2", unreachableFirst, host.Pin, registered.Secret, true);
                ViewerReconnect reconnect = trust.ConnectWithFallback(roaming);
                Check(string.Join(" ", reconnect.Device.RecentAddresses) == "127.0.0.1 127.0.0.2" && reconnect.Invitation.Port == host.Port);
                ViewerFails(ViewerFailureKind.Busy, delegate { trust.ConnectWithFallback(reconnect.Device); }); // One outstanding grant.
                RecordingViewer viewer = new RecordingViewer();
                using (ViewerClient client = new ViewerClient(reconnect.Invitation, ViewerName, viewer))
                {
                    client.Connect(); WaitFor(delegate { return viewer.Ready != null && host.IsActive; });
                    Check(viewer.Ready.HostOS == "windows");
                    trust.Revoke(reconnect.Device); Check(!store.HasDevices);
                    ViewerFails(ViewerFailureKind.Trust, delegate { trust.ConnectWithFallback(reconnect.Device); });
                }
                trust.Close(); ViewerFails(ViewerFailureKind.Closed, delegate { trust.ConnectWithFallback(reconnect.Device); });
                host.Stop(); Check(host.WaitStopped(4000));
            }
        }
    }
}
