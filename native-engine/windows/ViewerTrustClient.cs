// SPDX-License-Identifier: GPL-3.0-only
using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.IO;
using System.Net;
using System.Net.Sockets;

namespace Knot.NativePreview
{
    // A host that is showing a number right now. Name and address are only
    // hints: nothing about a candidate is trusted until the number proves it.
    internal sealed class ViewerEnrollmentCandidate
    {
        internal readonly IPAddress Address;
        internal readonly int Port;
        internal readonly string Name;
        internal readonly byte[] Slot;
        internal ViewerEnrollmentCandidate(IPAddress address, int port, byte[] slot, string name, bool allowLoopback = false)
        {
            if (!ViewerAddress.Allowed(address, allowLoopback) || port < 1 || port > 65535 || slot == null || slot.Length != 16 ||
                port != EnrollmentProtocol.Port && !(allowLoopback && IPAddress.IsLoopback(address))) throw new ProtocolException("protocol");
            EnrollmentProtocol.ValidName(name);
            Address = address; Port = port; Slot = (byte[])slot.Clone(); Name = name;
        }
        internal static ViewerEnrollmentCandidate Reply(byte[] bytes, byte[] nonce, IPAddress source, bool allowLoopback)
        {
            if (bytes == null || bytes.Length < 1 || bytes.Length > 1024) throw new ProtocolException("protocol");
            Dictionary<string, object> json = StrictJson.Parse(bytes, "v", "nonce", "slot", "name", "port");
            StrictJson.Integer(json, "v", 2, 2);
            if (!NativeProtocol.Equal(EnrollmentProtocol.Identifier(StrictJson.String(json, "nonce")), nonce)) throw new ProtocolException("protocol");
            return new ViewerEnrollmentCandidate(source, StrictJson.Integer(json, "port", 1, 65535),
                EnrollmentProtocol.Identifier(StrictJson.String(json, "slot")), StrictJson.String(json, "name"), allowLoopback);
        }
    }

    internal sealed class ViewerEnrollment
    {
        internal readonly ViewerInvitation Invitation;
        private readonly long expires;
        internal ViewerEnrollment(ViewerInvitation invitation, long expires) { Invitation = invitation; this.expires = expires; }
        internal bool IsExpired { get { return Stopwatch.GetTimestamp() >= expires; } }
    }

    // One host this viewer registered with. The secret never leaves this type
    // except inside the pinned register request.
    internal sealed class ViewerTrustedDevice
    {
        internal readonly string Id, HostName, CertificateSHA256;
        internal readonly string[] RecentAddresses;
        private readonly byte[] secret;
        internal string Address { get { return RecentAddresses[0]; } }
        public override string ToString() { return HostName + " · " + Address; }
        internal ViewerTrustedDevice(string id, string hostName, string address, IList<string> recentAddresses, string certificateSHA256,
            byte[] secret, bool allowLoopback = false)
        {
            if (!ViewerInvitation.ValidToken(id) || !NativeCertificate.ValidFingerprint(certificateSHA256) || secret == null || secret.Length != 32)
                throw new ProtocolException("protocol");
            EnrollmentProtocol.ValidName(hostName);
            RecentAddresses = ViewerEndpointPlanner.Validate(address, recentAddresses, allowLoopback);
            Id = id; HostName = hostName; CertificateSHA256 = certificateSHA256; this.secret = (byte[])secret.Clone();
        }
        internal byte[] Secret { get { return (byte[])secret.Clone(); } }
        internal ViewerTrustedDevice Promoting(string authenticated, bool allowLoopback)
        {
            return new ViewerTrustedDevice(Id, HostName, authenticated,
                ViewerEndpointPlanner.RecordAuthenticated(authenticated, RecentAddresses, allowLoopback), CertificateSHA256, secret, allowLoopback);
        }
    }

    internal sealed class ViewerReconnect
    {
        internal readonly ViewerInvitation Invitation;
        // The same device with the address that answered moved to the front.
        internal readonly ViewerTrustedDevice Device;
        internal ViewerReconnect(ViewerInvitation invitation, ViewerTrustedDevice device) { Invitation = invitation; Device = device; }
    }

