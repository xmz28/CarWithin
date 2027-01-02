package com.example.carwithin

import androidx.compose.animation.core.animate
import androidx.compose.animation.core.spring
import androidx.compose.foundation.OverscrollEffect
import androidx.compose.foundation.ScrollState
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.rememberOverscrollEffect
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.SideEffect
import androidx.compose.runtime.Stable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableFloatStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Rect
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.input.nestedscroll.NestedScrollSource
import androidx.compose.ui.layout.onGloballyPositioned
import androidx.compose.ui.layout.positionInRoot
import androidx.compose.ui.node.DelegatableNode
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.Velocity
import androidx.compose.ui.unit.dp
import kotlin.math.E
import kotlin.math.abs
import kotlin.math.exp
import kotlin.math.roundToInt
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Job
import kotlinx.coroutines.launch

enum class PreviewSlotKind { Home, Fullscreen }

/**
 * Geometry of the placeholder that currently hosts the live preview. The single [PreviewView] is
 * owned at the Activity root so its Surface (and the MediaCodec attached to it) survives navigation
 * between the home preview card, fullscreen and PiP.
 */
data class PreviewSlot(
    val token: Any,
    val kind: PreviewSlotKind,
    val bounds: Rect,
    val radius: Dp,
    val border: Color?,
    val active: Boolean,
    val present: Boolean,
    val viewport: Rect?,
)

@Stable
class PreviewHostState {
    var slot by mutableStateOf<PreviewSlot?>(null)
        private set
    var rootOrigin by mutableStateOf(Offset.Zero)
        private set
    var homeViewport by mutableStateOf<Rect?>(null)
        private set
    /**
     * Scroll state of the page scroll container currently hosting the home preview. The root
     * preview overlay reads its live offset during placement so it moves in the same frame as
     * the scrolled content instead of chasing a layout callback a frame later.
     */
    var homeScroll by mutableStateOf<ScrollState?>(null)
        private set
    /**
     * Raw overscroll distance (px) of the home scroll container while the user stretches past an
     * edge, mirroring [android.widget.EdgeEffect] `getDistance()` scaled to pixels. The Android
     * 12+ stretch is applied as a draw-time RenderNode transform, so it is invisible to layout
     * callbacks and [ScrollState]; the root preview overlay maps this through
     * [stretchDisplacement] to follow the stretched content.
     */
    var homeOverscroll by mutableFloatStateOf(0f)
        private set

    fun register(slot: PreviewSlot) {
        this.slot = if (slot.kind == PreviewSlotKind.Home) {
            slot.copy(viewport = homeViewport)
        } else {
            slot
        }
    }

    /** Placeholder still composed but should not sit above content (e.g. while waiting for a frame). */
    fun detach(token: Any) {
        val current = slot ?: return
        if (current.token !== token) return
        slot = current.copy(active = false, present = false)
    }

    fun updateRootOrigin(origin: Offset) {
        if (rootOrigin != origin) rootOrigin = origin
    }

    fun updateHomeViewport(rect: Rect?) {
        homeViewport = rect
        val current = slot ?: return
        if (current.kind == PreviewSlotKind.Home) slot = current.copy(viewport = rect)
    }

    fun registerHomeScroll(scroll: ScrollState) {
        if (homeScroll !== scroll) homeScroll = scroll
    }

    fun clearHomeScroll(scroll: ScrollState) {
        if (homeScroll === scroll) {
            homeScroll = null
            homeOverscroll = 0f
        }
    }

    internal fun updateHomeOverscroll(value: Float) {
        if (homeOverscroll != value) homeOverscroll = value
    }
}

/** Placeholder that reserves the on-screen area for the shared preview and reports its geometry. */
@Composable
fun PreviewSlotBox(
    host: PreviewHostState,
    kind: PreviewSlotKind,
    active: Boolean,
    radius: Dp,
    border: Color?,
    modifier: Modifier = Modifier,
    scrollState: ScrollState? = null,
) {
    val token = remember { Any() }
    var bounds by remember { mutableStateOf<Rect?>(null) }

    DisposableEffect(token) {
        onDispose { host.detach(token) }
    }
    if (scrollState != null) {
        DisposableEffect(scrollState) {
            host.registerHomeScroll(scrollState)
            onDispose { host.clearHomeScroll(scrollState) }
        }
    }
    Box(
        modifier.onGloballyPositioned { coordinates ->
            val topLeft = coordinates.positionInRoot()
            // Store the bounds in the scroll content's own coordinate space (as if scroll = 0).
            // The host subtracts ScrollState.value while placing the overlay, so the preview
            // follows scrolling in the same layout frame and the stored bounds stay stable
            // during a scroll (no per-frame state writes).
            val scroll = scrollState?.value ?: 0
            val top = (topLeft.y + scroll).roundToInt().toFloat()
            val next = Rect(
                topLeft.x,
                top,
                topLeft.x + coordinates.size.width,
                top + coordinates.size.height,
            )
            if (next != bounds) bounds = next
        },
    )
    val currentBounds = bounds
    SideEffect {
        val rect = currentBounds ?: return@SideEffect
        host.register(
            PreviewSlot(
                token = token,
                kind = kind,
                bounds = rect,
                radius = radius,
                border = border,
                active = active,
                present = true,
                viewport = null,
            ),
        )
    }
}

internal const val PREVIEW_OFFSCREEN_OFFSET = -10_000
internal val PreviewDefaultRadius = 0.dp

internal data class PreviewProgress(val session: Any, val received: Long, val rendered: Long)

/** Only recover a visible, starved preview. Leave the transport and instrument decoder alone. */
internal class PreviewStallGuard {
    private var previous: PreviewProgress? = null
    private var stalled = 0
    private var retried = false

