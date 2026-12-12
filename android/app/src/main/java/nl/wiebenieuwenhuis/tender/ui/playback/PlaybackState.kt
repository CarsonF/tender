package nl.wiebenieuwenhuis.tender.ui.playback

import androidx.compose.runtime.Stable
import androidx.compose.runtime.derivedStateOf
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableDoubleStateOf
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableLongStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Job
import kotlinx.coroutines.async
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import nl.wiebenieuwenhuis.tender.R
import nl.wiebenieuwenhuis.tender.api.CameraConfig
import nl.wiebenieuwenhuis.tender.api.Format
import nl.wiebenieuwenhuis.tender.api.FrigateClient
import nl.wiebenieuwenhuis.tender.api.L
import nl.wiebenieuwenhuis.tender.api.MotionActivity
import nl.wiebenieuwenhuis.tender.api.RecordingCoverage
import nl.wiebenieuwenhuis.tender.api.RecordingQuality
import nl.wiebenieuwenhuis.tender.api.RecordingSegment
import nl.wiebenieuwenhuis.tender.api.recordingCoverage
import nl.wiebenieuwenhuis.tender.api.ReviewItem
import nl.wiebenieuwenhuis.tender.api.nowSeconds
import nl.wiebenieuwenhuis.tender.app.AppModel
import nl.wiebenieuwenhuis.tender.app.ServerConnection
import nl.wiebenieuwenhuis.tender.ui.PlaybackRoute
import java.util.Calendar
import kotlin.math.abs
import kotlin.math.floor

/**
 * Everything the playback screen knows: the day's recordings, events and motion, the hour that is
 * loaded in the player, and where the playhead is. Recordings play an hour at a time through
 * Frigate's /vod (it refuses long ranges with 503); each hour starts on a segment boundary, so the
 * player's position maps exactly to wall-clock time through [RecordingMap].
 */