    // Number enrollment and registered reconnect. Each call is synchronous and
    // bounded; Close from another thread cancels the one in progress.
    internal sealed class ViewerTrustClient : IDisposable
    {
        private const int OperationMilliseconds = 10000, DiscoveryMilliseconds = 3000, MaximumCandidates = 16;
        private static readonly string[] EnrollmentCodes = { "auth", "expired", "busy", "protocol", "closed" };
        private static readonly string[] TrustCodes = { "rejected", "busy" };
        private readonly object gate = new object();
        private readonly string viewerName;
        private readonly bool allowLoopback;
        private readonly int trustedPort;
        private Action cancel;
        private bool closed;

        internal ViewerTrustClient(string viewerName, bool allowLoopback = false, int trustedPort = TrustedDeviceServer.Port)
        {
            EnrollmentProtocol.ValidName(viewerName);
            if (trustedPort != TrustedDeviceServer.Port && !allowLoopback) throw new ArgumentException("Invalid trusted port.");
            this.viewerName = viewerName; this.allowLoopback = allowLoopback; this.trustedPort = trustedPort;
        }

        // Asks one address, or the local network when target is null.
        internal ViewerEnrollmentCandidate[] Discover(IPAddress target, int milliseconds = DiscoveryMilliseconds, int port = EnrollmentProtocol.DiscoveryPort)
        {
            if (target != null && !ViewerAddress.Allowed(target, allowLoopback) || milliseconds < 1 || milliseconds > DiscoveryMilliseconds)
                throw new ProtocolException("protocol");
            List<ViewerEnrollmentCandidate> found = new List<ViewerEnrollmentCandidate>();
            byte[] nonce = EnrollmentProtocol.Random(16), buffer = new byte[1025];
            using (Socket socket = new Socket(AddressFamily.InterNetwork, SocketType.Dgram, ProtocolType.Udp))
                Run(milliseconds + OperationMilliseconds, socket.Close, delegate
                {
                    socket.EnableBroadcast = target == null;
                    socket.Bind(new IPEndPoint(IPAddress.Any, 0));
                    socket.SendTo(EnrollmentProtocol.DiscoveryQuery(nonce), new IPEndPoint(target ?? IPAddress.Broadcast, port));
                    Stopwatch window = Stopwatch.StartNew();
                    while (found.Count < (target == null ? MaximumCandidates : 1))
                    {
                        int remaining = milliseconds - (int)window.ElapsedMilliseconds;
                        if (remaining <= 0) break;
                        socket.ReceiveTimeout = remaining;
                        EndPoint from = new IPEndPoint(IPAddress.Any, 0);
                        int count;
                        try { count = socket.ReceiveFrom(buffer, ref from); }
                        catch (SocketException error)
                        {
                            if (error.SocketErrorCode == SocketError.TimedOut || error.SocketErrorCode == SocketError.WouldBlock) break;
                            // ICMP from a closed port, or a datagram too large to be ours.
                            if (error.SocketErrorCode == SocketError.ConnectionReset || error.SocketErrorCode == SocketError.MessageSize) continue;
                            throw;
                        }
                        Collect(found, buffer, count, nonce, ((IPEndPoint)from).Address, target);
                    }
                });
            return found.ToArray();
        }
        private void Collect(List<ViewerEnrollmentCandidate> found, byte[] buffer, int count, byte[] nonce, IPAddress source, IPAddress target)
        {
            if (target != null && !source.Equals(target)) return;
            byte[] reply = new byte[count]; Buffer.BlockCopy(buffer, 0, reply, 0, count);
            ViewerEnrollmentCandidate candidate;
            try { candidate = ViewerEnrollmentCandidate.Reply(reply, nonce, source, allowLoopback); }
            catch (ProtocolException) { return; }
            foreach (ViewerEnrollmentCandidate known in found)
                if (known.Address.Equals(source) && NativeProtocol.Equal(known.Slot, candidate.Slot)) return;
            found.Add(candidate);
        }

