// SPDX-License-Identifier: GPL-3.0-only
using System;
using System.Diagnostics;
using System.IO;
using System.Net;
using System.Net.Security;
using System.Net.Sockets;
using System.Security.Authentication;
using System.Threading;

namespace Knot.NativePreview
{
    internal sealed partial class HostServer
    {
        private bool MayAttemptClaim(IPAddress observedRemote)
        {
            lock (gate)
            {
                // Only the source which authenticated enrollment can use its
                // short T2 window. Other private peers receive no TLS work.
                return !isStopped && (!enrollmentMode || enrollmentInvitation != null && observedRemote.Equals(enrollmentPeer));
            }
        }

        private void WaitForApproval(SslStream tls)
        {
            long deadline = Stopwatch.GetTimestamp() + 60L * Stopwatch.Frequency;
            WaitHandle[] handles = new WaitHandle[] { approval, stopped };
            while (!Stopping)
            {
                long remaining = deadline - Stopwatch.GetTimestamp();
                if (remaining <= 0) throw new ProtocolException("timeout");
                int milliseconds = (int)Math.Max(1, Math.Min(2000, remaining * 1000.0 / Stopwatch.Frequency));
                int signaled = WaitHandle.WaitAny(handles, milliseconds);
                if (signaled == 0) return;
                if (signaled == 1 || Stopping) throw new ProtocolException("closed");
                if (Stopwatch.GetTimestamp() >= deadline) throw new ProtocolException("timeout");
                // The sole writer keeps the authenticated viewer alive throughout the
                // approval window. Capture and input remain uninitialized.
                NativeProtocol.Write(tls, 4, new byte[0]);
            }
            throw new ProtocolException("closed");
        }

        private bool TryClaim(TcpClient accepted, IPAddress observedRemote)
        {
            SslStream tls = null;
            bool claimed = false;
            try
            {
                lock (gate)
                {
                    if (isStopped) return false;
                    client = accepted;
                }
                accepted.NoDelay = true;
                accepted.ReceiveTimeout = 10000; accepted.SendTimeout = 10000;
                accepted.ReceiveBufferSize = 16384; accepted.SendBufferSize = 262144;
                tls = new SslStream(accepted.GetStream(), false);
                lock (gate) { if (isStopped) return false; stream = tls; }
                // Admission policy: one private-source pre-claim connection, no worker
                // fan-out, and min(10 seconds, remaining invitation TTL) for all TLS
                // and hello bytes. Repeated private peers can occupy this bounded
                // window; this is an availability watch, never an approval/trust bypass.
                Invitation claimInvitation = ClaimInvitation;
                if (claimInvitation == null) throw new ProtocolException("auth");
                int milliseconds = Math.Max(1, Math.Min(10000, claimInvitation.RemainingMilliseconds));
                using (ConnectionDeadline budget = new ConnectionDeadline(milliseconds, accepted.Close))
                {
                    tls.ReadTimeout = 10000; tls.WriteTimeout = 10000;
                    tls.AuthenticateAsServer(certificate.Certificate, false, SslProtocols.Tls12, false);
                    Packet hello = NativeProtocol.ReadClient(tls, true);
                    byte[] candidate;
                    bool wantsFiles, wantsVideoControl, wantsCapabilities;
                    string name = NativeProtocol.HelloName(hello.Payload, out candidate, out wantsFiles, out wantsVideoControl, out wantsCapabilities);
                    try
                    {
                        lock (gate)
                        {
                            if (isStopped || enrollmentMode && (!object.ReferenceEquals(claimInvitation, enrollmentInvitation) ||
                                name != enrollmentName || !observedRemote.Equals(enrollmentPeer))) throw new ProtocolException("auth");
                            if (!budget.TryComplete()) throw new ProtocolException("timeout");
                            claimInvitation.Claim(candidate);
                            if (audioAllowed) sessionAudioKey = NativeAudioProtocol.DeriveKey(candidate);
                            // Token consumption and scope publication have one
                            // winner against last-key revocation on this gate.
                            isClaimed = true; peerName = name; claimed = true; registrationDeadline = 0;
                            claimedPeer = observedRemote; claimedVideoControl = wantsVideoControl; claimedCapabilities = wantsCapabilities;
                            claimedFiles = fileOptions != null && wantsFiles && (!enrollmentMode || enrollmentAllowsFiles);
                            approvalMetadata = new ApprovalMetadata(Identity, name, observedRemote);
                            if (enrollmentMode) { approved = true; approval.Set(); }
                        }
                    }
                    finally { Array.Clear(candidate, 0, candidate.Length); }
                }
                return true;
            }
            catch (ProtocolException error) { SendError(error.Code); }
            catch (AuthenticationException) { }
            catch (IOException) { }
            catch (SocketException) { }
            catch (ObjectDisposedException) { }
            finally
            {
                if (!claimed)
                {
                    try { if (tls != null) tls.Dispose(); } catch { }
                    try { accepted.Close(); } catch { }
                    lock (gate)
                    {
                        if (client == accepted) client = null;
                        if (stream == tls) stream = null;
                    }
                }
            }
            if (CredentialsExpired) throw new ProtocolException("expired");
            return false;
        }
    }
}
