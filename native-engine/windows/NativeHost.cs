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
    internal enum HostEnrollmentState { None, Number, Pending, RegisteredWaiting, Stopped }

    internal sealed partial class HostServer : IDisposable
    {
        private readonly object gate = new object();
        private readonly IPAddress address;
        private readonly int port;
        private readonly bool syntheticLoopback;
        private readonly IMediaFactory mediaFactory;
        private readonly IInputSink inputSink;
        private readonly RunCertificate certificate;
        private readonly Invitation invitation;
        private readonly bool enrollmentMode;
        private readonly Func<long> clock;
        private readonly Func<long> inputClock;
        private readonly EnrollmentServer enrollment;
        private readonly FileSharingOptions fileOptions;
        private FileServer files;
        private readonly bool audioAllowed;
        private readonly IAudioCaptureFactory audioFactory;
        private NativeAudioServer audio;
        private byte[] sessionAudioKey;
        internal Action<string> AudioStatusChanged;
        private TrustedDeviceServer trustedServer;
        private readonly INativeTrustedDeviceStore trustedDevices;
        private readonly IClipboardText syntheticClipboard;
        private long trustedRefreshAt, trustedRevision;
        private bool trustedRevocationPending, enrollmentUnavailable;
        internal int TrustedPort { get { return trustedServer == null ? 0 : trustedServer.ListeningPort; } }
        private bool IsAllowedPeer(IPAddress peer)
        { return NativeProtocol.IsPrivate(peer) || syntheticLoopback && IPAddress.IsLoopback(peer); }
        private byte[] registrationHash;
        private long registrationDeadline;
        private bool registrationUsed, registeredSession, registeredAvailable;
        private readonly IHostShellAdapters shell;
        private readonly bool offersClipboard;
        private IHostClipboardSession clipboard;
        private NativeQualityController quality;
        private VideoControlMailbox videoControl;
        private bool claimedVideoControl, claimedCapabilities, videoInputSuspended;
        private readonly Func<bool> pausedDesktopAllowed;
        internal bool IsRegisteredSession { get { lock (gate) return registeredSession; } }
        internal bool HasRegisteredDevices { get { lock (gate) return registeredAvailable; } }
        private bool mayResumeRegisteredConnection, terminalFailure;
        internal bool MayResumeRegisteredConnection { get { lock (gate) return mayResumeRegisteredConnection; } }
        private bool enrollmentAllowsFiles, claimedFiles;
        private IPAddress claimedPeer;
        private Invitation enrollmentInvitation;
        private int enrollmentGrantsIssued;
        private string enrollmentName;
        private IPAddress enrollmentPeer;
        private readonly ManualResetEvent approval;
        private readonly ManualResetEvent stopped;
        private readonly ManualResetEvent workerDone;
        private readonly Thread worker;
        private readonly TcpListener listener;
        private TcpClient client;
        private SslStream stream;
        private InputSession input;
        private bool isStopped, approved, isClaimed, active, handlesDisposed;
        private long lastRead;
        private string peerName;
        private ApprovalMetadata approvalMetadata;
        internal readonly RunIdentity Identity;
        internal Action<string> StatusChanged;
        internal Action<ApprovalMetadata> ApprovalRequested;
        internal Action<ApprovalMetadata> ClaimAccepted;
        internal Action Finished;
        internal Action<string> FileStatusChanged;
        internal int Port { get { return port; } }
        internal int AudioPort { get { lock (gate) return isStopped || !active || audio == null ? 0 : audio.Port; } }
        internal string Pin { get { return Identity.Pin; } }
        internal string OwnedKeyContainerName { get { return certificate.OwnedKeyContainerName; } }
        internal bool IsActive { get { lock (gate) return active; } }
        internal bool UsesEnrollment { get { return enrollmentMode; } }
        internal string EnrollmentCode { get { return enrollment == null ? "" : enrollment.Code; } }
        internal int EnrollmentPort { get { return enrollment == null ? 0 : enrollment.Port; } }
        internal int DiscoveryPort { get { return enrollment == null ? 0 : enrollment.DiscoveryPort; } }
        internal int EnrollmentGrantsIssued { get { lock (gate) return enrollmentGrantsIssued; } }
        internal int EnrollmentAttempts { get { return enrollment == null ? 0 : enrollment.Slot.Attempts; } }
        internal bool EnrollmentBusy { get { return enrollment != null && enrollment.Slot.Busy; } }
        internal bool EnrollmentReady { get { lock (gate) return enrollmentMode && !isStopped && enrollmentInvitation != null; } }
        internal HostServer(IPAddress address, int port, IMediaFactory mediaFactory, IInputSink inputSink, bool syntheticLoopback, Invitation invitation)
            : this(address, port, mediaFactory, inputSink, syntheticLoopback, invitation, false, Stopwatch.GetTimestamp, null) { }
        internal HostServer(IPAddress address, int port, IMediaFactory mediaFactory, IInputSink inputSink, bool syntheticLoopback,
                            Invitation invitation, bool enrollmentMode, Func<long> clock, string deviceName, Func<long> inputClock = null,
                            FileSharingOptions files = null, Action<int, int, int> syntheticAfterEnrollment = null,
                            bool allowAudio = false, IAudioCaptureFactory audioFactory = null, bool syntheticRegisteredDevices = false,
                            INativeTrustedDeviceStore syntheticTrustedDevices = null, IClipboardText syntheticClipboard = null, Func<bool> syntheticPausedDesktopAllowed = null,
                            IHostShellAdapters shell = null)
        {
            HostGuidance.ValidateConstructorOptions(
                address, port, syntheticLoopback, enrollmentMode,
                syntheticAfterEnrollment != null, syntheticRegisteredDevices,
                syntheticTrustedDevices != null, syntheticClipboard != null,
                syntheticPausedDesktopAllowed != null);
            pausedDesktopAllowed = syntheticLoopback ? (syntheticPausedDesktopAllowed ?? new Func<bool>(delegate { return true; })) : new Func<bool>(WindowsPausedDesktopPolicy.Allowed);
            trustedDevices = syntheticLoopback ? syntheticTrustedDevices : NativeTrustedDevices.Production;
            this.syntheticClipboard = syntheticClipboard; this.shell = shell;
            offersClipboard = inputSink is WindowsInputSink || syntheticClipboard != null;
            if (offersClipboard && shell == null) throw new ArgumentException("Real input or clipboard sharing requires the Windows shell adapters.");
            this.address = address; this.syntheticLoopback = syntheticLoopback;
            this.enrollmentMode = enrollmentMode; this.clock = clock ?? new Func<long>(Stopwatch.GetTimestamp);
            this.inputClock = inputClock ?? new Func<long>(Stopwatch.GetTimestamp);
            fileOptions = files;
            audioAllowed = allowAudio; this.audioFactory = audioFactory ?? new WindowsAudioCaptureFactory();
            this.mediaFactory = mediaFactory; this.inputSink = inputSink;
            try
            {
                approval = new ManualResetEvent(false); stopped = new ManualResetEvent(false); workerDone = new ManualResetEvent(false);
                this.invitation = invitation ?? new Invitation(this.clock);
                certificate = enrollmentMode && !syntheticLoopback ? RunCertificate.Persistent() : new RunCertificate();
                Identity = new RunIdentity(certificate.Pin);
                registeredAvailable = trustedDevices != null ? enrollmentMode && trustedDevices.HasDevices : syntheticRegisteredDevices;
                trustedRefreshAt = this.clock();
                listener = new TcpListener(address, port);
                listener.Start(1);
                this.port = ((IPEndPoint)listener.LocalEndpoint).Port;
                if (enrollmentMode)
                {
                    string name = deviceName ?? Environment.MachineName;
                    try { EnrollmentProtocol.ValidName(name); } catch (ProtocolException) { name = "Windows PC"; }
                    enrollment = new EnrollmentServer(address, name, syntheticLoopback, this.clock,
                        IssueEnrollmentGrant, delegate(EnrollmentFailure failure) {
                            lock (gate) enrollmentUnavailable = true;
                            bool registeredWaiting = trustedServer != null && HasRegisteredDevices;
                            Notify(registeredWaiting && failure == EnrollmentFailure.Unavailable ? EnrollmentGuidance.RegisteredWaiting : EnrollmentGuidance.For(failure));
                            if (!registeredWaiting) Stop();
                        }, Notify,
                        issueWithFiles: IssueEnrollmentGrantWithFiles);
                    if (syntheticAfterEnrollment != null) syntheticAfterEnrollment(this.port, enrollment.Port, enrollment.DiscoveryPort);
                    if (trustedDevices != null)
                        trustedServer = new TrustedDeviceServer(address, certificate.Certificate, Pin, RegisterDevice, IssueTrustedGrant, delegate { return !Stopping; },
                            syntheticLoopback: syntheticLoopback, port: syntheticLoopback ? 0 : TrustedDeviceServer.Port,
                            lookupKey: trustedDevices.Key, revoke: RevokeRegisteredDevice, revokeFinished: FinishRegisteredRevocation);
                }
                worker = new Thread(Run); worker.IsBackground = true; worker.Name = "Knot native media writer";
                worker.SetApartmentState(ApartmentState.MTA);
            }
            catch
            {
                // Construction owns every resource until this transaction commits.
                // In particular, enrollment has already bound TCP/UDP before the
                // trusted listener is attempted. Teardown must not wait for GC or
                // mask the original failure if one independent cleanup fails.
                try { if (trustedServer != null) trustedServer.Dispose(); } catch { }
                try { if (enrollment != null) enrollment.Dispose(); } catch { }
                try { if (listener != null) listener.Stop(); } catch { }
                try { if (certificate != null) certificate.Dispose(); } catch { }
                try { if (this.invitation != null) this.invitation.Revoke(); } catch { }
                try { if (workerDone != null) workerDone.Dispose(); } catch { }
                try { if (stopped != null) stopped.Dispose(); } catch { }
                try { if (approval != null) approval.Dispose(); } catch { }
                throw;
            }
        }
        internal void Start() { if (enrollment != null) enrollment.Start(); if (trustedServer != null) trustedServer.Start(); worker.Start(); }
        internal string GetInvitation()
        {
            lock (gate)
            {
                if (enrollmentMode || isStopped || isClaimed) throw new ProtocolException("expired");
                return invitation.Encode(address, Port, Pin);
            }
        }
        internal void RespondToApproval(bool allow)
        {
            lock (gate)
            {
                if (enrollmentMode || isStopped || !isClaimed || approval.WaitOne(0)) return;
                approved = allow; approval.Set();
            }
        }
        private bool Stopping { get { lock (gate) return isStopped; } }
        private void Notify(string text) { Action<string> action = StatusChanged; if (action != null) action(text); }
        private void Run()
        {
            Thread reader = null;
            IMediaSource media = null;
            Timer watchdog = null;
            try
            {
                Notify(enrollmentMode ? EnrollmentGuidance.Ready : "Invitation ready. Expires in 120 seconds. Waiting for a viewer.");
                while (!Stopping)
                {
                    if (CredentialsExpired) throw new ProtocolException("expired");
                    if (!listener.Pending()) { if (stopped.WaitOne(50)) return; continue; }
                    TcpClient accepted = listener.AcceptTcpClient();
                    IPAddress remote = ((IPEndPoint)accepted.Client.RemoteEndPoint).Address;
                    if (!IsAllowedPeer(remote)) { accepted.Close(); continue; }
                    if (!MayAttemptClaim(remote)) { accepted.Close(); continue; }
                    if (!TryClaim(accepted, remote)) continue;
                    SslStream tls = stream;
                    // A claim consumes this run's invitation even if approval is denied.
                    listener.Stop();
                    Action<ApprovalMetadata> acceptedClaim = ClaimAccepted;
                    if (acceptedClaim != null) acceptedClaim(approvalMetadata);
                    if (!enrollmentMode)
                    {
                        Notify("Viewer is waiting for your approval. No capture or input has started.");
                        Action<ApprovalMetadata> request = ApprovalRequested;
                        if (request != null) request(approvalMetadata);
                        WaitForApproval(tls);
                    }
                    lock (gate) { if (isStopped) return; if (!approved) throw new ProtocolException("declined"); }
                    NativeProtocol.Write(tls, 4, new byte[0]);
                    Notify("Approved. Initializing the primary SDR display and hardware encoder.");
                    media = mediaFactory.Open(); // create/read/close all stay on this MTA writer.
                    byte[] ready = media.Info.Ready();
                    if (media is IAdaptiveMediaSource) {
                        quality = new NativeQualityController(media.Info); ready = NativeQualityController.WithOffer(ready);
                    }
                    IConfigurableMediaFactory configurable = mediaFactory as IConfigurableMediaFactory;
                    if (claimedVideoControl && configurable != null && media is IDrainableMediaSource && quality != null)
                    {
                        media.Info.ValidateProfile(configurable.InitialConfig);
                        videoControl = new VideoControlMailbox();
                        ready = VideoControlProtocol.WithOffer(ready);
                    }
                    if (claimedCapabilities) ready = HostCapabilities.WithOffer(ready, HostCapabilities.WindowsDefault);
                    FileServer preparedFiles = null;
                    if (claimedFiles)
                    {
                        try { preparedFiles = new FileServer(address, claimedPeer, certificate.Certificate, fileOptions, gate, delegate { return active && !isStopped; },
                            captureDrag: CaptureExplorerDrag, cancelDrag: CancelExplorerDrag); }
                        catch (Exception)
                        {
                            Action<string> fileStatus = FileStatusChanged;
                            if (fileStatus != null) fileStatus("파일 공유 폴더를 준비하지 못했어요. 화면 연결은 계속 사용할 수 있어요.");
                        }
                    }
                    lock (gate)
                    {
                        if (isStopped) { if (preparedFiles != null) preparedFiles.Dispose(); return; }
                        input = new InputSession(inputSink, media.Info.Rectangle);
                        input.ExplorerReleaseFailed = delegate { RecordTerminalFailure(); Stop(); };
                        if (offersClipboard)
                        {
                            clipboard = shell.OpenClipboard(ApplyClipboardShortcut,
                                delegate { lock (gate) return active && !isStopped && !videoInputSuspended; }, syntheticClipboard);
                            ready = ClipboardProtocol.WithOffer(ready);
                        }
                        files = preparedFiles;
                        // File authorization cannot race delivery of its offer.
                        // A failed Ready write reaches Stop and revokes both.
                        active = true;
                    }
                    if (preparedFiles != null) { preparedFiles.Start(); ready = FileProtocol.WithOffer(ready, preparedFiles.Token, preparedFiles.RootName); }
                    if (audioAllowed && sessionAudioKey != null)
                    {
                        NativeAudioServer preparedAudio = null;
                        try
                        {
                            preparedAudio = new NativeAudioServer(address, claimedPeer, certificate.Certificate, sessionAudioKey,
                                delegate { lock (gate) return active && !isStopped; }, audioFactory,
                                delegate(string message) { Action<string> status = AudioStatusChanged; if (status != null) status(message); }, syntheticLoopback,
                                syntheticLoopback ? 0 : NativeAudioProtocol.Port);
                            bool cancelled;
                            lock (gate) { cancelled = isStopped; if (!cancelled) audio = preparedAudio; }
                            if (cancelled) { preparedAudio.Dispose(); return; }
                            preparedAudio.Start();
                        }
                        catch (Exception)
                        {
                            try { if (preparedAudio != null) preparedAudio.Dispose(); } catch { }
                            lock (gate) { if (audio == preparedAudio) audio = null; }
                            Action<string> status = AudioStatusChanged;
                            try { if (status != null) status("화면 연결은 계속되지만 Windows 재생 소리를 준비하지 못했어요."); } catch { }
                        }
                    }
                    lock (gate)
                    {
                        if (isStopped) return;
                        // Media initialization may legitimately consume the old
                        // claim-time window. Registration begins at Ready.
                        if (registrationHash != null) registrationDeadline = clock() + 30L * Stopwatch.Frequency;
                    }
                    NativeProtocol.Write(tls, 2, ready);
                    lock (gate) { if (isStopped) return; }
                    Notify("Sharing with claimed viewer label (UNVERIFIED): " + peerName + ". Stop revokes this temporary session.");
                    Interlocked.Exchange(ref lastRead, inputClock());
                    watchdog = new Timer(delegate
                    {
                        if (inputClock() - Interlocked.Read(ref lastRead) >= 10L * Stopwatch.Frequency)
                        {
                            NotifyTransportEnded(Guidance("timeout"));
                            Stop();
                        }
                    }, null, 250, 250);
                    reader = new Thread(ReadInput); reader.IsBackground = true; reader.Name = "Knot native input reader"; reader.Start();
                    byte[] encoded = new byte[NativeProtocol.VideoLimit - 17];
                    // Synchronous writes finish before the next frame overwrites
                    // this bounded buffer's valid prefix.
                    byte[] payload = new byte[NativeProtocol.VideoLimit];
                    ulong sequence = 0;
                    long lastHeartbeat = Stopwatch.GetTimestamp();
                    MediaConfig requestedProfile = configurable != null ? configurable.InitialConfig : new MediaConfig {
                        Width = media.Info.Width, Height = media.Info.Height, Fps = media.Info.Fps, Bitrate = media.Info.Bitrate };
                    MediaInfo currentInfo = media.Info;
                    ulong videoEpoch = 0;
                    while (!Stopping)
                    {
                        if (media == null && !pausedDesktopAllowed()) throw new ProtocolException("capture", "display");
                        WriteVideoSidecars(tls, ref lastHeartbeat);
                        VideoControlRequest request;
                        if (videoControl != null && sequence != 0 && videoControl.TryTake(out request))
                            ProcessVideoControl(request, ref media, ref requestedProfile, ref currentInfo, ref videoEpoch,
                                ref sequence, tls, encoded, payload, ref lastHeartbeat);
                        if (Stopping) return;
                        WriteVideoSidecars(tls, ref lastHeartbeat);
                        if (media == null)
                        {
                            stopped.WaitOne(100);
                            continue;
                        }
                        if (quality != null) quality.Apply(media);
                        uint written, flags; ulong timestamp;
                        int status = media.Read(encoded, out written, out flags, out timestamp);
                        ValidateMediaRead(status, written, flags, encoded, false);
                        if (Stopping) return;
                        if (status == 0) WriteVideoUnit(tls, encoded, payload, written, flags, timestamp, ref sequence);
                    }
                }
            }
            catch (ProtocolException error)
            {
                if (error.Code == "capture" && error.GuidanceCategory == "display" && IsRegisteredResumeEligible())
                { if (!Stopping) SendError(error.Code); NotifyTransportEnded(Guidance(error.GuidanceCategory)); }
                else { RecordTerminalFailure(error.Code); if (!Stopping) { SendError(error.Code); Notify(Guidance(error.GuidanceCategory)); } }
            }
            catch (AuthenticationException) { RecordTerminalFailure(); if (!Stopping) Notify("TLS authentication failed. Create a new invitation."); }
            catch (IOException) { NotifyTransportEnded(); }
            catch (SocketException) { NotifyTransportEnded(); }
            catch (ObjectDisposedException) { }
            catch (Exception) { RecordTerminalFailure(); if (!Stopping) { SendError("capture"); Notify("Native preview could not start. Check the bundled media engine and supported SDR display."); } }
            finally
            {
                Stop();
                if (watchdog != null) watchdog.Dispose();
                if (reader != null && reader != Thread.CurrentThread) reader.Join(1500);
                try { if (stream != null) stream.Dispose(); } catch { }
                try { if (media != null) media.Dispose(); }
                finally
                {
                    try { if (enrollment != null) enrollment.Dispose(); }
                    finally
                    {
                        if (files != null) files.Dispose();
                        if (audio != null) audio.Dispose();
                        if (clipboard != null) clipboard.Dispose();
                        if (trustedServer != null) trustedServer.Dispose();
                        certificate.Dispose();
                        workerDone.Set();
                        Action finished = Finished; if (finished != null) finished();
                    }
                }
            }
        }
        private void RecordTerminalFailure(string code = null)
        {
            lock (gate)
            {
                // Stop may make an already-read input packet observe "closed".
                // Every other terminal failure wins over concurrent socket IO,
                // including IO caused by its own notification/teardown window.
                if (code == "closed" && isStopped) return;
                terminalFailure = true; mayResumeRegisteredConnection = false;
            }
        }
        private void NotifyTransportEnded(string guidance = null)
        {
            bool resume;
            lock (gate)
            {
                if (isStopped || terminalFailure) return;
                // A fresh number claim is temporary even when this host has
                // older saved devices. Keep their listener eligible to resume;
                // the owner must still want sharing and every reconnect must
                // authenticate a fresh trusted-device challenge and pinned TLS.
                resume = mayResumeRegisteredConnection = registeredSession || registrationUsed || registeredAvailable;
            }
            Notify(guidance ?? HostGuidance.TransportEnded(resume));
        }
        private void SendError(string code)
        {
            // Only the writer owns server->client writes; this method is called there.
            try { if (stream != null && stream.IsAuthenticated && !Stopping) NativeProtocol.Write(stream, 127, NativeProtocol.Error(code)); }
            catch { }
        }
        internal static string Guidance(string code) { return HostGuidance.For(code); }
        internal void Stop()
        {
            InputSession ownedInput;
            TcpClient ownedClient;
            FileServer ownedFiles;
            NativeAudioServer ownedAudio;
            lock (gate)
            {
                if (isStopped) return;
                isStopped = true; active = false;
                invitation.Revoke(); stopped.Set(); approval.Set();
                if (enrollmentInvitation != null) enrollmentInvitation.Revoke();
                if (registrationHash != null) { Array.Clear(registrationHash, 0, registrationHash.Length); registrationHash = null; }
                if (sessionAudioKey != null) { Array.Clear(sessionAudioKey, 0, sessionAudioKey.Length); sessionAudioKey = null; }
                ownedInput = input; ownedClient = client; ownedFiles = files;
                ownedAudio = audio;
            }
            try { listener.Stop(); } catch { }
            if (enrollment != null) enrollment.Stop();
            if (trustedServer != null) trustedServer.Stop();
            if (ownedFiles != null) ownedFiles.Stop();
            if (ownedAudio != null) ownedAudio.Stop();
            // Closing the socket interrupts TLS reads/writes and their bounded budgets.
            try { if (ownedClient != null) ownedClient.Close(); } catch { }
            if (ownedInput != null) ownedInput.Close();
        }
        internal bool WaitStopped(int milliseconds) { return workerDone.WaitOne(milliseconds); }
        public void Dispose()
        {
            Stop();
            bool ended;
            if (worker.ThreadState == System.Threading.ThreadState.Unstarted || (worker.ThreadState & System.Threading.ThreadState.Unstarted) != 0)
            { if (enrollment != null) enrollment.Dispose(); if (trustedServer != null) trustedServer.Dispose(); certificate.Dispose(); workerDone.Set(); ended = true; }
            else ended = worker != Thread.CurrentThread && worker.Join(2000);
            if (ended)
            {
                lock (gate)
                {
                    if (handlesDisposed) return;
                    handlesDisposed = true;
                    approval.Dispose(); stopped.Dispose(); workerDone.Dispose();
                }
            }
        }
    }
}