    fun sample(next: PreviewProgress?): Boolean {
        val last = previous
        previous = next
        if (next == null || last == null || last.session !== next.session || next.rendered != last.rendered) {
            retried = false
            stalled = 0
            return false
        }
        if (next.received <= last.received || retried) {
            stalled = 0
            return false
        }
        if (++stalled < 3) return false
        retried = true
        return true
    }
}

// EdgeEffect (Android 12+) stretch spring constants, mirrored for the settle animation:
// NATURAL_FREQUENCY = 24.657 Hz, DAMPING_RATIO = 0.98. Compose stiffness is omega squared,
// with omega = 2 * PI * frequency.
private const val StretchSpringStiffness = 23_998f
private const val StretchSpringDampingRatio = 0.98f

// EdgeEffect dampStretchVector constants: LINEAR_STRETCH_INTENSITY = EXP_STRETCH_INTENSITY = 0.016,
// SCROLL_DIST_AFFECTED_BY_EXP_STRETCH = 0.33 with an exp falloff scaled by E / 0.33.
private const val StretchIntensity = 0.016f
private const val StretchExpScalar = E.toFloat() / 0.33f

/**
 * Visible displacement (px) of content stretched by the platform overscroll effect, given the raw
 * overscroll distance and the scroll container size. Mirrors the Android 12+ [android.widget.EdgeEffect]
 * stretch model, where the raw pull distance accumulates linearly but the visible deformation is
 * damped. The root preview overlay applies the same mapping so its movement matches the stretched
 * content, even though the stretch itself is a draw-time transform the overlay cannot observe.
 */
internal fun stretchDisplacement(overscrollPx: Float, containerSizePx: Float): Float {
    if (containerSizePx <= 0f || overscrollPx == 0f) return 0f
    val overscroll = (overscrollPx / containerSizePx).coerceIn(-1f, 1f)
    val amount = abs(overscroll)
    val linear = StretchIntensity * amount
    val exponential = StretchIntensity * (1f - exp(-amount * StretchExpScalar))
    val sign = if (overscroll > 0f) 1f else -1f
    return sign * (linear + exponential) * containerSizePx
}

/**
 * Returns an [OverscrollEffect] that delegates to the platform effect (so the visible stretch is
 * unchanged) while tracking the raw overscroll distance into [PreviewHostState.homeOverscroll], so
 * the root preview overlay can follow the Android 12+ stretch. Returns `null` when overscroll is
 * disabled via the composition locals, in which case there is nothing to track.
 */
@Composable
internal fun rememberPreviewTrackingOverscrollEffect(host: PreviewHostState): OverscrollEffect? {
    val scope = rememberCoroutineScope()
    val platform = rememberOverscrollEffect() ?: return null
    return remember(platform, host) { TrackingOverscrollEffect(platform, host, scope) }
}

/**
 * Delegates all events and rendering to the platform [OverscrollEffect] and mirrors its stretch
 * state for the preview overlay:
 *
 * - Drag: [androidx.compose.foundation.AndroidEdgeEffectOverscrollEffect] consumes delta before the
 *   scroll to relax an existing stretch, and pulls the leftover after an (un)successful scroll into
 *   the effect for user input only. Both amounts are captured from the delegated call and applied
 *   to the tracked distance, which therefore always matches [android.widget.EdgeEffect]
 *   `getDistance()`.
 * - Release: the platform stretch recedes on its own internal spring; the same spring constants
 *   are replayed here for the tracked distance.
 */
private class TrackingOverscrollEffect(
    private val inner: OverscrollEffect,
    private val state: PreviewHostState,
    private val scope: CoroutineScope,
) : OverscrollEffect {
    private var settleJob: Job? = null

    override fun applyToScroll(
        delta: Offset,
        source: NestedScrollSource,
        performScroll: (Offset) -> Offset,
    ): Offset {
        settleJob?.cancel()
        settleJob = null
        var leftForDelta = Offset.Zero
        var consumedByScroll = Offset.Zero
        val returned = inner.applyToScroll(delta, source) { available ->
            leftForDelta = available
            consumedByScroll = performScroll(available)
            consumedByScroll
        }
        // Pre-scroll consumption relaxes an existing stretch; leftover delta after scrolling
        // starts one. The platform only pulls for user input and ignores sub-half-pixel noise.
        val destretch = (delta - leftForDelta).y
        val pulled = if (source == NestedScrollSource.UserInput) {
            val leftover = (leftForDelta - consumedByScroll).y
            if (leftover > 0.5f || leftover < -0.5f) leftover else 0f
        } else {
            0f
        }
        if (destretch != 0f || pulled != 0f) {
            state.updateHomeOverscroll(state.homeOverscroll + destretch + pulled)
        }
        return returned
    }

    override suspend fun applyToFling(
        velocity: Velocity,
        performFling: suspend (Velocity) -> Velocity,
    ) {
        inner.applyToFling(velocity, performFling)
        // The delegated call returns once the fling is done and the platform stretch has started
        // to recede; replay the same spring on the tracked distance so the overlay settles in
        // step with the content.
        settleJob = scope.launch {
            animate(
                initialValue = state.homeOverscroll,
                targetValue = 0f,
                animationSpec = spring(
                    dampingRatio = StretchSpringDampingRatio,
                    stiffness = StretchSpringStiffness,
                ),
            ) { value, _ -> state.updateHomeOverscroll(value) }
        }
    }

    override val isInProgress: Boolean
        get() = inner.isInProgress

    override val node: DelegatableNode
        get() = inner.node
}
