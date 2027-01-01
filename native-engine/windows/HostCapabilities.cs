// SPDX-License-Identifier: GPL-3.0-only
using System;
using System.Collections.Generic;

namespace Knot.NativePreview
{
    /// <summary>
    /// Opt-in scalar-JSON host capability advertisement negotiated via
    /// capabilitiesVersion=1 in Hello/Ready. Kept pure (no WinForms/Drawing).
    /// </summary>
    internal sealed class HostCapabilities
    {
        internal const int WireVersion = 1;
        internal static readonly HostCapabilities WindowsDefault =
            new HostCapabilities("windows", "h264", "absolute");

        internal readonly string HostOS;
        internal readonly string HostCodecs;
        internal readonly string PointerModes;

        internal HostCapabilities(string hostOS, string hostCodecs, string pointerModes)
        {
            ValidateOS(hostOS);
            ValidateTokenList(hostCodecs, AllowedCodecs);
            ValidateTokenList(pointerModes, AllowedPointerModes);
            HostOS = hostOS;
            HostCodecs = hostCodecs;
            PointerModes = pointerModes;
        }

        private static readonly string[] AllowedOS = new string[] { "windows", "macos" };
        private static readonly string[] AllowedCodecs = new string[] { "h264", "hevc" };
        private static readonly string[] AllowedPointerModes = new string[] { "absolute", "relative", "touch" };

        private static void ValidateOS(string value)
        {
            if (string.IsNullOrEmpty(value) || Array.IndexOf(AllowedOS, value) < 0)
                throw new ProtocolException("protocol");
        }

        private static void ValidateTokenList(string raw, string[] allowed)
        {
            if (string.IsNullOrEmpty(raw) || StrictJson.Utf8.GetByteCount(raw) > 64)
                throw new ProtocolException("protocol");
            string[] pieces = raw.Split(',');
            HashSet<string> seen = new HashSet<string>(StringComparer.Ordinal);
            foreach (string piece in pieces)
            {
                if (string.IsNullOrEmpty(piece) || Array.IndexOf(allowed, piece) < 0 || !seen.Add(piece))
                    throw new ProtocolException("protocol");
            }
            if (seen.Count == 0) throw new ProtocolException("protocol");
        }

        internal static byte[] WithOffer(byte[] ready, HostCapabilities capabilities)
        {
            if (ready == null || capabilities == null) throw new ProtocolException("protocol");
            string json = StrictJson.Utf8.GetString(ready);
            if (json.Length < 2 || json[0] != '{' || json[json.Length - 1] != '}')
                throw new ProtocolException("protocol");
            string extended = json.Substring(0, json.Length - 1)
                + ",\"capabilitiesVersion\":" + WireVersion
                + ",\"hostOS\":" + StrictJson.Quote(capabilities.HostOS)
                + ",\"hostCodecs\":" + StrictJson.Quote(capabilities.HostCodecs)
                + ",\"pointerModes\":" + StrictJson.Quote(capabilities.PointerModes)
                + "}";
            byte[] encoded = StrictJson.Utf8.GetBytes(extended);
            if (encoded.Length > 4096) throw new ProtocolException("protocol");
            return encoded;
        }
    }
}
