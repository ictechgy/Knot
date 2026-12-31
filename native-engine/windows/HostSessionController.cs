// SPDX-License-Identifier: GPL-3.0-only
using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Net;
using System.Runtime.InteropServices;
using System.Threading;

namespace Knot.NativePreview
{
    /// <summary>
    /// UI-independent controller owning HostServer lifecycle, RunPresentation,
    /// phase reconciliation, certificate migration flags, and bounded resume retries.
    /// </summary>
    internal sealed class HostSessionController
    {
        private readonly RunPresentation presentation = new RunPresentation();
        private readonly Action<Action> dispatchToUi;
        private readonly Action onStateChanged;
        private readonly Action<bool> onShowHelp;
        private readonly Action<bool> onLifecycleTimerEnabled;
        private readonly Action<bool> onKeepAwakeChanged;
        private HostServer server;
        private HostViewPhase phase;
        private string rawStatus = "";
        private string rawFileStatus = "";
        private bool invitationAvailable;
        private bool closing;
        private Timer retryTimer;
        private int retryGeneration;
        private IPAddress preferredAdapterAddress;
        private string preferredAdapterName;

        internal bool ShareRequested;
        internal bool CertificateCompatibilityRequired;
        internal bool CertificateRenewalRequired;
        internal IPAddress PreferredAdapterAddress { get { return preferredAdapterAddress; } }
        internal string PreferredAdapterName { get { return preferredAdapterName; } }

        internal HostSessionController(
            Action<Action> dispatchToUi,
            Action onStateChanged,
            Action<bool> onShowHelp,
            Action<bool> onLifecycleTimerEnabled,
            Action<bool> onKeepAwakeChanged = null)
        {
            this.dispatchToUi = dispatchToUi;
            this.onStateChanged = onStateChanged;
            this.onShowHelp = onShowHelp;
            this.onLifecycleTimerEnabled = onLifecycleTimerEnabled;
            this.onKeepAwakeChanged = onKeepAwakeChanged;
        }

        internal void RememberPreferredAdapter(AdapterChoice choice)
        {
            if (choice == null) return;
            preferredAdapterAddress = choice.Address;
            preferredAdapterName = choice.FriendlyName;
        }

        private void CancelPendingRetry()
        {
            ++retryGeneration;
            if (retryTimer != null)
            {
                try { retryTimer.Dispose(); } catch { }
                retryTimer = null;
            }
        }

        private void UpdateKeepAwake(bool active)
        {
            if (onKeepAwakeChanged != null) onKeepAwakeChanged(active);
        }

        internal bool HasServer { get { return server != null; } }
        internal bool IsActive { get { return server != null && server.IsActive; } }
        internal string CurrentEnrollmentCode { get { return server == null ? "" : server.EnrollmentCode; } }
        internal string RawFileStatus
        {
            get { return rawFileStatus; }
            set { rawFileStatus = value ?? ""; }
        }

        internal void InitializeStartupState(bool hasAddress)
        {
            phase = hasAddress ? HostViewPhase.Idle : HostViewPhase.Failed;
            rawStatus = hasAddress
                ? "먼저 이 Windows에서 공유를 시작한 뒤, Mac에서 이 PC를 찾아 선택하세요."
                : "사용할 수 있는 사설 네트워크가 없어요. Wi-Fi나 Tailscale 연결을 확인해주세요.";
        }

        internal void LoadCertificateRequirements()
        {
            try
            {
                CertificateRenewalRequired = RunCertificate.RequiresRenewal();
                if (!CertificateRenewalRequired)
                    CertificateCompatibilityRequired = RunCertificate.RequiresCompatibilityMigration();
            }
            catch { /* StartShare reports a stored-identity failure without replacing it. */ }
        }

        internal HostViewSnapshot BuildSnapshot(bool hasAddress, bool legacyModeChecked)
        {
            ApprovalMetadata approval = presentation.Approval;
            return new HostViewSnapshot(
                phase, hasAddress, server != null, presentation.Pin,
                approval == null ? "" : approval.ClaimedViewerLabel,
                approval == null ? "" : approval.ObservedRemoteIPv4,
                PreviewCopy.Status(rawStatus), invitationAvailable,
                server == null ? !legacyModeChecked : server.UsesEnrollment);
        }