        // One number, one attempt, one PAKE context. Only an offer that opened
        // under the shared key can name an invitation.
        internal ViewerEnrollment Enroll(ViewerEnrollmentCandidate candidate, string code)
        {
            if (candidate == null) throw new ArgumentNullException("candidate");
            byte[] password = Digits(code), plain = null;
            long began = Stopwatch.GetTimestamp();
            ViewerEnrollment result = null;
            Socket socket = new Socket(AddressFamily.InterNetwork, SocketType.Stream, ProtocolType.Tcp);
            try
            {
                Run(OperationMilliseconds, socket.Close, delegate
                {
                    using (PairingCryptoSession crypto = PairingCryptoSession.Create(false, password, candidate.Slot))
                    {
                        ViewerSecureChannel.ConnectSocket(socket, candidate.Address, candidate.Port, ViewerSecureChannel.ConnectMilliseconds);
                        using (NetworkStream stream = new NetworkStream(socket, false))
                        {
                            stream.ReadTimeout = OperationMilliseconds; stream.WriteTimeout = OperationMilliseconds;
                            stream.Write(EnrollmentProtocol.Preamble, 0, EnrollmentProtocol.Preamble.Length);
                            EnrollmentProtocol.Write(stream, 1, Join(candidate.Slot, crypto.Message));
                            byte[] answer = Frame(stream, 2, 48, 48), slot = new byte[16], message = new byte[32];
                            Buffer.BlockCopy(answer, 0, slot, 0, 16); Buffer.BlockCopy(answer, 16, message, 0, 32);
                            if (!NativeProtocol.Equal(slot, candidate.Slot)) throw new ProtocolException("protocol");
                            crypto.Process(message);
                            byte[] confirm = StrictJson.Utf8.GetBytes("{\"v\":2,\"slot\":" + StrictJson.Quote(NativeProtocol.Base64Url(candidate.Slot)) +
                                ",\"name\":" + StrictJson.Quote(viewerName) + ",\"permissions\":\"screen,input,files\"}");
                            EnrollmentProtocol.Write(stream, 3, crypto.Seal(3, confirm));
                            plain = crypto.Open(4, Frame(stream, 4, 29, EnrollmentProtocol.Limit));
                            result = Offer(plain, candidate, began);
                        }
                    }
                });
            }
            finally
            {
                socket.Close(); Array.Clear(password, 0, password.Length);
                if (plain != null) Array.Clear(plain, 0, plain.Length);
            }
            return result;
        }
        private ViewerEnrollment Offer(byte[] plain, ViewerEnrollmentCandidate candidate, long began)
        {
            Dictionary<string, object> json = StrictJson.Parse(plain, "v", "slot", "grant", "invitation", "ttlMs");
            StrictJson.Integer(json, "v", 2, 2);
            EnrollmentProtocol.Identifier(StrictJson.String(json, "grant"));
            if (!NativeProtocol.Equal(EnrollmentProtocol.Identifier(StrictJson.String(json, "slot")), candidate.Slot)) throw new ProtocolException("protocol");
            ViewerInvitation invitation = ViewerInvitation.Parse(StrictJson.String(json, "invitation"), allowLoopback);
            if (!invitation.Address.Equals(candidate.Address)) throw new ProtocolException("protocol");
            // Counted from before the connection, so a slow exchange can only
            // shorten the grant this viewer believes it has.
            ViewerEnrollment result = new ViewerEnrollment(invitation, began + StrictJson.Integer(json, "ttlMs", 1, 30000) * Stopwatch.Frequency / 1000);
            if (result.IsExpired) throw new ViewerFailureException(ViewerFailureKind.Expired);
            return result;
        }
        private static byte[] Digits(string code)
        {
            if (code == null || code.Length != 8) throw new ProtocolException("protocol");
            byte[] digits = new byte[8];
            for (int i = 0; i < 8; ++i) { if (code[i] < '0' || code[i] > '9') throw new ProtocolException("protocol"); digits[i] = (byte)code[i]; }
            return digits;
        }
        private static byte[] Join(byte[] a, byte[] b)
        { byte[] result = new byte[a.Length + b.Length]; Buffer.BlockCopy(a, 0, result, 0, a.Length); Buffer.BlockCopy(b, 0, result, a.Length, b.Length); return result; }

