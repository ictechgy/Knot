// SPDX-License-Identifier: GPL-3.0-only
using System;
using System.Collections.Generic;
using System.IO;
using System.Net;

namespace Knot.NativePreview
{
    // A parsed one-use capability. The token is a secret: this type has no text
    // form, and nothing here may be logged.
    internal sealed class ViewerInvitation
    {
        internal const string Prefix = "knot-native:v1:";
        private const int MaximumText = 2048, MaximumJson = 1536, MaximumHello = 4096;
        internal readonly IPAddress Address;
        internal readonly int Port;
        internal readonly string CertificateSHA256, Token;
        private ViewerInvitation(IPAddress address, int port, string pin, string token)
        { Address = address; Port = port; CertificateSHA256 = pin; Token = token; }

        internal static ViewerInvitation Parse(string text, bool allowLoopback = false)
        {
            if (text == null || text.Length > MaximumText || !text.StartsWith(Prefix, StringComparison.Ordinal))
                throw new ProtocolException("protocol");
            Dictionary<string, object> json = StrictJson.Parse(DecodeJson(text.Substring(Prefix.Length)),
                "v", "address", "port", "certificateSHA256", "token");
            StrictJson.Integer(json, "v", 1, 1);
            IPAddress address;
            if (!ViewerAddress.TryParse(StrictJson.String(json, "address"), allowLoopback, out address)) throw new ProtocolException("protocol");
            string pin = StrictJson.String(json, "certificateSHA256"), token = StrictJson.String(json, "token");
            if (!NativeCertificate.ValidFingerprint(pin) || !ValidToken(token)) throw new ProtocolException("protocol");
            return new ViewerInvitation(address, StrictJson.Integer(json, "port", 1, 65535), pin, token);
        }
        internal static bool ValidToken(string token)
        {
            if (token == null) return false;
            try { byte[] bytes = NativeProtocol.DecodeToken(token); Array.Clear(bytes, 0, bytes.Length); return true; }
            catch (ProtocolException) { return false; }
        }
        private static byte[] DecodeJson(string encoded)
        {
            if (encoded.Length == 0 || encoded.Length % 4 == 1) throw new ProtocolException("protocol");
            foreach (char c in encoded)
                if (!(c >= 'a' && c <= 'z' || c >= 'A' && c <= 'Z' || c >= '0' && c <= '9' || c == '-' || c == '_')) throw new ProtocolException("protocol");
            byte[] bytes;
            try { bytes = Convert.FromBase64String(encoded.Replace('-', '+').Replace('_', '/') + new string('=', (4 - encoded.Length % 4) % 4)); }
            catch (FormatException) { throw new ProtocolException("protocol"); }
            // Re-encoding refuses unused trailing bits, so one invitation has one spelling.
            if (bytes.Length > MaximumJson || NativeProtocol.Base64Url(bytes) != encoded) throw new ProtocolException("protocol");
            return bytes;
        }
        internal byte[] Hello(string viewerName, bool videoControl, bool capabilities)
        {
            NativeProtocol.ValidDisplayName(viewerName);
            byte[] bytes = StrictJson.Utf8.GetBytes("{\"v\":1,\"token\":" + StrictJson.Quote(Token) + ",\"name\":" + StrictJson.Quote(viewerName) +
                ",\"filesVersion\":2" + (videoControl ? ",\"videoControlVersion\":1" : "") + (capabilities ? ",\"capabilitiesVersion\":1" : "") + "}");
            if (bytes.Length > MaximumHello) throw new ProtocolException("protocol");
            return bytes;
        }
    }

    internal sealed class ViewerFileOffer
    {
        private const int OfferedPort = 48634;
        internal readonly int Port;
        internal readonly string Token, RootName;
        internal ViewerFileOffer(Dictionary<string, object> json)
        {
            StrictJson.Integer(json, "filesVersion", 2, 2);
            Port = StrictJson.Integer(json, "filePort", OfferedPort, OfferedPort);
            Token = StrictJson.String(json, "fileToken"); RootName = StrictJson.String(json, "fileRootName");
            if (!ViewerInvitation.ValidToken(Token)) throw new ProtocolException("protocol");
            NativeProtocol.ValidDisplayName(RootName);
        }
    }

