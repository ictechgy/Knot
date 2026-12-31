// SPDX-License-Identifier: GPL-3.0-only
using System;
using System.Diagnostics;
using System.Globalization;
using System.IO;
using System.Reflection;
using System.Security.Cryptography;
using System.Text;
using System.Threading;

namespace Knot.NativePreview
{
    // Fixed shipped runtime set, not an unbounded directory inventory. Keep
    // read/no-write/delete leases through each comparison and recovery launch.
    internal sealed class NativeUpdateInstalledSnapshot
    {
        private static readonly string[] Names = { "Knot-Native-Preview.exe", "KnotNativeMedia.dll", "KnotNativePairing.dll" };
        private readonly string directory;
        private readonly string[] digests;
        private NativeUpdateInstalledSnapshot(string directory, string[] digests) { this.directory = directory; this.digests = digests; }
        private sealed class Leases : IDisposable
        {
            internal readonly FileStream[] Files = new FileStream[Names.Length];
            public void Dispose() { foreach (FileStream file in Files) if (file != null) file.Dispose(); }
        }
        private static Leases Open(string directory)
        {
            var leases = new Leases();
            try {
                for (int i = 0; i < Names.Length; ++i) {
                    string path = Path.Combine(directory, Names[i]); NativeUpdatePaths.Ordinary(path);
                    leases.Files[i] = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.Read);
                    if (leases.Files[i].Length < 1 || leases.Files[i].Length > NativeUpdateManifest.MaximumBytes) throw new InvalidDataException();
                }
                return leases;
            } catch { leases.Dispose(); throw; }
        }
        private static string Hash(FileStream file)
        { using (var hash = SHA256.Create()) { file.Position = 0; return Convert.ToBase64String(hash.ComputeHash(file)); } }
        internal static NativeUpdateInstalledSnapshot Capture(string executable)
        {
            if (!String.Equals(Path.GetFileName(executable), Names[0], StringComparison.OrdinalIgnoreCase)) throw new InvalidDataException();
            string directory = Path.GetDirectoryName(executable); var digests = new string[Names.Length];
            using (var leases = Open(directory)) for (int i = 0; i < Names.Length; ++i) digests[i] = Hash(leases.Files[i]);
            return new NativeUpdateInstalledSnapshot(directory, digests);
        }
        internal IDisposable LockUnchanged()
        {
            Leases leases = null;
            try {
                leases = Open(directory);
                for (int i = 0; i < Names.Length; ++i) if (Hash(leases.Files[i]) != digests[i]) throw new InvalidDataException();
                return leases;
            } catch (Exception error) { if (leases != null) leases.Dispose(); throw new InvalidDataException("Original installed runtime changed or is unavailable.", error); }
        }
    }
    internal static class NativeUpdateRecovery
    {
        internal static bool InstallerStopped(bool started, bool terminal) { return !started || terminal; }
        internal static bool MayReopenOriginal(bool started, bool terminal, bool succeeded, bool unchanged, bool revoked = false)
        { return !revoked && !succeeded && InstallerStopped(started, terminal) && unchanged; }
        // The exact Run recovery branch uses this gate. Cancellation observed
        // during a slow runtime comparison wins before the launch callback.
        internal static bool TryReopenOriginal(bool started, bool terminal, bool succeeded,
            Func<bool> revoked, Func<IDisposable> lockUnchanged, Action relaunch)
        {
            if (!MayReopenOriginal(started, terminal, succeeded, true, revoked())) return false;
            IDisposable lease = lockUnchanged(); if (lease == null) throw new InvalidDataException();
            using (lease) {
                if (!MayReopenOriginal(started, terminal, succeeded, true, revoked())) return false;
                relaunch(); return true;
            }
        }
    }
    internal static class NativeUpdateHandoff
    {
        internal static bool ValidNonce(string nonce)
        { Guid parsed; return nonce != null && nonce.Length == 32 && Guid.TryParseExact(nonce, "N", out parsed) && parsed.ToString("N") == nonce; }
        private static string Signal(string stage, string nonce, string kind)
        { if (!ValidNonce(nonce) || (kind != "ready" && kind != "commit" && kind != "cancel")) throw new InvalidDataException(); return Path.Combine(stage, "handoff-" + nonce + "." + kind); }
        internal static void WriteSignal(string stage, string nonce, string kind)
        {
            if (kind == "cancel" && HasSignal(stage, nonce, kind)) return;
            string target = Signal(stage, nonce, kind), temporary = target + "." + Guid.NewGuid().ToString("N") + ".writing";
            try {
                byte[] bytes = Encoding.ASCII.GetBytes(nonce);
                using (var output = new FileStream(temporary, FileMode.CreateNew, FileAccess.Write, FileShare.None)) {
                    output.Write(bytes, 0, bytes.Length); output.Flush(true);
                }
                // A reader sees absent or the complete receipt, never a newly
                // created zero/partial-length record while another thread writes.
                File.Move(temporary, target);
            } catch (IOException) {
                if (kind != "cancel" || !HasSignal(stage, nonce, kind)) throw;
            } finally { if (File.Exists(temporary)) File.Delete(temporary); }
        }
        internal static bool HasSignal(string stage, string nonce, string kind)
        {
            string path = Signal(stage, nonce, kind); if (!File.Exists(path)) return false; NativeUpdatePaths.Ordinary(path);
            using (var input = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.Read)) {
                if (input.Length != 32) throw new InvalidDataException();
                byte[] bytes = new byte[32]; int offset = 0, count;
                while (offset < bytes.Length && (count = input.Read(bytes, offset, bytes.Length - offset)) > 0) offset += count;
                return offset == bytes.Length && Encoding.ASCII.GetString(bytes) == nonce;
            }
        }
        internal static bool MayInstall(string stage, string nonce)
        { return HasSignal(stage, nonce, "commit") && !HasSignal(stage, nonce, "cancel"); }
        // Called before WinForms/capture initialization. No v1 helper is accepted:
        // the parent and child must both implement explicit commit/revocation.
        internal static bool TryRun(string[] a)
        {
            if (a == null || a.Length == 0 || a[0] != "--knot-native-update-v2") return false;
            try { Run(a); Environment.ExitCode = 0; } catch (Exception) { Environment.ExitCode = 1; }
            return true;
        }
        private static void Relaunch(string executable)
        {
            NativeUpdatePaths.Ordinary(executable);
            if (AssemblyName.GetAssemblyName(executable).Name != Assembly.GetExecutingAssembly().GetName().Name) throw new InvalidDataException();
            using (var process = Process.Start(new ProcessStartInfo(executable, "--knot-native-update-resume") { UseShellExecute = false, WorkingDirectory = Path.GetDirectoryName(executable) }))
            { if (process == null) throw new IOException(); }
        }
        private static void Run(string[] a)
        {
            int pid; long start;
            if (a.Length != 6 || !Int32.TryParse(a[1], NumberStyles.None, CultureInfo.InvariantCulture, out pid) || pid < 1 ||
                !Int64.TryParse(a[2], NumberStyles.None, CultureInfo.InvariantCulture, out start) || !ValidNonce(a[5])) throw new InvalidDataException();
            string executable = Path.GetFullPath(a[3]), stage = Path.GetFullPath(a[4]), nonce = a[5]; NativeUpdatePaths.ValidateStage(stage); NativeUpdatePaths.Ordinary(executable);
            string allowed = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "Programs", "Knot Native Preview", "Knot-Native-Preview.exe");
            if (!String.Equals(executable, allowed, StringComparison.OrdinalIgnoreCase)) throw new InvalidDataException();
            NativeUpdateConfiguration c = NativeUpdateConfiguration.Load();
            NativeUpdateManifest m = NativeUpdateManifest.Verify(File.ReadAllBytes(Path.Combine(stage, "manifest.feed")), c, "windows-x64", NativeUpdateManifest.Now);
            string package = Path.Combine(stage, "payload.exe"); m.VerifyFile(package);
            NativeUpdateInstalledSnapshot originalRuntime = NativeUpdateInstalledSnapshot.Capture(executable);
            using (var original = Process.GetProcessById(pid))
            {
                if (original.StartTime.ToUniversalTime().Ticks != start || !String.Equals(original.MainModule.FileName, executable, StringComparison.OrdinalIgnoreCase)) throw new InvalidDataException();
                WriteSignal(stage, nonce, "ready");
                long deadline = Stopwatch.GetTimestamp() + 180L * Stopwatch.Frequency;
                while (!HasSignal(stage, nonce, "commit")) {
                    if (HasSignal(stage, nonce, "cancel") || original.HasExited || Stopwatch.GetTimestamp() >= deadline) throw new IOException();
                    Thread.Sleep(25);
                }
                if (HasSignal(stage, nonce, "cancel") || !original.WaitForExit(180000)) throw new IOException();
            }
            bool installerStarted = false, installerTerminal = false, succeeded = false;
            try {
                if (!MayInstall(stage, nonce)) throw new IOException();
                using (var locked = new FileStream(package, FileMode.Open, FileAccess.Read, FileShare.Read))
                {
                    m.VerifyFile(package);
                    if (!MayInstall(stage, nonce)) throw new IOException();
                    string args = "/VERYSILENT /SUPPRESSMSGBOXES /NORESTART /CLOSEAPPLICATIONS /NORESTARTAPPLICATIONS /KNOTNATIVEUPDATE=1 /DIR=" + NativeUpdatePaths.Quote(Path.GetDirectoryName(executable));
                    using (var installer = Process.Start(new ProcessStartInfo(package, args) { UseShellExecute = false, WorkingDirectory = stage }))
                    {
                        if (installer == null) throw new IOException(); installerStarted = true;
                        installerTerminal = installer.WaitForExit(300000);
                        if (!installerTerminal || installer.ExitCode != 0) throw new IOException();
                        succeeded = true;
                    }
                }
                Relaunch(executable);
                try { File.Delete(package); File.Delete(Path.Combine(stage, "manifest.feed")); } catch (Exception) { }
            } catch {
                // A timed-out installer can still be changing files. Never open
                // the app then. On a terminal failure, only reopen the byte-identical
                // original executable and shipped runtime DLLs; do not assume installer rollback succeeded.
                if (!succeeded && NativeUpdateRecovery.InstallerStopped(installerStarted, installerTerminal)) {
                    try {
                        NativeUpdateRecovery.TryReopenOriginal(installerStarted, installerTerminal, succeeded,
                            delegate { return HasSignal(stage, nonce, "cancel"); },
                            delegate { return originalRuntime.LockUnchanged(); }, delegate { Relaunch(executable); });
                    } catch (Exception) { }
                    try { File.Delete(package); File.Delete(Path.Combine(stage, "manifest.feed")); } catch (Exception) { }
                }
                throw;
            }
        }
    }
}
