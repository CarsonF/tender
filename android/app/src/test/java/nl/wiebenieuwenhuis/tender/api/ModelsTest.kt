package nl.wiebenieuwenhuis.tender.api

import kotlinx.serialization.json.JsonObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test

class ModelsTest {
    @Test fun servedMediaPathStripsDockerAndCustomRoots() {
        assertEquals("clips/review/thumb-front-1.webp", servedMediaPath("/media/frigate/clips/review/thumb-front-1.webp"))
        assertEquals("clips/review/thumb-front-1.webp", servedMediaPath("/var/lib/frigate/clips/review/thumb-front-1.webp"))
        assertEquals("exports/front_1.mp4", servedMediaPath("/media/frigate/exports/front_1.mp4"))
        assertEquals("exports/front_1.mp4", servedMediaPath("/var/lib/frigate/exports/front_1.mp4"))
        assertEquals("exports/front_1.mp4", servedMediaPath("/srv/clips/frigate/exports/front_1.mp4"))
        assertEquals("clips/review/thumb.webp", servedMediaPath("/srv/exports/frigate/clips/review/thumb.webp"))
        assertEquals("clips/review/thumb.webp", servedMediaPath("/clips/review/thumb.webp"))
        assertEquals("clips/review/thumb.webp", servedMediaPath("clips/review/thumb.webp"))
        assertEquals("exports/front_1.webp", FrigateExport.servedPath("/var/lib/frigate/exports/front_1.webp"))
    }

    @Test fun reviewItemThumbnailPathHandlesCustomRootAndEmpty() {
        fun item(thumbPath: String?) = ReviewItem(
            id = "1", camera = "front", startTime = 0.0, endTime = 1.0, severity = Severity.Alert,
            thumbPath = thumbPath, detections = emptyList(), objects = emptyList(), subLabels = emptyList(),
            zones = emptyList(), audio = emptyList(), thumbTime = null, metadata = null, hasBeenReviewed = false,
        )
        assertEquals("clips/review/thumb-front-1.webp", item("/var/lib/frigate/clips/review/thumb-front-1.webp").thumbnailPath)
        assertNull(item("").thumbnailPath)
        assertNull(item(null).thumbnailPath)
    }

    @Test fun statsStorageFindsRecordingsAndLabelsCustomRoots() {
        val nixos = FrigateStats(FrigateJson.parseToJsonElement("""
            {
              "service": {
                "storage": {
                  "/var/lib/frigate/recordings": { "total": 1000.0, "used": 400.0 },
                  "/var/lib/frigate/clips": { "total": 1000.0, "used": 50.0 },
                  "/var/cache/frigate": { "total": 500.0, "used": 10.0 },
                  "/dev/shm": { "total": 256.0, "used": 64.0 }
                }
              }
            }
        """.trimIndent()) as JsonObject)
        assertEquals(StorageStats(1000.0, 400.0), nixos.recordingStorage)
        assertEquals("recordings", nixos.storageLabel("/var/lib/frigate/recordings"))
        assertEquals("clips", nixos.storageLabel("/var/lib/frigate/clips"))
        assertEquals("/var/cache/frigate", nixos.storageLabel("/var/cache/frigate"))
        assertEquals("/dev/shm", nixos.storageLabel("/dev/shm"))

        val rootRecordings = FrigateStats(FrigateJson.parseToJsonElement("""
            {
              "service": {
                "storage": {
                  "/recordings": { "total": 500.0, "used": 100.0 },
                  "/dev/shm": { "total": 256.0, "used": 64.0 }
                }
              }
            }
        """.trimIndent()) as JsonObject)
        assertEquals(StorageStats(500.0, 100.0), rootRecordings.recordingStorage)
        assertEquals("/dev/shm", rootRecordings.storageLabel("/dev/shm"))
    }
}
