// SPDX-License-Identifier: GPL-3.0-only
using System;
using System.Collections.Generic;
using System.IO;
using System.Runtime.InteropServices;
using System.Threading;

namespace Knot.NativePreview
{
    internal enum ViewerPixelFormat { Nv12 = 0, Bgra32 = 1 }

    // Top-down and tightly packed. Pixels belongs to the decoder and is reused:
    // it is valid only until the callback that received it returns.
    internal sealed class ViewerPicture
    {
        internal readonly uint Width, Height, Stride, Bytes;
        internal readonly ViewerPixelFormat Format;
        internal readonly ulong CaptureMicroseconds;
        internal readonly byte[] Pixels;
        internal ViewerPicture(uint width, uint height, uint stride, uint bytes, ViewerPixelFormat format, ulong captureMicroseconds, byte[] pixels)
        { Width = width; Height = height; Stride = stride; Bytes = bytes; Format = format; CaptureMicroseconds = captureMicroseconds; Pixels = pixels; }
    }

    internal interface IViewerDecoder : IDisposable
    {
        // Callbacks run on the decoder's own thread. Failed is called at most
        // once, and no picture follows it.
        void Open(MediaConfig video, Action<ViewerPicture> picture, Action failed);
        // Never blocks. False means the frame was dropped.
        bool Submit(ViewerVideoFrame frame);
    }

    // Nothing native is touched until Open: constructing, submitting to and
    // disposing an unopened decoder start no thread and load no library.
    internal sealed class ViewerNativeDecoder : IViewerDecoder
    {
        // One 3840x2160 BGRA picture, the largest a validated Ready can announce.
        internal const int MaximumPictureBytes = 33177600;
        private const int MaximumQueued = 8, JoinMilliseconds = 5000;
        private const int Ok = 0, NeedInput = 1, OutputPending = 2, BufferTooSmall = 3;
        [StructLayout(LayoutKind.Sequential, Pack = 4)]
        private struct Config { internal uint Width, Height, Fps, Format; }
        [StructLayout(LayoutKind.Sequential, Pack = 4)]
        private struct Frame { internal uint Width, Height, Stride, Format, Bytes; internal ulong Timestamp; }

