// SPDX-License-Identifier: GPL-3.0-only
using System;
using System.Collections.Generic;
using System.IO;
using System.Text;

namespace Knot.NativePreview
{
    internal sealed class ProtectedViewerHostStorage : ITrustedDeviceStorage
    {
        private static string PathName { get { return Path.Combine(NativeTrustedDevices.DirectoryPath, "viewer-hosts.dpapi"); } }
        public IDisposable AcquireLease() { return PersistentCertificateLease.Acquire(NativeTrustedDevices.DirectoryPath); }
        public bool Exists { get { return File.Exists(PathName); } }
        public byte[] Read() { return NativeTrustedDevices.ReadProtected(PathName); }
        public void Write(byte[] bytes) { NativeTrustedDevices.WriteProtected(PathName, bytes); }
    }

    // Hosts this viewer registered with, newest first. Nothing is opened until
    // the person lists, saves or forgets a host.
    internal sealed class ViewerSavedHosts
    {
        internal const int Maximum = 16;
        private const int Version = 1;
        private readonly object gate = new object();
        private readonly ITrustedDeviceStorage storage;
        private readonly bool allowLoopback;
        internal ViewerSavedHosts(ITrustedDeviceStorage storage, bool allowLoopback = false)
        { if (storage == null) throw new ArgumentNullException("storage"); this.storage = storage; this.allowLoopback = allowLoopback; }

        internal ViewerTrustedDevice[] List() { using (storage.AcquireLease()) lock (gate) return Load().ToArray(); }
        // A host is one certificate: registering it again replaces the old entry.
        internal void Save(ViewerTrustedDevice device)
        {
            if (device == null) throw new ArgumentNullException("device");
            using (storage.AcquireLease()) lock (gate)
            {
                List<ViewerTrustedDevice> hosts = Load();
                hosts.RemoveAll(delegate(ViewerTrustedDevice known) { return known.CertificateSHA256 == device.CertificateSHA256; });
                hosts.Insert(0, device);
                if (hosts.Count > Maximum) hosts.RemoveRange(Maximum, hosts.Count - Maximum);
                Store(hosts);
            }
        }
        internal void Forget(string id)
        {
            using (storage.AcquireLease()) lock (gate)
            {
                List<ViewerTrustedDevice> hosts = Load();
                if (hosts.RemoveAll(delegate(ViewerTrustedDevice known) { return known.Id == id; }) != 0) Store(hosts);
            }
        }

        private List<ViewerTrustedDevice> Load()
        {
            List<ViewerTrustedDevice> hosts = new List<ViewerTrustedDevice>();
            if (!storage.Exists) return hosts;
            byte[] bytes = storage.Read();
            try
            {
                using (BinaryReader reader = new BinaryReader(new MemoryStream(bytes), Encoding.UTF8))
                {
                    if (reader.ReadInt32() != Version) throw new IOException("Unsupported viewer storage.");
                    int count = reader.ReadInt32();
                    if (count < 0 || count > Maximum) throw new IOException("Invalid viewer storage.");
                    for (int i = 0; i < count; ++i) hosts.Add(ReadHost(reader));
                    if (reader.BaseStream.Position != reader.BaseStream.Length) throw new IOException("Invalid viewer storage.");
                }
                return hosts;
            }
            finally { Array.Clear(bytes, 0, bytes.Length); }
        }
        private ViewerTrustedDevice ReadHost(BinaryReader reader)
        {
            string id = reader.ReadString(), name = reader.ReadString(), pin = reader.ReadString();
            byte[] secret = reader.ReadBytes(32);
            int routes = reader.ReadInt32();
            if (routes < 1 || routes > ViewerEndpointPlanner.MaximumAddresses) throw new IOException("Invalid viewer storage.");
            string[] addresses = new string[routes];
            for (int i = 0; i < routes; ++i) addresses[i] = reader.ReadString();
            try { return new ViewerTrustedDevice(id, name, addresses[0], addresses, pin, secret, allowLoopback); }
            finally { Array.Clear(secret, 0, secret.Length); }
        }
        private void Store(List<ViewerTrustedDevice> hosts)
        {
            using (MemoryStream stream = new MemoryStream())
            {
                using (BinaryWriter writer = new BinaryWriter(stream, Encoding.UTF8, true))
                {
                    writer.Write(Version); writer.Write(hosts.Count);
                    foreach (ViewerTrustedDevice host in hosts)
                    {
                        byte[] secret = host.Secret;
                        writer.Write(host.Id); writer.Write(host.HostName); writer.Write(host.CertificateSHA256); writer.Write(secret);
                        Array.Clear(secret, 0, secret.Length);
                        writer.Write(host.RecentAddresses.Length);
                        foreach (string address in host.RecentAddresses) writer.Write(address);
                    }
                }
                byte[] bytes = stream.ToArray();
                try { storage.Write(bytes); } finally { Array.Clear(bytes, 0, bytes.Length); Array.Clear(stream.GetBuffer(), 0, (int)stream.Length); }
            }
        }
    }
}