@Stable
class PlaybackState(
    val route: PlaybackRoute,
    private val scope: CoroutineScope,
    val player: RecordingPlayer,
    val preview: PreviewScrubber,
) {
    enum class Tab { Events, Timeline, Detail }

    var camera by mutableStateOf(route.camera)
    /** Local midnight of the day, epoch ms. */
    var day by mutableLongStateOf(route.day)
    var tab by mutableStateOf(if (route.showTimeline) Tab.Timeline else Tab.Events)
    /** The side panel (phone sideways) and the right column (tablet): events or detail. */
    var sideTab by mutableStateOf(Tab.Events)

    /** Recordings for the whole day, used by the timelines. */
    var map by mutableStateOf(RecordingMap()); private set
    /** Recordings in the loaded hour. */
    var chunkMap by mutableStateOf(RecordingMap()); private set
    private var chunkStart: Double? = null
    /** Where the loaded chunk ends: the next hour, or the next part of a split hour. */
    private var chunkEnd: Double? = null
    var segments by mutableStateOf<List<RecordingSegment>>(emptyList()); private set
    /** Per stream which recordings exist, for cameras that record their sub stream (Frigate 0.19). */
    var coverage by mutableStateOf<RecordingCoverage?>(null); private set
    /** The chosen quality; only used for cameras that record their sub stream. */
    var quality by mutableStateOf(RecordingQuality.current); private set
    /** Auto quality has dropped to the sub stream because playback kept stalling. */
    var autoLow by mutableStateOf(false); private set
    /** The main stream's recordings, for marking where only low quality is left. */
    var mainMap by mutableStateOf<RecordingMap?>(null); private set
    var reviews by mutableStateOf<List<ReviewItem>>(emptyList())
    var filter by mutableStateOf(PlaybackFilter())
    var motion by mutableStateOf<List<MotionActivity>>(emptyList()); private set
    var loading by mutableStateOf(true); private set
    var pendingReviewId by mutableStateOf(route.reviewId)
    private var pendingStartTime: Double? = route.startTime
    /**
     * The playhead's time when another camera was picked: that camera starts at the same moment.
     * It stays the playhead while that camera loads, and after, when it has nothing to play.
     */
    private var switchTime by mutableStateOf<Double?>(null)
    /** The recordings could not be loaded (Frigate did not answer in time): the video says so. */
    var loadFailed by mutableStateOf(false); private set
    /** Raised by "Try again" to load the day once more. */
    var reloadToken by mutableIntStateOf(0); private set

    /** Wall-clock time shown while dragging a timeline. */
    var scrubTime by mutableStateOf<Double?>(null)
    /** Where the user scrubbed to, shown until the player has arrived there. */
    var heldTime by mutableStateOf<Double?>(null)
    /** The playhead is on a moment without recordings: the video shows a placeholder. */
    var gapTime by mutableStateOf<Double?>(null)
    /** Seconds per dp on the horizontal timelines. */
    var timelineScale by mutableDoubleStateOf(2.0)

    // Overlay over the video.
    var overlayVisible by mutableStateOf(true)
    var overlayToken by mutableIntStateOf(0)
    /** Menus in the overlay that are open; the overlay must not hide underneath them. */
    var menusOpen by mutableIntStateOf(0)
    var showEventsPanel by mutableStateOf(false)
    /** TV: the remote is to move into the controls (counts up for each time). */
    var focusControls by mutableIntStateOf(0)
    /** TV: the control the focus goes to when the controls come up (play and pause). */
    val controlsFocus = androidx.compose.ui.focus.FocusRequester()
    /** Tablet: the video fills the window. Phone: turned sideways by the full-screen button. */
    var fullscreen by mutableStateOf(false)

    val conn: ServerConnection? get() = AppModel.connection(route.serverId)
    val client: FrigateClient? get() = conn?.client
    val cameraConfig: CameraConfig? get() = conn?.camera(camera)
    /** Frigate's detect.annotation_offset for this camera, in seconds. */
    val annotationOffset: Double get() = cameraConfig?.annotationOffset ?: 0.0
    /** The camera records its sub stream too, so playback offers a quality choice (Frigate 0.19). */
    val hasSubStream: Boolean get() = cameraConfig?.recordsSubStream == true
    /** The stream the player asks for: null plays main with gaps filled by sub. */
    private val playStream: String?
        get() {
            if (!hasSubStream) return null
            return when (quality) {
                RecordingQuality.Auto -> if (autoLow) "sub" else null
                RecordingQuality.Main -> "main"
                RecordingQuality.Sub -> "sub"
            }
        }
    /**
     * The segments the player plays, in order: the playlist skips what is not in them, so the
     * map from player time to wall time must be built from the same list.
     */
    private val playSegments: List<RecordingSegment>
        get() {
            val timelines = coverage?.timelines
            if (!hasSubStream || timelines == null) return segments
            return (timelines[playStream ?: "auto"] ?: segments).sortedBy { it.startTime }
        }
    /** Auto plays low quality because the connection could not keep up: says so on the video. */
    val showsLowQualityNote: Boolean get() = hasSubStream && quality == RecordingQuality.Auto && autoLow
    val dayStart: Double get() = day / 1000.0
    val dayEnd: Double
        get() = minOf(Calendar.getInstance().apply { timeInMillis = day; add(Calendar.DAY_OF_YEAR, 1) }.timeInMillis / 1000.0, nowSeconds())

    private val playerWallTime: Double get() = if (chunkMap.isEmpty) dayStart else chunkMap.wallTime(player.currentTime)
    /** Wall-clock time at the playhead. */
    val wallTime: Double get() = scrubTime ?: gapTime ?: heldTime ?: switchTime ?: playerWallTime

    /** Review items that pass the type, label and zone filters. */
    val visibleReviews: List<ReviewItem> by derivedStateOf { reviews.filter { filter.matches(it) } }

    /** The event under the playhead (changes only when another event plays, so it redraws little). */
    val currentReview: ReviewItem? by derivedStateOf {
        val t = wallTime - annotationOffset
        reviews.firstOrNull { t >= it.startTime - 5 && t <= (it.endTime ?: Double.POSITIVE_INFINITY) + 5 }
    }

    /** The event offered in the save menu: the last one that started before the playhead. */
    val menuReview: ReviewItem?
        get() {
            // Event times are detection times; the recording runs `annotationOffset` from them.
            val t = wallTime - annotationOffset
            return visibleReviews.filter { it.startTime - 5 <= t }.maxByOrNull { it.startTime }
        }

    fun keepOverlay() { overlayToken++ }

    fun toggleOverlay() {
        if (showEventsPanel) { showEventsPanel = false; overlayToken++; return }
        overlayVisible = !overlayVisible
        overlayToken++
    }

    // MARK: Scrubbing

    fun scrub(t: Double) {
        heldTime = null
        scrubTime = t
        preview.show(t - annotationOffset)
    }

    fun cancelScrub() {
        scrubTime = null
        preview.hide()
    }

    /** Ends a scrub: keep showing `t` until the player reports a position near it. */
    fun finishScrub(raw: Double, snap: Double = 0.0) {
        scrubTime = null
        jump(snapToRecording(raw, snap), player.wantsToPlay, earlier = 1.0)
    }

    private var holdJob: Job? = null

    /** Jumps to `t` and shows that time (and the event there) at once, while the player may still be loading another hour. */
    fun jump(t: Double, autoplay: Boolean, earlier: Double = 0.0) {
        heldTime = t
        seek(t, autoplay, earlier = earlier)
        holdJob?.cancel()
        holdJob = scope.launch {
            // Release only once the player is ready and has reported a nearby position on two
            // checks in a row, so a new hour loading cannot flash its start.
            var steady = 0
            repeat(60) {
                delay(150)
                if (heldTime != t) return@launch
                val ready = player.duration > 0 && player.pendingStart == null
                val near = playerWallTime > t - earlier - 0.5 && playerWallTime < t + 1.5
                steady = if (ready && near) steady + 1 else 0
                if (steady >= 2) {
                    if (heldTime == t) heldTime = null
                    preview.hide()
                    return@launch
                }
            }
            if (heldTime == t) heldTime = null
            preview.hide()
        }
    }

    /**
     * Plays a review item from just before it starts. When its first seconds were not recorded
     * (recording starts on motion, a moment later), from where its recording begins instead of
     * stopping on "No recording at this moment".
     */
    fun play(r: ReviewItem) {
        val t = r.startTime - 1 + annotationOffset
        var target = t
        if (!map.hasRecording(t)) {
            val end = (r.endTime ?: (System.currentTimeMillis() / 1000.0)) + annotationOffset
            map.spans.firstOrNull { it.wallEnd > t && it.wallStart < end }?.let { target = it.wallStart }
        }
        jump(target, autoplay = true, earlier = if (target == t) 2.0 else 0.0)
    }

    /** Released just beside a recording: move onto its nearest edge instead of showing a gap. */
    fun snapToRecording(t: Double, window: Double): Double {
        if (window <= 0 || map.isEmpty || map.hasRecording(t)) return t
        var bestD = Double.POSITIVE_INFINITY
        var best: Double? = null
        for (s in map.spans) {
            for ((edge, target) in listOf(s.wallStart to s.wallStart, s.wallEnd to s.wallEnd - 1)) {
                val d = abs(edge - t)
                if (d <= window && d < bestD) { bestD = d; best = target }
            }
        }
        return best ?: t
    }

    /**
     * Keyboard: moves the playhead `delta` seconds, into the next or previous hour too. Moved onto
     * a moment without recordings it shows that, as the timeline does.
     */
    fun step(delta: Double) {
        if (map.isEmpty || scrubTime != null) return
        jump((wallTime + delta).coerceIn(dayStart, dayEnd - 1), player.wantsToPlay)
    }

    /** Play/pause. On a gap, play continues from the next recording. */
    fun togglePlay() {
        val gap = gapTime
        if (gap != null) {
            map.spans.firstOrNull { it.wallStart > gap }?.let { seek(it.wallStart, autoplay = true, skipGap = true) }
            return
        }
        player.toggle()
    }

    /** The hour played to its end: continue with the next hour that has recordings. */
    fun hourFinished() {
        // From the first segment that starts in it: the hour's last segment runs a few seconds
        // past the hour, so seeking to the hour itself landed in that segment again, replayed
        // its last seconds and looped there.
        val start = chunkStart ?: return
        val end = chunkEnd ?: (start + CHUNK)
        val next = playSegments.firstOrNull { it.startTime >= end }?.startTime ?: end
        if (next < dayEnd) seek(next, autoplay = true, skipGap = true)
    }

    /**
     * The stretch of recordings one playlist holds around `t`: its hour, or the part of that hour
     * it falls in when the hour has too many segments. Frigate's VOD module answers 502 for a
     * playlist of more than about a thousand segments, and a camera that writes 1 s segments has
     * thousands in an hour; that whole hour then failed to play.
     */
    private fun chunkWindow(t: Double): Pair<Double, Double> {
        val hour = dayStart + floor((maxOf(t, dayStart) - dayStart) / CHUNK) * CHUNK
        val count = playSegments.count { it.startTime >= hour && it.startTime < hour + CHUNK }
        if (count <= MAX_SEGMENTS_PER_CHUNK) return hour to hour + CHUNK
        val needed = kotlin.math.ceil(count.toDouble() / MAX_SEGMENTS_PER_CHUNK).toInt()
        val parts = listOf(2, 3, 4, 6, 12, 20, 30, 60).firstOrNull { it >= needed } ?: 60
        val length = CHUNK / parts
        val start = hour + floor((maxOf(t, hour) - hour) / length) * length
        return start to start + length
    }

    /** Recording segments that start within the window, unclipped, so the playlist begins exactly on a segment boundary. */
    private fun chunk(window: Pair<Double, Double>): RecordingMap =
        RecordingMap.of(playSegments.filter { it.startTime >= window.first && it.startTime < window.second }, Double.NEGATIVE_INFINITY, Double.POSITIVE_INFINITY)

    /**
     * Seeks to a wall-clock time, loading the hour of recordings that contains it. `earlier`: how
     * far before `t` playback may start, on a keyframe (an exact seek on cameras with few
     * keyframes took seconds; landing on the keyframe itself starts at once).
     */
    fun seek(t: Double, autoplay: Boolean, skipGap: Boolean = false, earlier: Double = 0.0) {
        val client = client ?: return
        if (map.isEmpty) return
        var target = t
        if (!map.hasRecording(target)) {
            val next = map.spans.firstOrNull { it.wallStart > target }
            if (skipGap && next != null) {
                target = next.wallStart
            } else {
                // Nothing recorded here: show that instead of jumping elsewhere.
                player.pause()
                gapTime = t
                heldTime = null
                preview.hide()
                return
            }
        }
        gapTime = null
        // A segment belongs to the hour (or part of an hour) it starts in.
        val segStart = playSegments.lastOrNull { it.startTime <= target }?.startTime ?: target
        var window = chunkWindow(segStart)
        if (window.first != chunkStart) {
            var cm = chunk(window)
            while (cm.isEmpty && window.second < dayEnd) {
                window = chunkWindow(window.second)
                cm = chunk(window)
            }
            val first = cm.spans.firstOrNull() ?: return
            val last = cm.spans.last()
            chunkStart = window.first
            chunkEnd = window.second
            chunkMap = cm
            player.load(client.vodUrl(camera, first.wallStart, last.wallEnd, playStream), cm.playerTime(target), autoplay)
            return
        }
        player.seek(chunkMap.playerTime(target), precise = earlier == 0.0, earlier = earlier)
        if (autoplay) player.play()
    }

    // MARK: Quality

    fun chooseQuality(q: RecordingQuality) {
        RecordingQuality.current = q
        quality = q
        autoLow = false
        reloadAtPlayhead()
    }

    /** Plays the same moment again from the playlist that now applies (another quality). */
    private fun reloadAtPlayhead() {
        if (map.isEmpty) return
        val t = wallTime
        chunkStart = null
        chunkMap = RecordingMap()
        map = RecordingMap.of(playSegments, dayStart, dayEnd)
        jump(snapToRecording(t, Double.POSITIVE_INFINITY), player.wantsToPlay)
    }

    /**
     * Auto drops to the sub stream when playback keeps stalling, as Frigate's History does:
     * 6 seconds in one go, or 8 seconds in a minute. Runs while the screen is open.
     */
    suspend fun watchStalls() {
        var stalledFor = 0
        val recent = ArrayDeque<Long>()
        while (true) {
            delay(1000)
            val stalled = hasSubStream && quality == RecordingQuality.Auto && !autoLow && coverage?.hasSub == true &&
                !loading && scrubTime == null && heldTime == null && gapTime == null &&
                player.wantsToPlay && player.isBuffering
            if (!stalled) { stalledFor = 0; continue }
            stalledFor++
            val now = System.currentTimeMillis()
            recent.addLast(now)
            while (recent.isNotEmpty() && recent.first() < now - 60_000) recent.removeFirst()
            if (stalledFor >= 6 || recent.size >= 8) {
                autoLow = true
                stalledFor = 0
                recent.clear()
                reloadAtPlayhead()
            }
        }
    }

    fun switchCamera(name: String) {
        if (name == camera) return
        // While a camera still loads, or has nothing to play, the moment picked before stays.
        if (!loading && !map.isEmpty) switchTime = wallTime
        camera = name
    }

    /** Loads the day again, after Frigate did not answer. */
    fun retry() { reloadToken++ }

    // MARK: Loading

    suspend fun load() {
        val client = client ?: run { loading = false; return }
        loading = true
        loadFailed = false
        val start = dayStart
        val end = dayEnd
        // The moment watched on the other camera stays the playhead while this one loads.
        switchTime?.let { if (it < start || it >= end) switchTime = null }
        val keepTime = switchTime
        gapTime = null
        heldTime = null
        player.stop()
        map = RecordingMap()
        // The previous camera's events and motion do not belong under this one.
        reviews = emptyList()
        motion = emptyList()
        val cam = camera
        val subStream = hasSubStream
        val (s, r, m) = coroutineScope {
            // The preview list loads alongside: after the rest it added its own wait when Frigate was slow.
            val prep = async { preview.prepare(client, cam, start, end) }
            val segs = async { runCatching { client.recordings(cam, start, end) }.getOrNull() }
            val revs = async { runCatching { client.reviews(cameras = listOf(cam), after = start, before = end, limit = 500) }.getOrNull() }
            val mot = async { runCatching { client.motionActivity(listOf(cam), start, end, 30) }.getOrNull() }
            val cov = async { if (subStream) runCatching { client.recordingCoverage(cam, start, end) }.getOrNull() else null }
            coverage = cov.await()
            prep.await()
            Triple(segs.await(), revs.await(), mot.await())
        }
        // Another camera or day was picked meanwhile: that load owns the screen now.
        currentCoroutineContext().ensureActive()
        reviews = (r ?: emptyList()).sortedByDescending { it.startTime }
        motion = (m ?: emptyList()).sortedBy { it.startTime }
        segments = (s ?: emptyList()).sortedBy { it.startTime }
        autoLow = false
        mainMap = if (coverage?.subOnly?.isNotEmpty() == true) RecordingMap.of(segments, start, end) else null
        map = RecordingMap.of(playSegments, start, end)
        // Fill the calendar's cache now, so the day picker opens without waiting.
        scope.launch { DayAvailability.load(listOf(DaySource(client, listOf(cam)))) }
        chunkStart = null
        chunkMap = RecordingMap()
        // A timeout or lost connection (null, where an empty day is an empty list) is not an
        // empty day: say so, and keep the moment for "Try again".
        loadFailed = s == null
        loading = false
        // Nothing to play: the playhead stays on the moment watched before (not midnight).
        val last = map.spans.lastOrNull() ?: return
        switchTime = null

        // Start playing right away: at the time watched on the other camera (or the recording
        // closest to it), at the requested moment or review item, else the latest event, else near the end.
        val pendingStart = pendingStartTime
        val pendingItem = pendingReviewId?.let { id -> reviews.firstOrNull { it.id == id } }
        when {
            keepTime != null && keepTime >= start && keepTime < end ->
                jump(snapToRecording(keepTime, Double.POSITIVE_INFINITY), autoplay = true, earlier = 1.0)
            pendingStart != null && pendingStart >= start && pendingStart < end -> {
                pendingStartTime = null
                seek(pendingStart - 3 + annotationOffset, autoplay = true, skipGap = true)
            }
            pendingItem != null -> play(pendingItem)
            else -> {
                val latest = reviews.firstOrNull { map.hasRecording(it.startTime + annotationOffset + 1) }
                if (latest != null) play(latest) else seek(maxOf(last.wallStart, last.wallEnd - 60), autoplay = true)
            }
        }
    }

    /** Clamps a range to the loaded day and to what has been recorded. */
    fun clampRange(start: Double, end: Double): Pair<Double, Double> {
        val s = maxOf(start, dayStart)
        val e = minOf(end, dayEnd, nowSeconds())
        return s to maxOf(e, s + 1)
    }

    /** Length of a review item as far as it was recorded; "No video" when nothing was. */
    fun recordedDurationText(r: ReviewItem): String {
        val s = r.startTime + annotationOffset
        val e = (r.endTime ?: nowSeconds()) + annotationOffset
        val recorded = map.spans.sumOf { maxOf(0.0, minOf(it.wallEnd, e) - maxOf(it.wallStart, s)) }
        // Very short items (start equals end) cover no span; check the moment itself.
        if (recorded <= 0 && map.hasRecording(s)) return Format.duration(r.duration)
        if (recorded <= 0 && !map.isEmpty) return L(R.string.playback_no_video)
        return if (recorded > 0) Format.duration(recorded) else Format.reviewDuration(r)
    }

    companion object {
        const val CHUNK = 3600.0
        private const val MAX_SEGMENTS_PER_CHUNK = 600
    }
}
