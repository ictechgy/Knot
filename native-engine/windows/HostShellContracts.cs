// SPDX-License-Identifier: GPL-3.0-only
using System;

namespace Knot.NativePreview
{
    // What the host core needs from the Windows shell, in plain C#. The core
    // compiles without WinForms; ClipboardBridge, SecretClipboard and
    // WindowsDragBridge implement these and Program passes them in.
    internal interface IHostShellAdapters
    {
        // A null text source means the signed-in user's own clipboard.
        IHostClipboardSession OpenClipboard(Action<byte> shortcut, Func<bool> authorized, IClipboardText text);
        // Blocks until the drag is captured and always disposes the lease.
        string[] CaptureExplorerDrag(IExplorerDragInputLease lease, Func<bool> active);
        // Called only by the explicit Copy action. Never reads the clipboard.
        void CopyInvitation(string invitation);
    }

    // One sharing session's explicit text clipboard: at most one gesture and one
    // unread response at a time.
    internal interface IHostClipboardSession : IDisposable
    {
        void Handle(byte[] payload);
        bool TryTake(out byte[] result);
        void Cancel();
    }

    internal interface IClipboardText
    {
        uint Sequence { get; }
        string ReadText();
        void WriteText(string text);
    }

    // The input session creates this lease only for its ordered, single-use nonce.
    // IsActive remains true after ReleaseLeft until the handoff is disposed/revoked.
    internal interface IExplorerDragInputLease : IDisposable
    {
        int X { get; }
        int Y { get; }
        bool IsActive { get; }
        bool Nudge();
        bool ReleaseLeft();
        // Cancel the source OLE operation with an owned Escape down/up before
        // releasing the owned button. Also required when window creation fails.
        bool CancelDrag();
    }
}
