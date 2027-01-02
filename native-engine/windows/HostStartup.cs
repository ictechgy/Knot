// SPDX-License-Identifier: GPL-3.0-only
using System;
using System.Diagnostics;
using System.IO;

namespace Knot.NativePreview
{
    /// <summary>UI-less steps around the host window: single ownership and opening the shared folder.</summary>
    internal static class HostStartup
    {
        // One owner presents/manages this user's shared host and trust store.
        // This lease does not open the store and never terminates another app.
        internal static IDisposable AcquireOwner(out string refusal)
        { return AcquireOwner(delegate { return PersistentCertificateLease.TryAcquireHostOwner(NativeTrustedDevices.DirectoryPath); }, out refusal); }

        internal static IDisposable AcquireOwner(Func<IDisposable> acquire, out string refusal)
        {
            refusal = null;
            try
            {
                IDisposable owner = acquire();
                if (owner == null) refusal = "Knot이 이미 실행 중이에요. 열려 있는 Knot에서 연결과 등록 기기를 관리해주세요.";
                return owner;
            }
            catch (System.Security.Cryptography.CryptographicException)
            { refusal = "Knot 실행 권한을 확인하지 못했어요. 실행 중인 Knot을 확인하고 다시 시도해주세요."; }
            catch (UnauthorizedAccessException)
            { refusal = "Knot 실행 권한에 접근하지 못했어요. Windows 사용자 계정과 실행 중인 Knot을 확인해주세요."; }
            return null;
        }

        internal static void OpenSharedFolder(string path)
        {
            string explorer = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.Windows), "explorer.exe");
            Process.Start(new ProcessStartInfo { FileName = explorer, Arguments = "\"" + path + "\"", UseShellExecute = false });
        }
    }
}
