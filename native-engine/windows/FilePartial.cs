// SPDX-License-Identifier: GPL-3.0-only
using System;
using System.Globalization;
using System.IO;
using System.Text;
using Microsoft.Win32.SafeHandles;

namespace Knot.NativePreview
{
    internal sealed class FilePartial : IDisposable
    {
        private readonly FileSharedRoot root;
        private readonly string temporaryName;
        private readonly long size;
        private bool published, prepared;
        internal readonly FileStream Stream;
        internal FilePartial(FileSharedRoot root, string path, long size, Action<SafeFileHandle> firstHandle)
        {
            this.root = root; this.size = size; temporaryName = ".knot-" + Guid.NewGuid().ToString("N") + ".part";
            SafeFileHandle handle = root.CreateStagingFile(temporaryName);
            try
            {
                // Inert regression checks may inspect the earliest native handle
                // before any stream, marker or later filesystem action exists.
                if (firstHandle != null) firstHandle(handle);
                FileNative.Info(handle, false); root.Contained(handle, temporaryName);
                Stream = new FileStream(handle, FileAccess.ReadWrite, FileProtocol.ChunkSize, false);
                // The stream suffix is owned by the app, its base file identity
                // is checked before writing, and it is durable before acceptance.
                using (SafeFileHandle markerHandle = FileNative.ZoneStream(handle, FileNative.Write, true))
                using (FileStream marker = new FileStream(markerHandle, FileAccess.Write, 1024, false))
                {
                    byte[] bytes = Encoding.ASCII.GetBytes("[ZoneTransfer]\r\nZoneId=3\r\nHostUrl=knot-native://transfer\r\n");
                    marker.Write(bytes, 0, bytes.Length); marker.Flush(true);
                }
            }
            catch
            {
                FileNative.DeleteOwned(handle); if (Stream != null) Stream.Dispose(); else handle.Dispose(); throw;
            }
        }
        internal void PreparePublication()
        {
            if (published || Stream.Length != size) throw new FileTransferException("changed");
            Stream.Flush(true); root.Contained(Stream.SafeFileHandle, temporaryName); FileNative.MakeVisible(Stream.SafeFileHandle);
            prepared = true;
        }
        internal string Publish(string name)
        {
            FileProtocol.ValidName(name);
            if (published || !prepared || Stream.Length != size) throw new FileTransferException("changed");
            root.Contained(Stream.SafeFileHandle, temporaryName);
            // No replacement flag is ever set; rename is relative to the pinned
            // directory handle and retains ownership of the open partial inode.
            for (int number = 0; number < 32; ++number)
            {
                string candidate = name;
                if (number > 0)
                {
                    string extension = Path.GetExtension(name), stem = Path.GetFileNameWithoutExtension(name);
                    string label = number < 11 ? number.ToString(CultureInfo.InvariantCulture) : Guid.NewGuid().ToString("N").Substring(0, 8);
                    string suffix = " (" + label + ")" + extension;
                    while (stem.Length > 0 && StrictJson.Utf8.GetByteCount(stem + suffix) > 255)
                    {
                        int remove = char.IsLowSurrogate(stem[stem.Length - 1]) ? 2 : 1;
                        stem = stem.Substring(0, stem.Length - remove);
                    }
                    candidate = stem + suffix; FileProtocol.ValidName(candidate);
                }
                if (root.Rename(Stream.SafeFileHandle, candidate)) { published = true; return candidate; }
            }
            throw new FileTransferException("io");
        }
        public void Dispose()
        {
            if (Stream == null) return;
            if (!published) FileNative.DeleteOwned(Stream.SafeFileHandle);
            Stream.Dispose();
        }
    }
}
