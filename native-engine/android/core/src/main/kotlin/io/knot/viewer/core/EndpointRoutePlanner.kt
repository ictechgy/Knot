// SPDX-License-Identifier: GPL-3.0-only
package io.knot.viewer.core

/**
 * Bounded private/Tailscale IPv4 routes of a pinned host, as in `EndpointCapabilities.swift`.
 * Never accepts public addresses, host names or unbounded lists.
 */
object EndpointRoutePlanner {
    const val MAXIMUM_ADDRESSES = 4

    /** Without duplicates and starting with [primary]. Fails on any address that is not private. */
    fun normalize(primary: String, recent: List<String>): List<String> {
        val all = listOf(primary) + recent
        demand(all.all(Invitation::isPrivateIpv4), NativeFailure.MALFORMED)
        return all.distinct().take(MAXIMUM_ADDRESSES)
    }

    /** Puts the route that just authenticated first and keeps up to three earlier ones. */
    fun recordAuthenticated(newPrimary: String, existing: List<String>): List<String> = normalize(newPrimary, existing)

    /** What to try, in order. An address that is not private is left out instead of tried. */
    fun probeCandidates(primary: String, recent: List<String>, memoryOverride: String? = null): List<String> =
        (listOfNotNull(memoryOverride, primary) + recent).filter(Invitation::isPrivateIpv4).distinct().take(MAXIMUM_ADDRESSES)
}
