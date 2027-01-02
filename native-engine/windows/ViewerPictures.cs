// SPDX-License-Identifier: GPL-3.0-only
using System;
using System.Runtime.InteropServices;

namespace Knot.NativePreview
{
    // A private copy of one decoded picture: top-down, tightly packed BGRA.
    internal sealed class ViewerImage
    {
        internal readonly int Width, Height, Stride;
        internal readonly byte[] Pixels;
        internal ulong CaptureMicroseconds;
        internal ViewerImage(int width, int height) { Width = width; Height = height; Stride = width * 4; Pixels = new byte[Stride * height]; }
        // Into a locked bitmap, whose rows may be padded.
        internal void CopyTo(IntPtr target, int targetStride)
        {
            if (targetStride < Stride) throw new ArgumentOutOfRangeException("targetStride");
            for (int y = 0; y < Height; ++y) Marshal.Copy(Pixels, y * Stride, IntPtr.Add(target, y * targetStride), Stride);
        }
    }

    // Newest picture only. The decoder replaces a picture nobody has taken yet,
    // so a slow window loses old pictures and never collects a backlog.
    internal sealed class ViewerPictureMailbox
    {
        private readonly object gate = new object();
        private ViewerImage latest, spare;
        private bool closed;
        private long dropped;
        internal long Dropped { get { lock (gate) return dropped; } }

        // True when the taker has to be told. A picture that replaces one still
        // waiting needs no second message.
        internal bool Publish(ViewerPicture picture)
        {
            if (picture == null || picture.Format != ViewerPixelFormat.Bgra32 || picture.Width < 1 || picture.Height < 1 ||
                (ulong)picture.Width * picture.Height > MediaLimits.MaximumPixels || picture.Stride != picture.Width * 4 ||
                picture.Bytes != picture.Stride * picture.Height || picture.Pixels == null || picture.Pixels.Length < picture.Bytes)
                throw new ViewerFailureException(ViewerFailureKind.Local);
            ViewerImage image;
            lock (gate) { if (closed) return false; image = spare; spare = null; }
            if (image == null || image.Width != picture.Width || image.Height != picture.Height) image = new ViewerImage((int)picture.Width, (int)picture.Height);
            Buffer.BlockCopy(picture.Pixels, 0, image.Pixels, 0, (int)picture.Bytes);
            image.CaptureMicroseconds = picture.CaptureMicroseconds;
            lock (gate)
            {
                if (closed) return false;
                bool replaced = latest != null;
                if (replaced) { ++dropped; spare = latest; }
                latest = image; return !replaced;
            }
        }
        // The taker owns the image until Return, which only recycles its memory.
        internal ViewerImage Take() { lock (gate) { ViewerImage image = latest; latest = null; return image; } }
        internal void Return(ViewerImage image) { lock (gate) if (!closed && spare == null) spare = image; }
        internal void Close() { lock (gate) { closed = true; latest = null; spare = null; } }
    }

    // Where a picture sits inside a window, and what a window point means to
    // the host. Used for both painting and input, so they cannot disagree.
    internal struct ViewerViewport
    {
        internal readonly int Left, Top, Width, Height;
        internal ViewerViewport(int clientWidth, int clientHeight, int pictureWidth, int pictureHeight)
        {
            Left = Top = Width = Height = 0;
            if (clientWidth < 1 || clientHeight < 1 || pictureWidth < 1 || pictureHeight < 1) return;
            double scale = Math.Min((double)clientWidth / pictureWidth, (double)clientHeight / pictureHeight);
            Width = Math.Max(1, Math.Min(clientWidth, (int)Math.Round(pictureWidth * scale)));
            Height = Math.Max(1, Math.Min(clientHeight, (int)Math.Round(pictureHeight * scale)));
            Left = (clientWidth - Width) / 2; Top = (clientHeight - Height) / 2;
        }
        internal bool Contains(int x, int y) { return x >= Left && x < Left + Width && y >= Top && y < Top + Height; }
        // The first visible pixel is 0 and the last is 65535. Points on the
        // letterbox clamp to the nearest edge.
        internal ushort NormalizedX(int x) { return Normalize(x - Left, Width); }
        internal ushort NormalizedY(int y) { return Normalize(y - Top, Height); }
        private static ushort Normalize(int offset, int size)
        { return size < 2 || offset <= 0 ? (ushort)0 : offset >= size - 1 ? ushort.MaxValue : (ushort)Math.Round(offset * 65535.0 / (size - 1)); }
    }
}
