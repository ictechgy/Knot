// SPDX-License-Identifier: GPL-3.0-only
package io.knot.viewer.app

import android.annotation.SuppressLint
import android.content.Context
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.Paint
import android.graphics.Path
import android.os.SystemClock
import android.text.InputType
import android.view.InputDevice
import android.view.KeyEvent
import android.view.MotionEvent
import android.view.PointerIcon
import android.view.SurfaceHolder
import android.view.SurfaceView
import android.view.View
import android.view.ViewGroup
import android.view.inputmethod.BaseInputConnection
import android.view.inputmethod.EditorInfo
import android.view.inputmethod.InputConnection
import android.view.inputmethod.InputMethodManager
import androidx.core.view.ViewCompat
import androidx.core.view.WindowInsetsCompat
import io.knot.viewer.core.AndroidKeyMap
import io.knot.viewer.core.AndroidViewerSession
import io.knot.viewer.core.HostOs
import io.knot.viewer.core.PointerAction
import io.knot.viewer.core.TouchFrame
import io.knot.viewer.core.TouchMode
import io.knot.viewer.core.ViewerPhase
import io.knot.viewer.core.ViewerSnapshot
import io.knot.viewer.core.ViewportRect
import io.knot.viewer.media.MediaCodecVideoDecoder
import kotlin.math.roundToInt

