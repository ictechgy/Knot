// SPDX-License-Identifier: GPL-3.0-only
package io.knot.viewer.app

import android.os.Bundle
import androidx.activity.ComponentActivity
import androidx.activity.compose.setContent
import androidx.activity.enableEdgeToEdge
import androidx.activity.viewModels
import androidx.compose.runtime.getValue
import androidx.lifecycle.compose.collectAsStateWithLifecycle

class MainActivity : ComponentActivity() {
    private val controller: ViewerController by viewModels()

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        enableEdgeToEdge()
        setContent {
            val snapshot by controller.snapshot.collectAsStateWithLifecycle()
            SessionLifecycle(controller.session)
            KnotTheme {
                if (snapshot.phase.isBusy) StreamScreen(controller, snapshot) else HostGalleryScreen(controller, snapshot)
            }
        }
    }
}
