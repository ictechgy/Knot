// SPDX-License-Identifier: GPL-3.0-only
using System;
using System.Collections.Generic;

namespace Knot.NativePreview
{
    // Byte-exact client input packets. Values the host would refuse are refused
    // here first, because one malformed packet ends the whole session.
    internal static class ViewerInputEncoder
    {
        internal const byte KeyKind = 0x20, TextKind = 0x21, PointerKind = 0x22, WheelKind = 0x23,
            ReleaseAllKind = 0x24, HeartbeatKind = 0x25;
        private const int MaximumWheel = 1200, MaximumTextBytes = 1024, MaximumTextUnits = 512;
        private static readonly byte[] Empty = new byte[0];

        internal static Packet Key(bool down, ushort scan, bool extended)
        {
            if (scan < 1 || scan > 255) throw new ProtocolException("protocol");
            return new Packet(KeyKind, new byte[] { down ? (byte)1 : (byte)0, (byte)(scan >> 8), (byte)scan, extended ? (byte)1 : (byte)0 });
        }
        internal static Packet Text(string text)
        {
            if (string.IsNullOrEmpty(text) || text.Length > MaximumTextUnits) throw new ProtocolException("protocol");
            StrictJson.ValidUnicode(text, false);
            byte[] bytes = StrictJson.Utf8.GetBytes(text);
            if (bytes.Length > MaximumTextBytes) throw new ProtocolException("protocol");
            return new Packet(TextKind, bytes);
        }
        // 0 moves. Each button owns an odd down and the following even up:
        // left 1/2, right 3/4, middle 5/6. Coordinates span 0..65535.
        internal static Packet Pointer(byte action, ushort x, ushort y)
        {
            if (action > 6) throw new ProtocolException("protocol");
            return new Packet(PointerKind, new byte[] { action, (byte)(x >> 8), (byte)x, (byte)(y >> 8), (byte)y });
        }
        // Callers always pass the Windows convention, where positive horizontal
        // is right. A macOS host injects positive as left. A host without
        // capabilities is a Windows host that predates them.
        internal static Packet Wheel(int vertical, int horizontal, string targetHostOS)
        {
            if (vertical < -MaximumWheel || vertical > MaximumWheel || horizontal < -MaximumWheel || horizontal > MaximumWheel ||
                !(targetHostOS == null || targetHostOS == "windows" || targetHostOS == "macos")) throw new ProtocolException("protocol");
            byte[] bytes = new byte[8];
            NativeProtocol.Put32(bytes, 0, unchecked((uint)vertical));
            NativeProtocol.Put32(bytes, 4, unchecked((uint)(targetHostOS == "macos" ? -horizontal : horizontal)));
            return new Packet(WheelKind, bytes);
        }
        internal static Packet ReleaseAll() { return new Packet(ReleaseAllKind, Empty); }
        internal static Packet Heartbeat() { return new Packet(HeartbeatKind, Empty); }
    }

    // What this viewer is holding down on the host. The caller serializes access
    // with the writer, so the record and the wire can never disagree on order.
    internal sealed class ViewerInputOwnership
    {
        private const int MaximumKeys = 128;
        private readonly HashSet<int> keys = new HashSet<int>();
        private readonly HashSet<byte> buttons = new HashSet<byte>();
        internal bool Holding { get { return keys.Count != 0 || buttons.Count != 0; } }
        internal int HeldKeys { get { return keys.Count; } }
        internal int HeldButtons { get { return buttons.Count; } }

        // False means the packet must not be sent: an up nobody owns, or a key
        // past the host's own limit, which would otherwise end the session.
        internal bool AdmitKey(bool down, ushort scan, bool extended)
        {
            int id = scan | (extended ? 256 : 0);
            if (!down) return keys.Remove(id);
            if (!keys.Contains(id) && keys.Count >= MaximumKeys) return false;
            keys.Add(id); return true;
        }
        internal bool AdmitPointer(byte action)
        {
            if (action == 0) return true;
            byte button = (byte)((action + 1) / 2);
            if (action % 2 == 0) return buttons.Remove(button);
            buttons.Add(button); return true;
        }
        internal Packet Release()
        {
            keys.Clear(); buttons.Clear();
            return ViewerInputEncoder.ReleaseAll();
        }
    }
}
