// SPDX-License-Identifier: GPL-3.0-only
using System;
using System.Collections.Generic;
using System.Net;

namespace Knot.NativePreview
{
    internal static partial class NativeChecks
    {
        private static void HostCapabilitiesChecks()
        {
            Check(HostCapabilities.WireVersion == 1);
            Check(HostCapabilities.WindowsDefault.HostOS == "windows");
            Check(HostCapabilities.WindowsDefault.HostCodecs == "h264");
            Check(HostCapabilities.WindowsDefault.PointerModes == "absolute");

            // Valid custom capability combinations (e.g. future macOS host / HEVC / touch).
            HostCapabilities macCaps = new HostCapabilities("macos", "h264,hevc", "absolute,relative,touch");
            Check(macCaps.HostOS == "macos" && macCaps.HostCodecs == "h264,hevc" && macCaps.PointerModes == "absolute,relative,touch");

            // Invalid capability tokens fail closed.
            Reject(delegate { new HostCapabilities("linux", "h264", "absolute"); });
            Reject(delegate { new HostCapabilities("windows", "", "absolute"); });
            Reject(delegate { new HostCapabilities("windows", "h264,h264", "absolute"); });
            Reject(delegate { new HostCapabilities("windows", "vp9", "absolute"); });
            Reject(delegate { new HostCapabilities("windows", "h264", "absolute,joystick"); });
            Reject(delegate { new HostCapabilities("windows", "h264", "absolute,absolute"); });

            // HelloName accepts optional capabilitiesVersion=1 and preserves legacy shapes.
            string token = NativeProtocol.Base64Url(new byte[32]);
            byte[] parsedToken;
            bool files, videoControl, capabilities;
            string legacyName = NativeProtocol.HelloName(
                Bytes("{\"v\":1,\"token\":\"" + token + "\",\"name\":\"Mac viewer\"}"),
                out parsedToken, out files, out videoControl, out capabilities);
            Check(legacyName == "Mac viewer" && !files && !videoControl && !capabilities);

            string optedName = NativeProtocol.HelloName(
                Bytes("{\"v\":1,\"token\":\"" + token + "\",\"name\":\"Mac viewer\",\"filesVersion\":2,\"videoControlVersion\":1,\"capabilitiesVersion\":1}"),
                out parsedToken, out files, out videoControl, out capabilities);
            Check(optedName == "Mac viewer" && files && videoControl && capabilities);

            Reject(delegate
            {
                byte[] badTok; bool f, vc, cap;
                NativeProtocol.HelloName(
                    Bytes("{\"v\":1,\"token\":\"" + token + "\",\"name\":\"Mac viewer\",\"capabilitiesVersion\":2}"),
                    out badTok, out f, out vc, out cap);
            });
            Reject(delegate
            {
                byte[] badTok; bool f, vc, cap;
                NativeProtocol.HelloName(
                    Bytes("{\"v\":1,\"token\":\"" + token + "\",\"name\":\"Mac viewer\",\"capabilitiesVersion\":true}"),
                    out badTok, out f, out vc, out cap);
            });

            // Ready offer appends exact scalar keys.
            MediaInfo info = new MediaInfo { Width = 1920, Height = 1080, Fps = 60, Bitrate = 20000000, DesktopWidth = 1920, DesktopHeight = 1080, HardwareEncoder = 1 };
            byte[] extended = HostCapabilities.WithOffer(info.Ready(), HostCapabilities.WindowsDefault);
            Dictionary<string, object> ready = StrictJson.Parse(extended,
                "v", "codec", "width", "height", "fps", "bitrate", "hardwareEncoder",
                "capabilitiesVersion", "hostOS", "hostCodecs", "pointerModes");
            Check(StrictJson.Integer(ready, "capabilitiesVersion", 1, 1) == 1);
            Check(StrictJson.String(ready, "hostOS") == "windows");
            Check(StrictJson.String(ready, "hostCodecs") == "h264");
            Check(StrictJson.String(ready, "pointerModes") == "absolute");

            // End-to-end loopback: HostServer emits capabilities ONLY when viewer opts in.
            VerifyHostCapabilitiesLoopback(false);
            VerifyHostCapabilitiesLoopback(true);
        }

        private static void VerifyHostCapabilitiesLoopback(bool requestCapabilities)
        {
            FakeMediaFactory media = new FakeMediaFactory();
            FakeInput sink = new FakeInput();
            using (HostServer server = new HostServer(IPAddress.Loopback, 0, media, sink, true, null))
            {
                ++tlsFixtures;
                server.ApprovalRequested = delegate { server.RespondToApproval(true); };
                string token = Token(server), pin = server.Pin;
                server.Start();
                using (TlsClient client = new TlsClient(server, pin))
                {
                    string helloJson = "{\"v\":1,\"token\":\"" + token + "\",\"name\":\"CapCheck\""
                        + (requestCapabilities ? ",\"capabilitiesVersion\":1" : "") + "}";
                    client.Send(1, Bytes(helloJson));
                    Packet readyPacket = client.ReadNonHeartbeat();
                    Check(readyPacket.Kind == 2);
                    if (requestCapabilities)
                    {
                        Dictionary<string, object> ready = StrictJson.Parse(readyPacket.Payload,
                            "v", "codec", "width", "height", "fps", "bitrate", "hardwareEncoder",
                            "capabilitiesVersion", "hostOS", "hostCodecs", "pointerModes");
                        Check(StrictJson.Integer(ready, "capabilitiesVersion", 1, 1) == 1);
                        Check(StrictJson.String(ready, "hostOS") == "windows");
                        Check(StrictJson.String(ready, "hostCodecs") == "h264");
                        Check(StrictJson.String(ready, "pointerModes") == "absolute");
                    }
                    else
                    {
                        Dictionary<string, object> ready = StrictJson.Parse(readyPacket.Payload,
                            "v", "codec", "width", "height", "fps", "bitrate", "hardwareEncoder");
                        Check(!ready.ContainsKey("capabilitiesVersion"));
                    }
                }
                server.Stop();
                Check(server.WaitStopped(4000));
            }
        }
    }
}
