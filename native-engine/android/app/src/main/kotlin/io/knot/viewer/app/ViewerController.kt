// SPDX-License-Identifier: GPL-3.0-only
package io.knot.viewer.app

import android.app.Application
import android.content.Context
import android.net.ConnectivityManager
import android.net.Network
import android.net.NetworkCapabilities
import android.net.wifi.WifiManager
import android.os.Build
import android.provider.Settings
import androidx.lifecycle.AndroidViewModel
import io.knot.viewer.core.AndroidViewerSession
import io.knot.viewer.core.CancelScope
import io.knot.viewer.core.EnrollmentCandidate
import io.knot.viewer.core.EnrollmentClient
import io.knot.viewer.core.EnrollmentException
import io.knot.viewer.core.Invitation
import io.knot.viewer.core.NetworkPath
import io.knot.viewer.core.ViewerEnvironment
import io.knot.viewer.core.ViewerSnapshot
import io.knot.viewer.media.EncryptedHostStore
import io.knot.viewer.media.MediaCodecVideoDecoder
import io.knot.viewer.pairing.NativePairingSession
import java.util.concurrent.Executors
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow

/** What a search for nearby computers found. [hasFailed] tells "nobody" from "could not look". */
data class NearbyHosts(val hosts: List<EnrollmentCandidate> = emptyList(), val isSearching: Boolean = false, val hasLooked: Boolean = false, val hasFailed: Boolean = false)

/** Owns the one session for as long as the app's task lives, and everything of Android it needs. */
class ViewerController(application: Application) : AndroidViewModel(application) {
    val decoder = MediaCodecVideoDecoder()
    val session = AndroidViewerSession(viewerName(application), ViewerEnvironment(EncryptedHostStore(application), decoder, NativePairingSession))

    private val latest = MutableStateFlow(session.snapshot)
    val snapshot: StateFlow<ViewerSnapshot> = latest.asStateFlow()
    private val found = MutableStateFlow(NearbyHosts())
    val nearby: StateFlow<NearbyHosts> = found.asStateFlow()

    /** The store's file and the keystore stay off the main thread. */
    private val work = Executors.newSingleThreadExecutor()
    private var search: CancelScope? = null
    private val connectivity = application.getSystemService(ConnectivityManager::class.java)
    private val network = object : ConnectivityManager.NetworkCallback() {
        override fun onCapabilitiesChanged(network: Network, capabilities: NetworkCapabilities) = session.networkChanged(path(capabilities))
        override fun onLost(network: Network) = session.networkChanged(NetworkPath(isUsable = false))
    }

    init {
        session.onChange = { latest.value = it }
        connectivity.registerDefaultNetworkCallback(network)
        work.execute(session::loadSavedHosts)
    }

    fun forget(id: String) = work.execute { session.forget(id) }

    /** Looks for about three seconds. A second call while it looks changes nothing. */
    fun findNearby() {
        if (search?.isClosed == false) return
        val scope = CancelScope().also { search = it }
        found.value = found.value.copy(isSearching = true)
        Thread({
            val lock = getApplication<Application>().getSystemService(WifiManager::class.java).createMulticastLock("knot-discovery")
            lock.acquire()
            val hosts = try { EnrollmentClient(NativePairingSession, scope).discover() } catch (_: EnrollmentException) { null } finally { lock.release() }
            if (!scope.isClosed) found.value = NearbyHosts(hosts.orEmpty(), hasLooked = true, hasFailed = hosts == null)
            scope.close()
        }, "knot-discovery").start()
    }
    fun stopFinding() { search?.close(); search = null; found.value = NearbyHosts() }

    override fun onCleared() {
        stopFinding()
        connectivity.unregisterNetworkCallback(network)
        session.onChange = null
        session.disconnect()
        decoder.release()
        work.shutdown()
    }

    private fun path(capabilities: NetworkCapabilities): NetworkPath {
        val isMetered = !capabilities.hasCapability(NetworkCapabilities.NET_CAPABILITY_NOT_METERED)
        val savesData = connectivity.restrictBackgroundStatus == ConnectivityManager.RESTRICT_BACKGROUND_STATUS_ENABLED
        return NetworkPath(usesCellular = capabilities.hasTransport(NetworkCapabilities.TRANSPORT_CELLULAR), isMetered = isMetered, isConstrained = isMetered && savesData)
    }

    private companion object {
        /** The name the person gave this device, which the host shows when it asks for permission. */
        fun viewerName(context: Context): String =
            listOf(Settings.Global.getString(context.contentResolver, Settings.Global.DEVICE_NAME), Build.MODEL)
                .firstOrNull { it != null && Invitation.isValidLabel(it) } ?: "Android"
    }
}
