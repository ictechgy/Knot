// SPDX-License-Identifier: GPL-3.0-only
using System;

namespace Knot.NativePreview
{
    /// <summary>
    /// The owner's current sharing choices. Each one is read when a run starts,
    /// so an automatic resume uses what is selected then, not at the first start.
    /// </summary>
    internal sealed class HostShareChoices
    {
        internal readonly string AdvertisedName;
        internal Func<AdapterChoice> Adapter { get; set; }
        internal Func<MediaQualityProfile> Quality { get; set; }
        internal Func<bool> LegacyMode { get; set; }
        internal Func<bool> AllowFiles { get; set; }
        internal Func<string> FileRootPath { get; set; }
        // Reloads the adapters and reselects the preferred one; false when none is left.
        internal Func<bool> RefreshAdapter { get; set; }
        // Receives whether the owner started this run; an automatic run clears audio consent.
        internal Func<bool, bool> PrepareAudio { get; set; }
        internal HostShareChoices(string advertisedName) { AdvertisedName = advertisedName; }
    }
}