    internal sealed class ViewerReady
    {
        private static readonly string[] Base = { "v", "codec", "width", "height", "fps", "bitrate", "hardwareEncoder" };
        private static readonly string[] FileKeys = { "filesVersion", "filePort", "fileToken", "fileRootName" };
        private static readonly string[] CapabilityKeys = { "capabilitiesVersion", "hostOS", "hostCodecs", "pointerModes" };
        private static readonly string[] Optional = {
            "filesVersion", "filePort", "fileToken", "fileRootName", "capabilitiesVersion", "hostOS", "hostCodecs", "pointerModes",
            "clipboardVersion", "qualityVersion", "trustedVersion", "videoControlVersion" };
        internal readonly MediaConfig Video;
        internal readonly ViewerFileOffer Files;
        internal readonly HostCapabilities Capabilities;
        internal readonly int ClipboardVersion, QualityVersion, TrustedVersion, VideoControlVersion;
        // Null for a host that predates capabilities, which is a Windows host.
        internal string HostOS { get { return Capabilities == null ? null : Capabilities.HostOS; } }

        internal ViewerReady(byte[] payload)
        {
            if (payload == null || payload.Length < 1 || payload.Length > 4096) throw new ProtocolException("protocol");
            Dictionary<string, object> json = StrictJson.ParseOptional(payload, Base, Optional);
            StrictJson.Integer(json, "v", 1, 1);
            object hardware = json["hardwareEncoder"];
            if (StrictJson.String(json, "codec") != "h264-annexb" || !(hardware is bool) || !(bool)hardware) throw new ProtocolException("protocol");
            Video = new MediaConfig {
                Width = (uint)StrictJson.Integer(json, "width", 16, (int)MediaLimits.MaximumWidth),
                Height = (uint)StrictJson.Integer(json, "height", 16, (int)MediaLimits.MaximumHeight),
                Fps = (uint)StrictJson.Integer(json, "fps", 1, 60),
                Bitrate = (uint)StrictJson.Integer(json, "bitrate", 1000000, 40000000) };
            if (!MediaLimits.ValidConfig(Video)) throw new ProtocolException("protocol");
            if (WholeGroup(json, FileKeys)) Files = new ViewerFileOffer(json);
            if (WholeGroup(json, CapabilityKeys))
            {
                StrictJson.Integer(json, "capabilitiesVersion", HostCapabilities.WireVersion, HostCapabilities.WireVersion);
                Capabilities = new HostCapabilities(StrictJson.String(json, "hostOS"), StrictJson.String(json, "hostCodecs"), StrictJson.String(json, "pointerModes"));
            }
            ClipboardVersion = Version(json, "clipboardVersion"); QualityVersion = Version(json, "qualityVersion");
            TrustedVersion = Version(json, "trustedVersion"); VideoControlVersion = Version(json, "videoControlVersion");
            if (VideoControlVersion == 1 && QualityVersion != 1) throw new ProtocolException("protocol");
        }
        private static bool WholeGroup(Dictionary<string, object> json, string[] keys)
        {
            int present = 0;
            foreach (string key in keys) if (json.ContainsKey(key)) ++present;
            if (present != 0 && present != keys.Length) throw new ProtocolException("protocol");
            return present != 0;
        }
        private static int Version(Dictionary<string, object> json, string key)
        { return json.ContainsKey(key) ? StrictJson.Integer(json, key, 1, 1) : 0; }
    }

    internal sealed class ViewerVideoFrame
    {
        internal const int HeaderBytes = 17;
        internal readonly ulong Sequence, CaptureMicroseconds;
        internal readonly bool IsKeyframe;
        // One complete Annex-B access unit, owned by this frame.
        internal readonly byte[] AccessUnit;
        internal ViewerVideoFrame(byte[] payload, ulong previous)
        {
            if (payload == null || payload.Length <= HeaderBytes || payload.Length > NativeProtocol.VideoLimit) throw new ProtocolException("protocol");
            Sequence = NativeProtocol.U64(payload, 0); CaptureMicroseconds = NativeProtocol.U64(payload, 8);
            byte flags = payload[16];
            if (Sequence <= previous || previous == 0 && Sequence != 1 || (flags & ~1) != 0) throw new ProtocolException("protocol");
            IsKeyframe = flags == 1;
            AccessUnit = new byte[payload.Length - HeaderBytes];
            Buffer.BlockCopy(payload, HeaderBytes, AccessUnit, 0, AccessUnit.Length);
            try { AnnexB.Validate(AccessUnit, AccessUnit.Length, flags); }
            catch (ProtocolException) { throw new ProtocolException("protocol"); }
        }
    }

