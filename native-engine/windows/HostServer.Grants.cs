// SPDX-License-Identifier: GPL-3.0-only
using System;
using System.Diagnostics;
using System.Net;
using System.Security.Cryptography;

namespace Knot.NativePreview
{
    internal sealed partial class HostServer
    {
        // UI receives one gate-owned state rather than inferring readiness
        // from the absence of a grant (which is also true after Stop).
        internal HostEnrollmentState EnrollmentState
        {
            get
            {
                lock (gate)
                {
                    if (!enrollmentMode) return HostEnrollmentState.None;
                    if (isStopped) return HostEnrollmentState.Stopped;
                    if (isClaimed || enrollmentInvitation != null) return HostEnrollmentState.Pending;
                    if (NumberCanProgress) return HostEnrollmentState.Number;
                    return registeredAvailable ? HostEnrollmentState.RegisteredWaiting : HostEnrollmentState.Stopped;
                }
            }
        }
        internal bool WaitingForRegisteredDevice { get { return EnrollmentState == HostEnrollmentState.RegisteredWaiting; } }
        // Called only under the host gate. A fifth in-flight PAKE may finish;
        // an ended listener, consumed slot or expired number cannot progress.
        private bool NumberCanProgress
        {
            get
            {
                return !enrollmentUnavailable && enrollment != null && enrollment.Slot.LifetimeRemainingMilliseconds > 0 &&
                    (enrollment.Slot.Available || enrollment.Slot.Busy);
            }
        }

        private bool RegisterDevice(IPAddress peer, string token, string id, string name, string key)
        {
            byte[] candidate = NativeProtocol.DecodeToken(token), digest;
            try { using (SHA256 sha = SHA256.Create()) digest = sha.ComputeHash(candidate); }
            finally { Array.Clear(candidate, 0, candidate.Length); }
            lock (gate)
            {
                if (isStopped || !active || !enrollmentMode || registrationUsed || registrationHash == null ||
                    !peer.Equals(claimedPeer) || registrationDeadline == 0 || clock() > registrationDeadline || !NativeProtocol.Equal(digest, registrationHash) || registeredSession) return false;
                if (trustedDevices == null) return false;
                trustedDevices.Add(id, name, key); registrationUsed = true; registeredAvailable = true; ++trustedRevision;
                Array.Clear(registrationHash, 0, registrationHash.Length); registrationHash = null;
                return true;
            }
        }

        private void RevokeRegisteredDevice(string id)
        {
            // Do not keep an expired-number listener alive on a stale cached
            // record after the authenticated last-device revocation.
            lock (gate) { trustedRevocationPending = true; ++trustedRevision; }
            trustedDevices.Revoke(id);
        }

        private void FinishRegisteredRevocation()
        {
            try
            {
                for (int attempt = 0; attempt < 2; ++attempt)
                {
                    long revision; lock (gate) revision = trustedRevision;
                    bool any = trustedDevices.HasDevices;
                    lock (gate)
                    {
                        if (revision != trustedRevision) continue;
                        registeredAvailable = any; trustedRefreshAt = clock(); ++trustedRevision;
                        // Last-key removal also retires an outstanding trusted
                        // grant. A number-derived grant and an already-claimed
                        // session have separate authority and remain unchanged.
                        if (!any && !isClaimed && registeredSession && enrollmentInvitation != null)
                        {
                            enrollmentInvitation.Revoke(); enrollmentInvitation = null;
                            registeredSession = false; enrollmentName = null; enrollmentPeer = null;
                            enrollmentAllowsFiles = false;
                        }
                        break;
                    }
                }
            }
            finally { lock (gate) trustedRevocationPending = false; }
        }

        private bool IsRegisteredResumeEligible()
        {
            lock (gate) return registeredSession || registrationUsed || registeredAvailable;
        }