        internal void ClearFileStatusIfIdle()
        {
            if (server == null) rawFileStatus = "";
        }

        internal void SetStatus(string status)
        {
            rawStatus = status ?? "";
            onStateChanged();
        }

        internal void TickEnrollmentLifecycle()
        {
            if (server == null) return;
            HostViewPhase before = phase;
            HostEnrollmentState enrollmentState = server.EnrollmentState;
            phase = PreviewCopy.ReconcileEnrollmentPhase(phase, enrollmentState,
                presentation.IsCurrent(server.Identity) && server.IsActive);
            if (phase == HostViewPhase.RegisteredWaiting)
            {
                invitationAvailable = false;
                if (before != phase) rawStatus = EnrollmentGuidance.RegisteredWaiting;
            }
            else if (phase == HostViewPhase.Invitation && before != phase && enrollmentState == HostEnrollmentState.Number)
            {
                invitationAvailable = true;
                rawStatus = EnrollmentGuidance.Ready;
            }
            else if (phase == HostViewPhase.Stopping)
            {
                invitationAvailable = false;
            }
            if (before != phase) onStateChanged();
        }

        internal void CopyInvitation()
        {
            try
            {
                if (server != null && presentation.IsCurrent(server.Identity))
                {
                    SecretClipboard.CopyOwnInvitation(server.GetInvitation());
                    rawStatus = "연결 코드를 복사했어요. Mac에 붙여 넣어주세요. 코드는 공유 시작 후 2분 동안 한 번만 사용할 수 있어요.";
                }
            }
            catch (ProtocolException)
            {
                invitationAvailable = false;
                rawStatus = "이 연결 코드는 더 이상 사용할 수 없어요. 공유를 중지하고 새 코드를 만들어주세요.";
            }
            catch (ExternalException)
            {
                rawStatus = "클립보드를 사용할 수 없거나 기록 제외를 적용하지 못했어요. 코드 복사를 다시 시도해주세요.";
            }
            onStateChanged();
        }

        // The direct primary button is the only migration authorization path.
        // Resume/retry call StartShare directly and can never rotate identity.
        internal void StartShareFromButton(
            AdapterChoice selected, bool legacyMode, MediaQualityProfile quality,
            string advertisedName, bool allowFiles, string fileRootPath,
            Func<bool, bool> prepareAudio, Func<bool> refreshAdapter,
            Func<AdapterChoice> readSelectedAdapter, Func<bool> readLegacyMode,
            Func<MediaQualityProfile> readQuality, Func<bool> readAllowFiles,
            Func<string> readFileRootPath)
        {
            if (closing || server != null) return;
            string guidance;
            if (!ShareLifecycle.PrepareCertificateBeforeShare(
                ref CertificateRenewalRequired, ref CertificateCompatibilityRequired, legacyMode,
                RunCertificate.RenewExpiredPersistent, RunCertificate.ConvertPersistentForCompatibility, out guidance))
            {
                FailShareStart(guidance);
                return;
            }
            StartShare(selected, legacyMode, quality, advertisedName, allowFiles, fileRootPath, true,
                prepareAudio, refreshAdapter, readSelectedAdapter, readLegacyMode, readQuality, readAllowFiles, readFileRootPath);
        }