    // Every host packet passes through here before anything acts on it. The
    // first violation is terminal: a later packet can never revive the stream.
    internal sealed class ViewerReceiveState
    {
        private static readonly string[] HostCodes = { "auth", "expired", "declined", "busy", "capture", "encoder", "input", "protocol", "timeout", "closed" };
        private readonly bool offeredVideoControl, offeredCapabilities;
        private readonly ViewerVideoControlState videoControl = new ViewerVideoControlState();
        private bool failed;
        internal ViewerReady Ready { get; private set; }
        internal ulong Sequence { get; private set; }
        internal string HostErrorCode { get; private set; }
        internal ViewerVideoControlState VideoControl { get { return videoControl; } }
        internal ViewerReceiveState(bool offeredVideoControl, bool offeredCapabilities)
        { this.offeredVideoControl = offeredVideoControl; this.offeredCapabilities = offeredCapabilities; }

        internal void ExpectVideoControl(VideoControlRequest request)
        {
            if (failed || Ready == null || Ready.VideoControlVersion != 1) throw new ProtocolException("protocol");
            videoControl.Expect(request);
        }
        // Returns a frame for a video packet and null for every other valid one.
        internal ViewerVideoFrame Accept(Packet packet)
        {
            if (failed || packet == null || packet.Payload == null || HostErrorCode != null) throw new ProtocolException("protocol");
            try { return AcceptValid(packet.Kind, packet.Payload); }
            catch { failed = true; throw; }
        }
        private ViewerVideoFrame AcceptValid(byte kind, byte[] payload)
        {
            switch (kind)
            {
                case ViewerWire.ReadyKind:
                    Require(Ready == null);
                    ViewerReady candidate = new ViewerReady(payload);
                    Require((candidate.VideoControlVersion == 0 || offeredVideoControl) && (candidate.Capabilities == null || offeredCapabilities));
                    Ready = candidate; videoControl.Start(candidate.Video); return null;
                case ViewerWire.VideoKind:
                    Require(Ready != null);
                    ViewerVideoFrame frame = new ViewerVideoFrame(payload, Sequence);
                    videoControl.AcceptVideo(frame.Sequence, frame.IsKeyframe);
                    Sequence = frame.Sequence; return frame;
                case ViewerWire.HostHeartbeatKind: Require(payload.Length == 0); return null;
                case ViewerWire.QualityStatusKind:
                    Require(Ready != null && Ready.QualityVersion == 1 && payload.Length == 9);
                    uint fps = NativeProtocol.U32(payload, 0), bitrate = NativeProtocol.U32(payload, 4);
                    Require(fps >= 1 && fps <= 60 && bitrate >= 1000000 && bitrate <= 40000000 && payload[8] <= 1);
                    videoControl.AcceptQuality(fps, bitrate); return null;
                case ViewerWire.VideoControlStatusKind:
                    Require(Ready != null && Ready.VideoControlVersion == 1);
                    videoControl.Accept(new ViewerVideoControlStatus(payload), Sequence); return null;
                case ViewerWire.ClipboardResponseKind:
                    Require(Ready != null && Ready.ClipboardVersion == 1); ValidateClipboard(payload); return null;
                case ViewerWire.ErrorKind: HostErrorCode = ErrorCode(payload, HostCodes); return null;
                default: throw new ProtocolException("protocol");
            }
        }
        private static void Require(bool condition) { if (!condition) throw new ProtocolException("protocol"); }
        // Mirrors ClipboardProtocol.Response: only a successful read carries text.
        private static void ValidateClipboard(byte[] payload)
        {
            Require(payload.Length >= 18 && payload[0] >= 1 && payload[0] <= 2 && payload[1] <= 3);
            string text = ClipboardProtocol.Text(payload, 18, payload.Length - 18);
            Require(text.Length == 0 || payload[0] == 1 && payload[1] == 0);
        }
        internal static string ErrorCode(byte[] payload, string[] allowed)
        {
            Require(payload != null && payload.Length >= 1 && payload.Length <= 128);
            string code = StrictJson.String(StrictJson.Parse(payload, "code"), "code");
            Require(Array.IndexOf(allowed, code) >= 0); return code;
        }
    }

