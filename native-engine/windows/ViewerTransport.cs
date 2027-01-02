// SPDX-License-Identifier: GPL-3.0-only
using System;
using System.Globalization;
using System.IO;
using System.Net;
using System.Net.Security;
using System.Net.Sockets;
using System.Security.Authentication;
using System.Security.Cryptography;
using System.Security.Cryptography.X509Certificates;
using System.Text;
using System.Threading;

namespace Knot.NativePreview
{
    internal static class NativeCertificate
    {
        // The pin is SHA-256 over the exact leaf DER the peer presented.
        internal static string FingerprintHex(X509Certificate certificate)
        {
            if (certificate == null) throw new ArgumentNullException("certificate");
            byte[] hash;
            using (SHA256 sha = SHA256.Create()) hash = sha.ComputeHash(certificate.GetRawCertData());
            StringBuilder text = new StringBuilder(64);
            foreach (byte value in hash) text.Append(value.ToString("x2", CultureInfo.InvariantCulture));
            return text.ToString();
        }
        internal static bool ValidFingerprint(string value)
        {
            if (value == null || value.Length != 64) return false;
            foreach (char c in value) if (!(c >= '0' && c <= '9' || c >= 'a' && c <= 'f')) return false;
            return true;
        }
    }

    internal enum ViewerFailureKind
    {
        None,
        // The only kind that allows another address of the same host to be tried.
        Transport,
        // The peer is not the host this viewer paired with.
        CertificatePinMismatch,
        // The pinned certificate itself is expired or not a server certificate.
        CertificatePolicy,
        Trust, Busy, Authentication, Expired, Setup, Protocol,
        ApprovalTimeout, SilenceTimeout, HostError, Local, Closed
    }

    internal sealed class ViewerFailureException : Exception
    {
        internal readonly ViewerFailureKind Kind;
        // Set only when the host itself named an authored error code.
        internal readonly string HostCode;
        internal ViewerFailureException(ViewerFailureKind kind) : this(kind, null) { }
        internal ViewerFailureException(ViewerFailureKind kind, string hostCode) : base(kind.ToString())
        { Kind = kind; HostCode = hostCode; }

        internal static ViewerFailureException From(Exception error)
        {
            ViewerFailureException known = error as ViewerFailureException;
            if (known != null) return known;
            if (error is PairingSetupException) return new ViewerFailureException(ViewerFailureKind.Setup);
            if (error is ProtocolException) return new ViewerFailureException(ViewerFailureKind.Protocol);
            // ReadExactly reports a truncated stream as EndOfStreamException,
            // which is an IOException. A TLS failure without a certificate
            // verdict is a peer that never proved anything: unreachable.
            if (error is IOException || error is SocketException || error is ObjectDisposedException ||
                error is AuthenticationException || error is InvalidOperationException)
                return new ViewerFailureException(ViewerFailureKind.Transport);
            return new ViewerFailureException(ViewerFailureKind.Local);
        }
    }

    internal static class ViewerAddress
    {
        internal static bool Allowed(IPAddress address, bool allowLoopback)
        {
            return NativeProtocol.IsPrivate(address) || allowLoopback && address != null &&
                address.AddressFamily == AddressFamily.InterNetwork && IPAddress.IsLoopback(address);
        }
        // IPAddress accepts shortened, octal and integer forms. Only the
        // canonical dotted quad round-trips, so every other spelling is refused.
        internal static bool TryParse(string text, bool allowLoopback, out IPAddress address)
        {
            address = null;
            IPAddress parsed;
            if (string.IsNullOrEmpty(text) || text.Length > 15 || !IPAddress.TryParse(text, out parsed) ||
                parsed.ToString() != text || !Allowed(parsed, allowLoopback)) return false;
            address = parsed; return true;
        }
    }

    // One fresh pinned TLS connection. Open and Close may race on different
    // threads: closing the socket is what unblocks every pending operation.
    internal sealed class ViewerSecureChannel : IDisposable
    {
        internal const int ConnectMilliseconds = 5000, IoMilliseconds = 10000;
        private const string ServerName = "knot-native";
        private readonly Socket socket = new Socket(AddressFamily.InterNetwork, SocketType.Stream, ProtocolType.Tcp);
        private readonly string pin;
        private SslStream tls;
        private ViewerFailureKind verdict;
        private int closed;

        internal ViewerSecureChannel(string pin)
        {
            if (!NativeCertificate.ValidFingerprint(pin)) { socket.Close(); throw new ProtocolException("protocol"); }
            this.pin = pin;
        }
        internal Stream Stream { get { return tls; } }
        internal bool IsClosed { get { return Volatile.Read(ref closed) != 0; } }

        // Returns only after the exact pinned certificate finished the handshake.
        internal void Open(IPAddress address, int port)
        {
            try
            {
                ConnectSocket(socket, address, port, ConnectMilliseconds);
                tls = new SslStream(new NetworkStream(socket, true), false, Verify);
                tls.ReadTimeout = IoMilliseconds; tls.WriteTimeout = IoMilliseconds;
                tls.AuthenticateAsClient(ServerName, null, SslProtocols.Tls12, false);
                if (verdict != ViewerFailureKind.None) throw new ViewerFailureException(verdict);
                if (IsClosed) throw new ViewerFailureException(ViewerFailureKind.Transport);
            }
            catch (Exception error)
            {
                Close();
                if (verdict != ViewerFailureKind.None) throw new ViewerFailureException(verdict);
                throw ViewerFailureException.From(error);
            }
        }
        internal static void ConnectSocket(Socket socket, IPAddress address, int port, int milliseconds)
        {
            socket.NoDelay = true;
            IAsyncResult pending = socket.BeginConnect(new IPEndPoint(address, port), null, null);
            if (!pending.AsyncWaitHandle.WaitOne(milliseconds)) throw new ViewerFailureException(ViewerFailureKind.Transport);
            socket.EndConnect(pending);
        }
        private bool Verify(object sender, X509Certificate certificate, X509Chain chain, SslPolicyErrors errors)
        {
            try
            {
                if (certificate == null) verdict = ViewerFailureKind.CertificatePolicy;
                else if (!NativeProtocol.Equal(Encoding.ASCII.GetBytes(NativeCertificate.FingerprintHex(certificate)), Encoding.ASCII.GetBytes(pin)))
                    verdict = ViewerFailureKind.CertificatePinMismatch;
                else if (!RunCertificate.VerifyPinned(certificate, errors, pin)) verdict = ViewerFailureKind.CertificatePolicy;
            }
            catch (Exception) { verdict = ViewerFailureKind.CertificatePolicy; }
            return verdict == ViewerFailureKind.None;
        }
        internal void Close()
        {
            if (Interlocked.Exchange(ref closed, 1) != 0) return;
            try { socket.Close(); } catch { }
            SslStream owned = tls;
            try { if (owned != null) owned.Dispose(); } catch { }
        }
        public void Dispose() { Close(); }
    }
}