        [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
        private static extern IntPtr LoadLibraryEx(string name, IntPtr reserved, uint flags);
        [DllImport("kernel32.dll", CharSet = CharSet.Ansi, SetLastError = true)]
        private static extern IntPtr GetProcAddress(IntPtr module, string name);
        [DllImport("kernel32.dll")] private static extern bool FreeLibrary(IntPtr module);
        [UnmanagedFunctionPointer(CallingConvention.Cdecl)] private delegate IntPtr CreateDelegate(ref Config config, out int error);
        [UnmanagedFunctionPointer(CallingConvention.Cdecl)] private delegate int SubmitDelegate(IntPtr decoder, [In] byte[] unit, uint size, ulong timestamp);
        [UnmanagedFunctionPointer(CallingConvention.Cdecl)] private delegate int ReceiveDelegate(IntPtr decoder, [In, Out] byte[] buffer, uint capacity, out Frame frame);
        [UnmanagedFunctionPointer(CallingConvention.Cdecl)] private delegate int FlushDelegate(IntPtr decoder);
        [UnmanagedFunctionPointer(CallingConvention.Cdecl)] private delegate void CloseDelegate(IntPtr decoder);

        private readonly object gate = new object();
        private readonly Queue<ViewerVideoFrame> queue = new Queue<ViewerVideoFrame>();
        private readonly ViewerPixelFormat format;
        private Action<ViewerPicture> picture;
        private Action failed;
        private Thread worker;
        private MediaConfig video;
        private bool stopped, needKeyframe = true, flushFirst;
        // Everything below is used by the worker thread only.
        private IntPtr library, decoder;
        private SubmitDelegate submit;
        private ReceiveDelegate receive;
        private FlushDelegate flush;
        private CloseDelegate close;
        private byte[] pixels = new byte[0];

        internal ViewerNativeDecoder(ViewerPixelFormat format) { this.format = format; }
        internal bool IsOpen { get { lock (gate) return worker != null && !stopped; } }

        public void Open(MediaConfig video, Action<ViewerPicture> picture, Action failed)
        {
            if (picture == null || failed == null) throw new ArgumentNullException();
            if (!MediaLimits.ValidConfig(video)) throw new ProtocolException("protocol");
            lock (gate)
            {
                if (worker != null || stopped) throw new InvalidOperationException("A viewer decoder is opened once.");
                this.video = video; this.picture = picture; this.failed = failed;
                worker = new Thread(Run); worker.IsBackground = true; worker.Name = "Knot native viewer decoder";
                worker.SetApartmentState(ApartmentState.MTA); worker.Start();
            }
        }
        // A decoder that falls behind shows the newest picture, not a growing
        // delay: the backlog is dropped and decoding resumes at the next keyframe.
        public bool Submit(ViewerVideoFrame frame)
        {
            if (frame == null) throw new ArgumentNullException("frame");
            lock (gate)
            {
                if (worker == null || stopped) return false;
                if (queue.Count >= MaximumQueued) { queue.Clear(); needKeyframe = true; flushFirst = true; }
                if (needKeyframe && !frame.IsKeyframe) return false;
                needKeyframe = false; queue.Enqueue(frame); Monitor.Pulse(gate);
                return true;
            }
        }
        private bool Next(out ViewerVideoFrame frame, out bool reset)
        {
            lock (gate)
            {
                while (queue.Count == 0 && !stopped) Monitor.Wait(gate);
                frame = null; reset = false;
                if (stopped) return false;
                frame = queue.Dequeue(); reset = flushFirst; flushFirst = false;
                return true;
            }
        }
        private void Run()
        {
            bool broken = false;
            try
            {
                Load();
                ViewerVideoFrame frame; bool reset;
                while (Next(out frame, out reset))
                {
                    if (reset) Expect(flush(decoder));
                    Decode(frame);
                }
            }
            catch (Exception) { broken = true; }
            finally { Unload(); }
            lock (gate) { broken = broken && !stopped; stopped = true; queue.Clear(); }
            if (broken) try { failed(); } catch (Exception) { }
        }
        private static void Expect(int status) { if (status != Ok) throw new ViewerFailureException(ViewerFailureKind.Local); }
        private void Decode(ViewerVideoFrame frame)
        {
            int status = submit(decoder, frame.AccessUnit, (uint)frame.AccessUnit.Length, frame.CaptureMicroseconds);
            if (status == OutputPending) { Drain(); status = submit(decoder, frame.AccessUnit, (uint)frame.AccessUnit.Length, frame.CaptureMicroseconds); }
            Expect(status); Drain();
        }
        private void Drain()
        {
            while (true)
            {
                Frame info;
                int status = receive(decoder, pixels, (uint)pixels.Length, out info);
                if (status == NeedInput) return;
                if (status == BufferTooSmall)
                {
                    // At most once per size.
                    if (info.Bytes <= pixels.Length || info.Bytes > MaximumPictureBytes) throw new ViewerFailureException(ViewerFailureKind.Local);
                    pixels = new byte[info.Bytes]; continue;
                }
                Expect(status);
                lock (gate) if (stopped) return;
                picture(new ViewerPicture(info.Width, info.Height, info.Stride, info.Bytes, (ViewerPixelFormat)info.Format, info.Timestamp, pixels));
            }
        }
        // Same rule as WindowsMediaSource: the owned DLL by absolute application
        // path, with dependencies limited to that directory and System32.
        private void Load()
        {
            string path = Path.GetFullPath(Path.Combine(AppDomain.CurrentDomain.BaseDirectory, "KnotNativeMedia.dll"));
            library = LoadLibraryEx(path, IntPtr.Zero, 0x00000100 | 0x00000800);
            if (library == IntPtr.Zero) throw new ViewerFailureException(ViewerFailureKind.Setup);
            CreateDelegate create = Export<CreateDelegate>("kn_decoder_create");
            submit = Export<SubmitDelegate>("kn_decoder_submit"); receive = Export<ReceiveDelegate>("kn_decoder_receive");
            flush = Export<FlushDelegate>("kn_decoder_flush"); close = Export<CloseDelegate>("kn_decoder_close");
            Config config = new Config { Width = video.Width, Height = video.Height, Fps = video.Fps, Format = (uint)format };
            int error;
            decoder = create(ref config, out error);
            if (decoder == IntPtr.Zero) throw new ViewerFailureException(ViewerFailureKind.Setup);
        }
        private T Export<T>(string name) where T : class
        {
            IntPtr address = GetProcAddress(library, name);
            if (address == IntPtr.Zero) throw new ViewerFailureException(ViewerFailureKind.Setup);
            return Marshal.GetDelegateForFunctionPointer(address, typeof(T)) as T;
        }
        private void Unload()
        {
            if (decoder != IntPtr.Zero) { close(decoder); decoder = IntPtr.Zero; }
            if (library != IntPtr.Zero) { FreeLibrary(library); library = IntPtr.Zero; }
        }
        public void Dispose()
        {
            Thread owned;
            lock (gate) { stopped = true; queue.Clear(); owned = worker; Monitor.PulseAll(gate); }
            if (owned != null && owned != Thread.CurrentThread) owned.Join(JoinMilliseconds);
        }
    }
}