/** The host's screen, letterboxed, and every way to touch it: fingers, a mouse, a keyboard and what an IME commits. */
@SuppressLint("ViewConstructor")
class HostCanvas(context: Context, private val session: AndroidViewerSession, private val decoder: MediaCodecVideoDecoder) :
    ViewGroup(context), SurfaceHolder.Callback {
    private val picture = SurfaceView(context).apply { holder.addCallback(this@HostCanvas) }
    private val cursor = CursorView(context)
    private val density = resources.displayMetrics.density.toDouble()
    private var snapshot = ViewerSnapshot()
    /** In density-independent points, like the slop of the gestures. */
    private var viewport: ViewportRect? = null
    /** The first touch after a pause only resumes input. The host never sees it. */
    private var swallowsGesture = false
    private val tick = Runnable { session.input.tick(SystemClock.uptimeMillis()); settle() }

    /** The syllable an IME is still building. The host gets it once it is whole. */
    var onComposing: (String) -> Unit = {}

    init {
        setBackgroundColor(Color.BLACK)
        isFocusable = true; isFocusableInTouchMode = true
        defaultFocusHighlightEnabled = false
        keepScreenOn = true // Watching a screen is not idling.
        contentDescription = "호스트 화면"
        addView(picture); addView(cursor)
    }

    fun show(next: ViewerSnapshot) {
        val isResized = next.videoWidth != snapshot.videoWidth || next.videoHeight != snapshot.videoHeight
        snapshot = next
        // A Mac host draws its own pointer into the picture, and one is enough.
        pointerIcon = if (next.hostOs == HostOs.MACOS) PointerIcon.getSystemIcon(context, PointerIcon.TYPE_NULL) else null
        if (isResized) requestLayout()
        settle()
    }
    fun setMode(mode: TouchMode) { session.input.mode = mode; settle() }

    fun toggleKeyboard() {
        val keyboard = context.getSystemService(InputMethodManager::class.java)
        if (ViewCompat.getRootWindowInsets(this)?.isVisible(WindowInsetsCompat.Type.ime()) == true) {
            keyboard.hideSoftInputFromWindow(windowToken, 0)
        } else {
            requestFocus()
            keyboard.showSoftInput(this, 0)
        }
    }

    override fun onLayout(changed: Boolean, left: Int, top: Int, right: Int, bottom: Int) {
        val area = ViewportRect.of((right - left) / density, (bottom - top) / density, snapshot.videoWidth.toDouble(), snapshot.videoHeight.toDouble())
        viewport = area
        if (area != null) {
            val x = (area.x * density).roundToInt(); val y = (area.y * density).roundToInt()
            val width = (area.width * density).roundToInt(); val height = (area.height * density).roundToInt()
            picture.measure(exactly(width), exactly(height))
            picture.layout(x, y, x + width, y + height)
        }
        cursor.layout(0, 0, cursor.extent, cursor.extent)
        settle()
    }
    private fun exactly(size: Int) = MeasureSpec.makeMeasureSpec(size, MeasureSpec.EXACTLY)

    override fun onAttachedToWindow() { super.onAttachedToWindow(); requestFocus() }
    override fun onDetachedFromWindow() {
        removeCallbacks(tick)
        session.input.releaseAll()
        decoder.detach()
        super.onDetachedFromWindow()
    }
    /** The notification shade, a dialog or another window in front: nothing may stay pressed. */
    override fun onWindowFocusChanged(hasWindowFocus: Boolean) {
        super.onWindowFocusChanged(hasWindowFocus)
        if (!hasWindowFocus) session.input.releaseAll()
        settle()
    }

    override fun surfaceCreated(holder: SurfaceHolder) = decoder.attach(holder.surface)
    override fun surfaceChanged(holder: SurfaceHolder, format: Int, width: Int, height: Int) = Unit
    override fun surfaceDestroyed(holder: SurfaceHolder) = decoder.detach()

    /** Places the pointer, and comes back when a long press or a tap is due without any finger moving. */
    private fun settle() {
        removeCallbacks(tick)
        session.input.nextDeadline?.let { postDelayed(tick, maxOf(0, it - SystemClock.uptimeMillis())) }
        val area = viewport
        val isShown = area != null && session.input.mode == TouchMode.TRACKPAD && snapshot.hostOs != HostOs.MACOS && snapshot.phase == ViewerPhase.STREAMING
        cursor.visibility = if (isShown) View.VISIBLE else View.GONE
        if (area != null) area.viewPoint(session.input.cursor).let { (x, y) ->
            cursor.translationX = (x * density).toFloat(); cursor.translationY = (y * density).toFloat()
        }
    }

    // Fingers and mouse

    override fun onInterceptTouchEvent(event: MotionEvent): Boolean = true

    @SuppressLint("ClickableViewAccessibility")
    override fun onTouchEvent(event: MotionEvent): Boolean {
        val area = viewport ?: return true
        if (event.actionMasked == MotionEvent.ACTION_DOWN) {
            requestFocus()
            swallowsGesture = snapshot.isInputPaused
            if (swallowsGesture) session.recoverInput()
        }
        if (swallowsGesture) return true
        if (event.getToolType(0) == MotionEvent.TOOL_TYPE_MOUSE) mouse(event, area) else fingers(event, area)
        settle()
        return true
    }

    private fun fingers(event: MotionEvent, area: ViewportRect) {
        val action = event.actionMasked
        if (action == MotionEvent.ACTION_CANCEL) session.input.cancelTouch()
        val isLifting = action == MotionEvent.ACTION_UP || action == MotionEvent.ACTION_POINTER_UP
        val down = when {
            action == MotionEvent.ACTION_CANCEL -> emptyList()
            isLifting -> (0 until event.pointerCount).filter { it != event.actionIndex }
            else -> (0 until event.pointerCount).toList()
        }
        val places = down.ifEmpty { listOf(event.actionIndex) }
        session.input.touch(TouchFrame(down.size, places.sumOf { event.getX(it) / density } / places.size,
            places.sumOf { event.getY(it) / density } / places.size, event.eventTime), area)
    }

    private fun mouse(event: MotionEvent, area: ViewportRect) {
        val x = event.x / density; val y = event.y / density
        when (event.actionMasked) {
            MotionEvent.ACTION_DOWN -> session.input.mouseDown(when {
                event.isButtonPressed(MotionEvent.BUTTON_SECONDARY) -> PointerAction.RIGHT_DOWN
                event.isButtonPressed(MotionEvent.BUTTON_TERTIARY) -> PointerAction.MIDDLE_DOWN
                else -> PointerAction.LEFT_DOWN
            }, x, y, area)
            MotionEvent.ACTION_MOVE -> session.input.mouseMove(x, y, area)
            MotionEvent.ACTION_UP -> { session.input.mouseMove(x, y, area); session.input.mouseUp() }
            MotionEvent.ACTION_CANCEL -> session.input.cancelTouch()
        }
    }

    override fun onGenericMotionEvent(event: MotionEvent): Boolean {
        val area = viewport
        if (area == null || !event.isFromSource(InputDevice.SOURCE_CLASS_POINTER)) return super.onGenericMotionEvent(event)
        when (event.actionMasked) {
            MotionEvent.ACTION_HOVER_MOVE -> session.input.mouseMove(event.x / density, event.y / density, area)
            MotionEvent.ACTION_SCROLL -> session.input.wheel(
                -event.getAxisValue(MotionEvent.AXIS_HSCROLL) * POINTS_PER_NOTCH, event.getAxisValue(MotionEvent.AXIS_VSCROLL) * POINTS_PER_NOTCH)
            else -> return super.onGenericMotionEvent(event)
        }
        return true
    }

    // Keyboards

    /** A real keyboard goes to the host as it is, before an IME on this device can compose with it. */
    override fun dispatchKeyEventPreIme(event: KeyEvent): Boolean {
        val isHardware = event.flags and KeyEvent.FLAG_SOFT_KEYBOARD == 0 && event.device?.isVirtual == false
        return (isHardware && key(event)) || super.dispatchKeyEventPreIme(event)
    }
    /** What a soft keyboard sends as keys, such as its backspace. */
    override fun dispatchKeyEvent(event: KeyEvent): Boolean = key(event) || super.dispatchKeyEvent(event)

    /** False for the device's own keys, such as Back and the volume. */
    private fun key(event: KeyEvent): Boolean = when (event.action) {
        KeyEvent.ACTION_DOWN -> session.input.keyDown(event.keyCode)
        KeyEvent.ACTION_UP -> session.input.keyUp(event.keyCode) || AndroidKeyMap.scanCode(event.keyCode) != null
        else -> false
    }

    override fun onCheckIsTextEditor(): Boolean = true
    override fun onCreateInputConnection(info: EditorInfo): InputConnection {
        info.inputType = InputType.TYPE_CLASS_TEXT or InputType.TYPE_TEXT_FLAG_NO_SUGGESTIONS
        info.imeOptions = EditorInfo.IME_ACTION_NONE or EditorInfo.IME_FLAG_NO_EXTRACT_UI or EditorInfo.IME_FLAG_NO_FULLSCREEN
        return Committer()
    }

    /** Keeps no text of its own: the host has the document. */
    private inner class Committer : BaseInputConnection(this, true) {
        private var composing = ""

        override fun setComposingText(text: CharSequence, newCursorPosition: Int): Boolean { compose(text.toString()); return true }
        override fun finishComposingText(): Boolean { val rest = composing; compose(""); if (rest.isNotEmpty()) session.input.text(rest); return true }
        override fun commitText(text: CharSequence, newCursorPosition: Int): Boolean { compose(""); session.input.text(text.toString()); return true }
        override fun performEditorAction(actionCode: Int): Boolean { finishComposingText(); session.input.text("\n"); return true }
        override fun deleteSurroundingText(beforeLength: Int, afterLength: Int): Boolean {
            repeat(beforeLength.coerceIn(0, MAXIMUM_BACKSPACES)) { session.input.backspace() }
            return true
        }
        private fun compose(text: String) { composing = text; onComposing(text) }
    }

    private class CursorView(context: Context) : View(context) {
        private val unit = resources.displayMetrics.density
        val extent = (22 * unit).roundToInt()
        private val arrow = Path().apply {
            moveTo(0f, 0f)
            for ((x, y) in listOf(0 to 17, 4 to 13, 7 to 20, 10 to 19, 7 to 12, 12 to 12)) lineTo(x * unit, y * unit)
            close()
        }
        private val fill = Paint(Paint.ANTI_ALIAS_FLAG).apply { color = Color.WHITE }
        private val line = Paint(Paint.ANTI_ALIAS_FLAG).apply { color = Color.BLACK; style = Paint.Style.STROKE; strokeWidth = unit }
        override fun onDraw(canvas: Canvas) { canvas.drawPath(arrow, fill); canvas.drawPath(arrow, line) }
    }

    private companion object {
        /** Ten points are the 120 ticks of one notch. */
        const val POINTS_PER_NOTCH = 10.0
        const val MAXIMUM_BACKSPACES = 64
    }
}