    // The viewer's half of the framing in NativeProtocol, which reads client
    // kinds and writes server kinds.
    internal static class ViewerWire
    {
        internal const byte HelloKind = 1, ReadyKind = 2, VideoKind = 3, HostHeartbeatKind = 4, ClipboardResponseKind = 0x31,
            QualityStatusKind = 0x34, VideoControlStatusKind = 0x36, ErrorKind = 0x7f;
        // The length is refused before its buffer is allocated. Until Ready the
        // host has no reason to make this process hold a large payload.
        internal static Packet ReadServer(Stream stream, bool ready)
        {
            byte[] header = NativeProtocol.ReadExactly(stream, 5);
            byte kind = header[0]; uint length = NativeProtocol.U32(header, 1);
            bool valid = kind == ReadyKind && length >= 1 && length <= 4096 || kind == HostHeartbeatKind && length == 0 ||
                kind == ErrorKind && length >= 1 && length <= 128 || ready && (
                kind == VideoKind && length > ViewerVideoFrame.HeaderBytes && length <= NativeProtocol.VideoLimit ||
                kind == QualityStatusKind && length == 9 || kind == VideoControlStatusKind && length == 45 ||
                kind == ClipboardResponseKind && length >= 18 && length <= ClipboardProtocol.MaximumTextBytes + 18);
            if (!valid) throw new ProtocolException("protocol");
            return new Packet(kind, NativeProtocol.ReadExactly(stream, (int)length));
        }
        // One buffer, one write: a packet is one TLS record whenever it fits.
        internal static void WriteClient(Stream stream, Packet packet)
        {
            byte[] bytes = new byte[packet.Payload.Length + 5];
            bytes[0] = packet.Kind; NativeProtocol.Put32(bytes, 1, (uint)packet.Payload.Length);
            Buffer.BlockCopy(packet.Payload, 0, bytes, 5, packet.Payload.Length);
            stream.Write(bytes, 0, bytes.Length); stream.Flush();
        }
    }

    // Bounded routes to one pinned host. Every route shares the same pin and
    // secret, so a route only says where to look, never whom to trust.
    internal static class ViewerEndpointPlanner
    {
        internal const int MaximumAddresses = 4;

        // A stored record is refused whole rather than quietly repaired.
        internal static string[] Validate(string primary, IList<string> recent, bool allowLoopback = false)
        {
            if (recent == null || recent.Count < 1 || recent.Count > MaximumAddresses || recent[0] != primary) throw new ProtocolException("protocol");
            string[] normalized = Normalize(primary, recent, allowLoopback);
            if (normalized.Length != recent.Count) throw new ProtocolException("protocol");
            return normalized;
        }
        // Primary first, then recent order, without duplicates, oldest dropped.
        internal static string[] Normalize(string primary, IList<string> recent, bool allowLoopback = false)
        {
            List<string> routes = new List<string>();
            Append(routes, primary, allowLoopback, true);
            if (recent != null) foreach (string address in recent) Append(routes, address, allowLoopback, true);
            return Bounded(routes);
        }
        // Only an address that completed pinned TLS and the trust proof is promoted.
        internal static string[] RecordAuthenticated(string authenticated, IList<string> recent, bool allowLoopback = false)
        { return Normalize(authenticated, recent, allowLoopback); }
        // An unusable candidate is skipped here, so a damaged hint cannot block
        // the addresses that still work.
        internal static string[] ProbeCandidates(string primary, IList<string> recent, string preferred = null, bool allowLoopback = false)
        {
            List<string> routes = new List<string>();
            if (preferred != null) Append(routes, preferred, allowLoopback, false);
            Append(routes, primary, allowLoopback, false);
            if (recent != null) foreach (string address in recent) Append(routes, address, allowLoopback, false);
            return Bounded(routes);
        }
        private static void Append(List<string> routes, string address, bool allowLoopback, bool strict)
        {
            IPAddress parsed;
            if (!ViewerAddress.TryParse(address, allowLoopback, out parsed))
            { if (strict) throw new ProtocolException("protocol"); return; }
            if (!routes.Contains(address)) routes.Add(address);
        }
        private static string[] Bounded(List<string> routes)
        {
            if (routes.Count > MaximumAddresses) routes.RemoveRange(MaximumAddresses, routes.Count - MaximumAddresses);
            return routes.ToArray();
        }
    }
}