        // Kind 127 is accepted in place of any expected frame.
        private static byte[] Frame(Stream stream, byte expected, int minimum, int maximum)
        {
            byte[] header = NativeProtocol.ReadExactly(stream, 5);
            uint length = NativeProtocol.U32(header, 1);
            bool error = header[0] == ViewerWire.ErrorKind;
            if (!error && header[0] != expected || length < (error ? 1 : minimum) || length > (error ? 128 : maximum)) throw new ProtocolException("protocol");
            byte[] payload = NativeProtocol.ReadExactly(stream, (int)length);
            if (!error) return payload;
            string code = ViewerReceiveState.ErrorCode(payload, EnrollmentCodes);
            throw new ViewerFailureException(code == "auth" ? ViewerFailureKind.Authentication : code == "expired" ? ViewerFailureKind.Expired :
                code == "busy" ? ViewerFailureKind.Busy : code == "closed" ? ViewerFailureKind.Transport : ViewerFailureKind.Protocol, code);
        }

        // Valid once, while the session this enrollment opened is still active.
        internal ViewerTrustedDevice Register(ViewerEnrollment enrollment, string hostName)
        {
            if (enrollment == null) throw new ArgumentNullException("enrollment");
            ViewerInvitation invitation = enrollment.Invitation;
            string address = invitation.Address.ToString();
            byte[] secret = EnrollmentProtocol.Random(32);
            try
            {
                ViewerTrustedDevice device = new ViewerTrustedDevice(NativeProtocol.Base64Url(EnrollmentProtocol.Random(32)), hostName, address,
                    new string[] { address }, invitation.CertificateSHA256, secret, allowLoopback);
                Trusted(device, address, delegate(Stream stream)
                {
                    Request(stream, "register", device.Id, invitation.Token, NativeProtocol.Base64Url(secret));
                    Accepted(stream);
                });
                return device;
            }
            finally { Array.Clear(secret, 0, secret.Length); }
        }
        // Tries each route in order. Only an unreachable route moves on: a wrong
        // certificate or a refused device is an answer, not a reason to ask again.
        internal ViewerReconnect ConnectWithFallback(ViewerTrustedDevice device, string preferredAddress = null)
        {
            if (device == null) throw new ArgumentNullException("device");
            ViewerFailureException unreachable = new ViewerFailureException(ViewerFailureKind.Transport);
            foreach (string address in ViewerEndpointPlanner.ProbeCandidates(device.Address, device.RecentAddresses, preferredAddress, allowLoopback))
            {
                try { return new ViewerReconnect(Connect(device, address), device.Promoting(address, allowLoopback)); }
                catch (ViewerFailureException error)
                {
                    if (error.Kind != ViewerFailureKind.Transport) throw;
                    unreachable = error;
                }
            }
            throw unreachable;
        }
        internal ViewerInvitation Connect(ViewerTrustedDevice device, string address)
        {
            ViewerInvitation invitation = null;
            Trusted(device, address, delegate(Stream stream)
            {
                Prove(stream, device, "connect");
                invitation = ViewerInvitation.Parse(StrictJson.String(Answer(stream, "invitation"), "invitation"), allowLoopback);
                if (invitation.Address.ToString() != address || invitation.CertificateSHA256 != device.CertificateSHA256) throw new ProtocolException("protocol");
            });
            return invitation;
        }
        // Ends this device's trust on the host. The caller forgets its own copy
        // whatever happens here, because an unreachable host cannot answer.
        internal void Revoke(ViewerTrustedDevice device)
        {
            if (device == null) throw new ArgumentNullException("device");
            Trusted(device, device.Address, delegate(Stream stream) { Prove(stream, device, "revoke"); Accepted(stream); });
        }

