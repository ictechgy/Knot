// SPDX-License-Identifier: GPL-3.0-only
using System;
using System.Collections.Generic;
using System.Net;
using System.Net.NetworkInformation;

namespace Knot.NativePreview
{
    internal static partial class NativeChecks
    {
        private static uint NextChaosUInt32(ref uint state)
        {
            // Deterministic xorshift32 PRNG (strict C# 5).
            state ^= state << 13;
            state ^= state >> 17;
            state ^= state << 5;
            return state;
        }

        private static void RecoveryChaosChecks()
        {
            uint rng = 0x5EED19u;
            int totalStarts = 0;

            // 1. 200 seeded randomized TryResume / ShouldRetry state-machine transitions.
            for (int step = 0; step < 200; ++step)
            {
                bool ownerRequested = (NextChaosUInt32(ref rng) & 1u) != 0u;
                bool closing = (NextChaosUInt32(ref rng) % 5u) == 0u;
                bool eligible = (NextChaosUInt32(ref rng) % 4u) != 0u;
                int storeMode = (int)(NextChaosUInt32(ref rng) % 3u); // 0=has, 1=empty, 2=throw
                bool adapterOk = (NextChaosUInt32(ref rng) & 1u) != 0u;
                bool startOk = (NextChaosUInt32(ref rng) & 1u) != 0u;
                int attempt = (int)(NextChaosUInt32(ref rng) % 12u) - 3; // [-3 .. 8]

                int startCalls = 0;
                Func<bool> hasDev = delegate
                {
                    if (storeMode == 2) throw new InvalidOperationException("synthetic-dpapi-fault");
                    return storeMode == 0;
                };
                Func<bool> ensureAdapter = delegate { return adapterOk; };
                Func<bool> startHost = delegate { ++startCalls; ++totalStarts; return startOk; };

                ShareResumeOutcome outcome = ShareLifecycle.TryResume(
                    ownerRequested, closing, eligible, hasDev, ensureAdapter, startHost);

                if (closing)
                {
                    Check(outcome == ShareResumeOutcome.Closing && startCalls == 0);
                }
                else if (!ownerRequested)
                {
                    Check(outcome == ShareResumeOutcome.OwnerStopped && startCalls == 0);
                }
                else if (!eligible)
                {
                    Check(outcome == ShareResumeOutcome.NotEligible && startCalls == 0);
                }
                else if (storeMode == 2)
                {
                    Check(outcome == ShareResumeOutcome.StoreUnavailable && startCalls == 0);
                }
                else if (storeMode == 1)
                {
                    Check(outcome == ShareResumeOutcome.NoRegisteredDevices && startCalls == 0);
                }
                else if (!adapterOk)
                {
                    Check(outcome == ShareResumeOutcome.AdapterUnavailable && startCalls == 0);
                }
                else if (!startOk)
                {
                    Check(outcome == ShareResumeOutcome.StartFailed && startCalls == 1);
                }
                else
                {
                    Check(outcome == ShareResumeOutcome.Started && startCalls == 1);
                }

                int delayMs;
                bool retry = ShareLifecycle.ShouldRetry(outcome, attempt, out delayMs);
                bool expectedRetry = (outcome == ShareResumeOutcome.AdapterUnavailable ||
                    outcome == ShareResumeOutcome.StartFailed ||
                    outcome == ShareResumeOutcome.StoreUnavailable) && attempt >= 0;
                Check(retry == expectedRetry);
                if (expectedRetry)
                {
                    int expectedIdx = attempt < ShareLifecycle.TransientRetryDelaysMs.Length
                        ? attempt
                        : ShareLifecycle.TransientRetryDelaysMs.Length - 1;
                    Check(delayMs == ShareLifecycle.TransientRetryDelaysMs[expectedIdx]);
                }
                else
                {
                    Check(delayMs == 0);
                }
            }
            Check(totalStarts > 0);

            // 2. Certificate migration & failure-atomicity chaos across all flag/fault combinations.
            for (int i = 0; i < 64; ++i)
            {
                bool legacy = (NextChaosUInt32(ref rng) & 1u) != 0u;
                bool renewal = (NextChaosUInt32(ref rng) & 1u) != 0u;
                bool compat = (NextChaosUInt32(ref rng) & 1u) != 0u;
                int faultKind = (int)(NextChaosUInt32(ref rng) % 3u); // 0=ok, 1=generic fail, 2=renewal required
                int renewCalls = 0, convertCalls = 0;
                string guidance;

                bool ok = ShareLifecycle.PrepareCertificateBeforeShare(
                    ref renewal,
                    ref compat,
                    legacy,
                    delegate
                    {
                        ++renewCalls;
                        if (faultKind != 0) throw new InvalidOperationException("renew-fault");
                    },
                    delegate
                    {
                        ++convertCalls;
                        if (faultKind == 2) throw new CertificateRenewalRequiredException();
                        if (faultKind == 1) throw new InvalidOperationException("convert-fault");
                    },
                    out guidance);

                if (legacy)
                {
                    Check(ok && renewCalls == 0 && convertCalls == 0 && guidance == null);
                }
                else if (renewCalls > 0)
                {
                    Check(convertCalls == 0);
                    Check(ok == (faultKind == 0));
                    if (ok) Check(!renewal && !compat && guidance == null);
                    else Check(renewal && guidance != null);
                }
                else if (convertCalls > 0)
                {
                    if (faultKind == 0) Check(ok && !renewal && !compat && guidance == null);
                    else if (faultKind == 2) Check(!ok && renewal && !compat && guidance != null);
                    else Check(!ok && compat && guidance != null);
                }
                else
                {
                    Check(ok && !renewal && !compat && guidance == null);
                }
            }

            // 3. Adapter churn & update-resume boundary chaos.
            List<AdapterChoice> pool = new List<AdapterChoice>();
            pool.Add(new AdapterChoice(IPAddress.Parse("192.168.1.10"), "Wi-Fi", NetworkInterfaceType.Wireless80211, true));
            pool.Add(new AdapterChoice(IPAddress.Parse("100.64.2.9"), "Tailscale", NetworkInterfaceType.Tunnel, false));
            pool.Add(new AdapterChoice(IPAddress.Parse("10.0.0.5"), "Ethernet", NetworkInterfaceType.Ethernet, true));

            for (int i = 0; i < 40; ++i)
            {
                int count = (int)(NextChaosUInt32(ref rng) % 4u);
                List<AdapterChoice> subset = new List<AdapterChoice>();
                for (int k = 0; k < count; ++k) subset.Add(pool[(i + k) % pool.Count]);
                IPAddress preferred = (NextChaosUInt32(ref rng) & 1u) == 0u
                    ? pool[(int)(NextChaosUInt32(ref rng) % (uint)pool.Count)].Address
                    : IPAddress.Parse("172.16.99.99");
                int idx = ShareLifecycle.SelectPreferredAdapterIndex(subset, preferred);
                if (subset.Count == 0) Check(idx == -1);
                else
                {
                    Check(idx >= 0 && idx < subset.Count);
                    for (int k = 0; k < subset.Count; ++k)
                        if (subset[k].Address.Equals(preferred)) Check(idx == k);
                }
            }

            // 4. HostSessionController rapid state-transition chaos (never starts real sockets).
            int notifyCount = 0;
            HostSessionController controller = new HostSessionController(
                delegate(Action a) { a(); },
                delegate { ++notifyCount; },
                delegate(bool _) { },
                delegate(bool _) { });

            for (int i = 0; i < 50; ++i)
            {
                switch (NextChaosUInt32(ref rng) % 6u)
                {
                    case 0u:
                        controller.InitializeStartupState((NextChaosUInt32(ref rng) & 1u) != 0u);
                        break;
                    case 1u:
                        controller.FailShareStart("chaos-fail-" + i);
                        Check(!controller.BuildSnapshot(true, false).CanCopy);
                        Check(controller.BuildSnapshot(true, false).Phase == HostViewPhase.Failed);
                        break;
                    case 2u:
                        controller.StopShare();
                        Check(!controller.ShareRequested);
                        Check(!controller.BuildSnapshot(true, false).CanCopy);
                        break;
                    case 3u:
                        controller.Decide((NextChaosUInt32(ref rng) & 1u) != 0u);
                        break;
                    case 4u:
                        controller.RawFileStatus = "notice-" + i;
                        controller.ClearFileStatusIfIdle();
                        Check(controller.RawFileStatus == "");
                        break;
                    default:
                        controller.SetStatus("status-" + i);
                        break;
                }
                Check(!controller.HasServer && !controller.IsActive);
            }
            controller.Shutdown();
            Check(!controller.ShareRequested && !controller.HasServer && notifyCount > 0);

            // 5. Real loopback locked-desktop regression: trusted connect while locked returns
            // transient "busy" without killing port 48635, and succeeds immediately after unlock.
            NativeTrustedDeviceStore lockStore = new NativeTrustedDeviceStore(new MemoryTrustStorage());
            lockStore.Add(TrustId(1), "Synthetic MacBook", TrustId(9));
            byte[] lockKey = NativeProtocol.DecodeToken(TrustId(9));
            int desktopUnlocked = 0;
            FakeMediaFactory lockMedia = new FakeMediaFactory();
            using (HostServer lockedHost = new HostServer(IPAddress.Loopback, 0, lockMedia, new FakeInput(), true, null, true,
                System.Diagnostics.Stopwatch.GetTimestamp, "Locked Host",
                syntheticTrustedDevices: lockStore,
                syntheticPausedDesktopAllowed: delegate { return System.Threading.Interlocked.CompareExchange(ref desktopUnlocked, 0, 0) == 1; }))
            {
                lockedHost.Start();
                Packet busy = ChaosTrustedConnect(lockedHost, TrustId(1), lockKey);
                Check(busy.Kind == 127 && StrictJson.String(StrictJson.Parse(busy.Payload, "code"), "code") == "busy");
                Check(!lockedHost.WaitStopped(80) && lockedHost.HasRegisteredDevices && lockMedia.Opened == 0);
                System.Threading.Interlocked.Exchange(ref desktopUnlocked, 1);
                Packet granted = ChaosTrustedConnect(lockedHost, TrustId(1), lockKey);
                Check(granted.Kind == 1 && StrictJson.Utf8.GetString(granted.Payload).Contains("invitation"));
                lockedHost.Stop();
                Check(lockedHost.WaitStopped(4000));
            }
            Array.Clear(lockKey, 0, lockKey.Length);
        }