        internal void ResumeRegisteredHost(
            int attempt, string advertisedName,
            Func<bool, bool> prepareAudio, Func<bool> refreshAdapter,
            Func<AdapterChoice> readSelectedAdapter, Func<bool> readLegacyMode,
            Func<MediaQualityProfile> readQuality, Func<bool> readAllowFiles,
            Func<string> readFileRootPath)
        {
            CancelPendingRetry();
            int gen = retryGeneration;
            ShareResumeOutcome outcome = ShareLifecycle.TryResume(ShareRequested, closing, true, null,
                refreshAdapter, delegate {
                    StartShare(readSelectedAdapter(), readLegacyMode(), readQuality(), advertisedName,
                        readAllowFiles(), readFileRootPath(), false,
                        prepareAudio, refreshAdapter, readSelectedAdapter, readLegacyMode, readQuality, readAllowFiles, readFileRootPath);
                    return server != null;
                });
            if (outcome == ShareResumeOutcome.Started) return;
            retryTimer = ShareLifecycle.ScheduleTransientRetry(outcome, attempt, delegate {
                dispatchToUi(delegate {
                    if (!closing && ShareRequested && server == null && gen == retryGeneration)
                        ResumeRegisteredHost(attempt + 1, advertisedName, prepareAudio, refreshAdapter,
                            readSelectedAdapter, readLegacyMode, readQuality, readAllowFiles, readFileRootPath);
                });
            });
            if (retryTimer == null && !closing) UpdateKeepAwake(false);
        }

        internal void OnEnvironmentRecovered(
            string advertisedName,
            Func<bool, bool> prepareAudio, Func<bool> refreshAdapter,
            Func<AdapterChoice> readSelectedAdapter, Func<bool> readLegacyMode,
            Func<MediaQualityProfile> readQuality, Func<bool> readAllowFiles,
            Func<string> readFileRootPath)
        {
            if (closing || !ShareRequested || server != null) return;
            ResumeRegisteredHost(0, advertisedName, prepareAudio, refreshAdapter,
                readSelectedAdapter, readLegacyMode, readQuality, readAllowFiles, readFileRootPath);
        }

        internal void StartShare(
            AdapterChoice selected, bool legacyMode, MediaQualityProfile quality,
            string advertisedName, bool allowFiles, string fileRootPath, bool ownerInitiated,
            Func<bool, bool> prepareAudio, Func<bool> refreshAdapter,
            Func<AdapterChoice> readSelectedAdapter, Func<bool> readLegacyMode,
            Func<MediaQualityProfile> readQuality, Func<bool> readAllowFiles,
            Func<string> readFileRootPath)
        {
            if (server != null || selected == null) return;
            CancelPendingRetry();
            RememberPreferredAdapter(selected);
            bool audioAllowed = prepareAudio(ownerInitiated);
            ShareRequested = true;
            UpdateKeepAwake(true);
            try
            {
                HostServer run = new HostServer(selected.Address, 48631, new WindowsMediaFactory(quality), new WindowsInputSink(), false, null,
                    !legacyMode, Stopwatch.GetTimestamp, advertisedName,
                    files: allowFiles ? new FileSharingOptions(fileRootPath) : null,
                    allowAudio: audioAllowed);
                server = run; rawFileStatus = ""; presentation.Bind(run.Identity); phase = HostViewPhase.Invitation; invitationAvailable = true;
                run.AudioStatusChanged = delegate(string message)
                {
                    dispatchToUi(delegate {
                        if (server != run || !presentation.IsCurrent(run.Identity)) return;
                        rawStatus = message; onStateChanged();
                    });
                };
                run.FileStatusChanged = delegate(string text)
                {
                    dispatchToUi(delegate {
                        if (server != run || !presentation.IsCurrent(run.Identity)) return;
                        // Only the authored file-service notice is displayed here;
                        // media state/status remains owned by the media callbacks.
                        rawFileStatus = "파일 공유 폴더를 준비하지 못했어요. 화면 연결은 계속 사용할 수 있어요.";
                        onStateChanged();
                    });
                };
                run.StatusChanged = delegate(string text)
                {
                    dispatchToUi(delegate {
                        if (server != run || !presentation.IsCurrent(run.Identity)) return;
                        rawStatus = text;
                        if (run.IsActive) phase = HostViewPhase.Sharing;
                        else if (run.WaitingForRegisteredDevice) phase = HostViewPhase.RegisteredWaiting;
                        else if (run.EnrollmentReady && (phase == HostViewPhase.Invitation || phase == HostViewPhase.RegisteredWaiting)) phase = HostViewPhase.Preparing;
                        onStateChanged();
                    });
                };
                run.ApprovalRequested = delegate(ApprovalMetadata metadata)
                {
                    dispatchToUi(delegate {
                        if (server != run || !presentation.PublishApproval(run.Identity, metadata)) return;
                        invitationAvailable = false; phase = HostViewPhase.Request; onShowHelp(false); onStateChanged();
                    });
                };
                run.ClaimAccepted = delegate(ApprovalMetadata metadata)
                {
                    if (!run.UsesEnrollment) return;
                    dispatchToUi(delegate {
                        if (server != run || !presentation.PublishApproval(run.Identity, metadata)) return;
                        invitationAvailable = false; phase = HostViewPhase.Preparing; onShowHelp(false); onStateChanged();
                    });
                };
                run.Finished = delegate
                {
                    dispatchToUi(delegate {
                        if (server != run) return;
                        presentation.Clear(run.Identity); run.Dispose(); server = null; onLifecycleTimerEnabled(false);
                        phase = HostViewPhase.Stopped; invitationAvailable = false;
                        onStateChanged();
                        if (run.MayResumeRegisteredConnection)
                            ResumeRegisteredHost(0, advertisedName, prepareAudio, refreshAdapter,
                                readSelectedAdapter, readLegacyMode, readQuality, readAllowFiles, readFileRootPath);
                        else
                            UpdateKeepAwake(false);
                    });
                };
                rawStatus = run.UsesEnrollment ? EnrollmentGuidance.Ready : "Mac에서 연결 코드를 입력한 뒤, 이 PC에서 요청을 허용해주세요.";
                onShowHelp(false); onStateChanged(); onLifecycleTimerEnabled(true); run.Start();
            }
            catch (Exception error)
            {
                bool renewal, compat;
                string guidance = ShareLifecycle.StartFailureGuidance(error, out renewal, out compat);
                if (renewal) CertificateRenewalRequired = true;
                if (compat) CertificateCompatibilityRequired = true;
                FailShareStart(guidance);
            }
        }