        private string IssueTrustedGrant(IPAddress peer, string name)
        {
            // While Windows is locked or on a non-Default input desktop, decline with
            // transient "busy" instead of opening 48631 into a failing capture session.
            // Port 48635 stays alive and Mac keeps automatic reconnect backoff cleanly.
            if (!pausedDesktopAllowed()) throw new ProtocolException("busy");
            lock (gate)
            {
                if (isStopped || isClaimed || !enrollmentMode || !IsAllowedPeer(peer)) throw new ProtocolException("busy");
                EnrollmentProtocol.ValidName(name);
                if (enrollmentInvitation != null && !enrollmentInvitation.IsExpired) throw new ProtocolException("busy");
                if (enrollmentInvitation != null) enrollmentInvitation.Revoke();
                enrollmentInvitation = new Invitation(clock, 30000); enrollmentName = name; enrollmentPeer = peer;
                enrollmentAllowsFiles = fileOptions != null; registeredSession = true; invitation.Revoke();
                return enrollmentInvitation.Encode(address, Port, Pin);
            }
        }

        private EnrollmentGrant IssueEnrollmentGrant(byte[] slot, string name, IPAddress peer)
        { return IssueEnrollmentGrantWithFiles(slot, name, peer, false); }

        private EnrollmentGrant IssueEnrollmentGrantWithFiles(byte[] slot, string name, IPAddress peer, bool wantsFiles)
        {
            EnrollmentGrant result;
            lock (gate)
            {
                if (!enrollmentMode || isStopped || isClaimed || enrollmentInvitation != null || enrollment == null ||
                    enrollment.Slot.IsConsumed || !enrollment.Slot.Busy || enrollment.Slot.LifetimeRemainingMilliseconds <= 0 ||
                    !NativeProtocol.Equal(slot, enrollment.Slot.Id)) throw new ProtocolException("expired");
                EnrollmentProtocol.ValidName(name);
                if (!IsAllowedPeer(peer)) throw new ProtocolException("auth");
                // Consume and mint while Stop is excluded by this run's gate.
                // The caller has already authenticated and validated ClientConfirm.
                enrollment.Slot.Confirm();
                Invitation grant = new Invitation(clock, 30000);
                try
                {
                    string encoded = grant.Encode(address, Port, Pin);
                    byte[] grantId = EnrollmentProtocol.Random(16);
                    int remaining = grant.RemainingMilliseconds;
                    if (remaining < 1) throw new ProtocolException("expired");
                    result = new EnrollmentGrant(slot, grantId, encoded, remaining);
                    // A new capability, never the fallback T1, owns this one pregrant.
                    invitation.Revoke(); enrollmentInvitation = grant; enrollmentName = name; enrollmentPeer = peer;
                    registrationHash = grant.RegistrationHash; registrationUsed = false; registeredSession = false;
                    enrollmentAllowsFiles = wantsFiles && fileOptions != null;
                    ++enrollmentGrantsIssued;
                }
                catch { grant.Revoke(); throw; }
            }
            Notify("연결번호를 확인했어요. Mac의 화면 연결을 준비하고 있어요.");
            return result;
        }

        private Invitation ClaimInvitation
        { get { lock (gate) return enrollmentMode ? enrollmentInvitation : invitation; } }

        private void RefreshTrustedAvailability()
        {
            long revision;
            lock (gate)
            {
                if (!enrollmentMode || trustedDevices == null || isClaimed || isStopped || trustedRevocationPending ||
                    clock() - trustedRefreshAt < Stopwatch.Frequency) return;
                trustedRefreshAt = clock(); revision = trustedRevision;
            }
            // DPAPI/store contention must not hold the session's Stop gate.
            // A failed store read is not a lost media transport. Preserve the
            // fail-closed policy and prevent automatic replacement of this run.
            bool any;
            try { any = trustedDevices.HasDevices; }
            catch { throw new ProtocolException("auth", "trusted-storage"); }
            lock (gate) { if (!isClaimed && !isStopped && !trustedRevocationPending && revision == trustedRevision) registeredAvailable = any; }
        }

        private bool CredentialsExpired
        {
            get
            {
                RefreshTrustedAvailability();
                lock (gate)
                {
                    if (!enrollmentMode) return invitation.IsExpired;
                    // Allow the already-authenticated revocation's bounded ACK
                    // write to finish before expiry closes its exact socket.
                    if (!isClaimed && trustedRevocationPending) return false;
                    if (trustedServer != null && registeredAvailable && !isClaimed)
                    {
                        if (enrollmentInvitation != null && enrollmentInvitation.IsExpired)
                        { enrollmentInvitation.Revoke(); enrollmentInvitation = null; }
                        return false;
                    }
                    return enrollmentInvitation == null ? !NumberCanProgress : enrollmentInvitation.IsExpired;
                }
            }
        }
    }
}