        private static Packet ChaosTrustedConnect(HostServer host, string id, byte[] key)
        {
            using (System.Net.Sockets.TcpClient client = new System.Net.Sockets.TcpClient())
            {
                client.Connect(IPAddress.Loopback, host.TrustedPort);
                client.ReceiveTimeout = client.SendTimeout = 3000;
                using (System.Net.Security.SslStream tls = new System.Net.Security.SslStream(client.GetStream(), false,
                    delegate(object sender, System.Security.Cryptography.X509Certificates.X509Certificate peer, System.Security.Cryptography.X509Certificates.X509Chain chain, System.Net.Security.SslPolicyErrors errors)
                    { return RunCertificate.VerifyPinned(peer, errors, host.Pin); }))
                {
                    tls.AuthenticateAsClient("knot-native", null, System.Security.Authentication.SslProtocols.Tls12, false);
                    TrustedWrite(tls, "{\"op\":\"connect\",\"id\":" + StrictJson.Quote(id) + ",\"name\":\"Synthetic Mac\",\"value\":\"\",\"key\":\"\"}");
                    Packet challenge = ReadRawTrustedPacket(tls);
                    Check(challenge.Kind == 1);
                    string nonce = StrictJson.String(StrictJson.Parse(challenge.Payload, "nonce"), "nonce");
                    byte[] proof = NativeTrustedDevices.Proof(key, id, nonce, "Synthetic Mac", host.Pin, "connect");
                    TrustedWrite(tls, "{\"proof\":" + StrictJson.Quote(NativeProtocol.Base64Url(proof)) + "}");
                    return ReadRawTrustedPacket(tls);
                }
            }
        }

        private static Packet ReadRawTrustedPacket(System.IO.Stream stream)
        {
            byte[] header = NativeProtocol.ReadExactly(stream, 5);
            uint length = NativeProtocol.U32(header, 1);
            Check(length > 0 && length <= 4096);
            return new Packet(header[0], NativeProtocol.ReadExactly(stream, (int)length));
        }
    }
}