        internal void FailShareStart(string guidance)
        {
            if (server != null) { presentation.Clear(server.Identity); server.Dispose(); server = null; }
            onLifecycleTimerEnabled(false); phase = HostViewPhase.Failed; invitationAvailable = false;
            rawStatus = guidance;
            onStateChanged();
        }

        internal void Decide(bool allowed)
        {
            if (server == null || server.UsesEnrollment || !presentation.IsCurrent(server.Identity) || phase != HostViewPhase.Request) return;
            phase = allowed ? HostViewPhase.Preparing : HostViewPhase.Stopping;
            server.RespondToApproval(allowed);
            rawStatus = allowed ? "연결을 허용했어요. Windows 화면과 인코더를 준비하고 있어요." : "연결 요청을 거절했어요. 이번 연결 권한을 종료하고 있어요.";
            onStateChanged();
        }

        internal void StopShare()
        {
            ShareRequested = false;
            CancelPendingRetry();
            UpdateKeepAwake(false);
            if (server != null) { presentation.Clear(server.Identity); server.Stop(); phase = HostViewPhase.Stopping; }
            invitationAvailable = false;
            rawStatus = "화면 공유를 중지했어요. 이번 연결의 입력 해제를 요청했어요.";
            onStateChanged();
        }

        internal void PrepareUpdateExit(AdapterChoice selected, bool allowFiles, string fileRootPath)
        {
            NativePreferences.ClearUpdateResume();
            if (NativePreferences.ShouldRequestUpdateResume(ShareRequested, server != null,
                server != null && server.IsRegisteredSession, server != null && server.HasRegisteredDevices, selected != null))
                NativePreferences.RequestUpdateResume(allowFiles, fileRootPath, selected.Address.ToString());
            StopShare();
        }

        internal void Shutdown()
        {
            closing = true; ShareRequested = false; CancelPendingRetry(); UpdateKeepAwake(false); onLifecycleTimerEnabled(false);
            if (server != null) { presentation.Clear(server.Identity); server.Dispose(); server = null; }
        }
    }
}