        private void Prove(Stream stream, ViewerTrustedDevice device, string operation)
        {
            Request(stream, operation, device.Id, "", "");
            string nonce = StrictJson.String(Answer(stream, "nonce"), "nonce");
            if (!ViewerInvitation.ValidToken(nonce)) throw new ProtocolException("protocol");
            byte[] key = device.Secret;
            try
            {
                // The pin inside the proof ties it to this exact host.
                byte[] proof = NativeTrustedDevices.Proof(key, device.Id, nonce, viewerName, device.CertificateSHA256, operation);
                Send(stream, "{\"proof\":" + StrictJson.Quote(NativeProtocol.Base64Url(proof)) + "}");
            }
            finally { Array.Clear(key, 0, key.Length); }
        }
        private void Request(Stream stream, string operation, string id, string value, string key)
        {
            Send(stream, "{\"op\":" + StrictJson.Quote(operation) + ",\"id\":" + StrictJson.Quote(id) + ",\"name\":" + StrictJson.Quote(viewerName) +
                ",\"value\":" + StrictJson.Quote(value) + ",\"key\":" + StrictJson.Quote(key) + "}");
        }
        private static void Send(Stream stream, string json) { EnrollmentProtocol.Write(stream, 1, StrictJson.Utf8.GetBytes(json)); }
        private static void Accepted(Stream stream)
        {
            object ok = Answer(stream, "ok")["ok"];
            if (!(ok is bool) || !(bool)ok) throw new ProtocolException("protocol");
        }
        private static Dictionary<string, object> Answer(Stream stream, string key)
        {
            byte[] header = NativeProtocol.ReadExactly(stream, 5);
            uint length = NativeProtocol.U32(header, 1);
            bool error = header[0] == ViewerWire.ErrorKind;
            if (!error && header[0] != 1 || length < 1 || length > (error ? 128 : EnrollmentProtocol.Limit)) throw new ProtocolException("protocol");
            byte[] payload = NativeProtocol.ReadExactly(stream, (int)length);
            if (!error) return StrictJson.Parse(payload, key);
            string code = ViewerReceiveState.ErrorCode(payload, TrustCodes);
            throw new ViewerFailureException(code == "busy" ? ViewerFailureKind.Busy : ViewerFailureKind.Trust, code);
        }
        private void Trusted(ViewerTrustedDevice device, string address, Action<Stream> exchange)
        {
            IPAddress target;
            if (!ViewerAddress.TryParse(address, allowLoopback, out target)) throw new ProtocolException("protocol");
            using (ViewerSecureChannel channel = new ViewerSecureChannel(device.CertificateSHA256))
                Run(OperationMilliseconds, channel.Close, delegate { channel.Open(target, trustedPort); exchange(channel.Stream); });
        }

        // Shared budget, cancellation and failure classification.
        private void Run(int milliseconds, Action abort, Action operation)
        {
            lock (gate)
            {
                if (closed) throw new ViewerFailureException(ViewerFailureKind.Closed);
                if (cancel != null) throw new InvalidOperationException("One trust operation at a time.");
                cancel = abort;
            }
            try
            {
                using (ConnectionDeadline deadline = new ConnectionDeadline(milliseconds, abort))
                {
                    operation();
                    if (!deadline.TryComplete()) throw new ViewerFailureException(ViewerFailureKind.Transport);
                }
            }
            catch (Exception error)
            {
                lock (gate) if (closed) throw new ViewerFailureException(ViewerFailureKind.Closed);
                ProtocolException protocol = error as ProtocolException;
                // The pairing library reports a wrong number as "auth".
                if (protocol != null && protocol.Code == "auth") throw new ViewerFailureException(ViewerFailureKind.Authentication);
                throw ViewerFailureException.From(error);
            }
            finally { lock (gate) cancel = null; }
        }
        internal void Close()
        {
            Action abort;
            lock (gate) { closed = true; abort = cancel; }
            if (abort != null) abort();
        }
        public void Dispose() { Close(); }
    }
}
