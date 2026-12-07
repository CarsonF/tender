package nl.wiebenieuwenhuis.tender.api

import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import kotlin.math.abs

class QrCodeTest {

    @Test fun encodesShortAndDeviceUrlsWithValidDimensionsAndDeterminism() {
        val deviceUrl = "https://auth.full.family/device?code=ABCD-1234"
        val m1 = QrCode.encode(deviceUrl)
        val m2 = QrCode.encode(deviceUrl)

        assertEquals(m1, m2)
        assertTrue(m1.version in QrCode.MIN_VERSION..QrCode.MAX_VERSION)
        assertEquals(4 * m1.version + 17, m1.size)
        assertEquals(m1.size * m1.size, m1.modules.size)
        assertEquals(QrCode.EcLevel.M, m1.ecLevel)

        verifyStructuralPatterns(m1)
        assertEquals(deviceUrl, decodeBytePayload(m1))
    }

    @Test fun encodesAcrossVersionsFromV1ToV10IncludingFallbackToLevelL() {
        val samples = listOf(
            "https://a.co/d", // V1 (14 bytes -> fits V1-M)
            "https://auth.full.family/device?code=ABCD-1234", // V4-M (46 bytes)
            "https://auth.example.com/realms/home-automation/device?user_code=WXYZ-9876&client=tender-android-tv&extra=1234567890abcdef", // V7+ (125 bytes -> has version info!)
            "https://auth.example.com/device?" + "a".repeat(175), // V10-M (207 bytes -> 16-bit byte count!)
            "https://auth.example.com/device?" + "b".repeat(220), // V10-L fallback (252 bytes)
        )

        for (url in samples) {
            val matrix = QrCode.encode(url)
            assertTrue("Expected version 1..10 for len ${url.length}", matrix.version in 1..10)
            assertEquals(4 * matrix.version + 17, matrix.size)
            verifyStructuralPatterns(matrix)
            assertEquals("Round-trip payload mismatch for len ${url.length}", url, decodeBytePayload(matrix))
        }

        val v1 = QrCode.encode("https://a.co/d")
        assertEquals(1, v1.version)
        assertEquals(21, v1.size)

        val v7Plus = QrCode.encode("https://auth.example.com/realms/home-automation/device?user_code=WXYZ-9876&client=tender-android-tv&extra=1234567890abcdef")
        assertTrue("Expected version >= 7 to exercise version info blocks", v7Plus.version >= 7)

        val v10M = QrCode.encode("https://auth.example.com/device?" + "a".repeat(175))
        assertEquals(10, v10M.version)
        assertEquals(QrCode.EcLevel.M, v10M.ecLevel)
        assertEquals(57, v10M.size)

        val v10L = QrCode.encode("https://auth.example.com/device?" + "b".repeat(220))
        assertEquals(10, v10L.version)
        assertEquals(QrCode.EcLevel.L, v10L.ecLevel)
        assertEquals(57, v10L.size)
    }

    @Test fun matchesKnownIsoFormatAndVersionInfoVectors() {
        // ISO/IEC 18004 Annex C: EC M (00) + mask 0 (000) -> 0x5412; EC L (01) + mask 0 (000) -> 0x77C4
        assertEquals(0x5412, QrCode.formatInfoBits(QrCode.EcLevel.M, 0))
        assertEquals(0x77C4, QrCode.formatInfoBits(QrCode.EcLevel.L, 0))
        // ISO/IEC 18004 Annex D: Version 7 -> 0x07C94, Version 10 -> 0x0A4D3
        assertEquals(0x07C94, QrCode.versionInfoBits(7))
        assertEquals(0x0A4D3, QrCode.versionInfoBits(10))
    }

    @Test fun reedSolomonCodewordsSatisfyZeroSyndrome() {
        // Verify RS remainder for a known V1-M block (16 data + 10 EC) evaluates to 0 at alpha^0..alpha^9
        val data = ByteArray(16) { ((it * 37 + 11) and 0xFF).toByte() }
        val gen = QrCode.rsGenerator(10)
        val ec = QrCode.rsRemainder(data, gen)
        val full = data + ec

        var root = 1
        for (i in 0 until 10) {
            var eval = 0
            for (b in full) {
                eval = QrCode.gfMul(eval, root) xor (b.toInt() and 0xFF)
            }
            assertEquals("Non-zero RS syndrome at alpha^$i", 0, eval)
            root = QrCode.gfMul(root, 0x02)
        }
    }

    @Test fun rejectsPayloadExceedingVersion10Capacity() {
        val tooLong = "https://auth.example.com/" + "x".repeat(300)
        try {
            QrCode.encode(tooLong)
            throw AssertionError("Expected IllegalArgumentException for oversized payload")
        } catch (_: IllegalArgumentException) {
            // Expected
        }
    }

    // MARK: Spec verification helpers

    private fun verifyStructuralPatterns(m: QrCode.Matrix) {
        val s = m.size

        // 1. All three 7×7 finder patterns + 1-module white separators
        fun checkFinder(ox: Int, oy: Int) {
            for (dy in 0..6) {
                for (dx in 0..6) {
                    val dist = maxOf(abs(dx - 3), abs(dy - 3))
                    val expected = dist != 2
                    assertEquals("Finder ($ox,$oy) at ($dx,$dy)", expected, m[ox + dx, oy + dy])
                }
            }
        }
        checkFinder(0, 0)
        checkFinder(s - 7, 0)
        checkFinder(0, s - 7)

        // Separators
        for (i in 0..7) {
            assertFalse(m[7, i])
            assertFalse(m[i, 7])
            assertFalse(m[s - 8, i])
            assertFalse(m[s - 8 + i, 7])
            assertFalse(m[7, s - 8 + i])
            assertFalse(m[i, s - 8])
        }

        // 2. Timing patterns
        for (i in 8 until s - 8) {
            assertEquals(i % 2 == 0, m[i, 6])
            assertEquals(i % 2 == 0, m[6, i])
        }

        // 3. Fixed dark module
        assertTrue(m[8, s - 8])

        // 4. Both copies of 15-bit format info match expected BCH bits
        val expectedFmt = QrCode.formatInfoBits(m.ecLevel, m.mask)
        var copy1 = 0
        for (i in 0..5) if (m[8, i]) copy1 = copy1 or (1 shl i)
        if (m[8, 7]) copy1 = copy1 or (1 shl 6)
        if (m[8, 8]) copy1 = copy1 or (1 shl 7)
        if (m[7, 8]) copy1 = copy1 or (1 shl 8)
        for (i in 9..14) if (m[14 - i, 8]) copy1 = copy1 or (1 shl i)

        var copy2 = 0
        for (i in 0..7) if (m[s - 1 - i, 8]) copy2 = copy2 or (1 shl i)
        for (i in 8..14) if (m[8, s - 15 + i]) copy2 = copy2 or (1 shl i)

        assertEquals(expectedFmt, copy1)
        assertEquals(expectedFmt, copy2)

        // 5. Version info blocks (V7+)
        if (m.version >= 7) {
            val expectedVer = QrCode.versionInfoBits(m.version)
            var bl = 0
            var tr = 0
            for (i in 0 until 18) {
                val a = s - 11 + (i % 3)
                val b = i / 3
                if (m[b, a]) bl = bl or (1 shl i)
                if (m[a, b]) tr = tr or (1 shl i)
            }
            assertEquals(expectedVer, bl)
            assertEquals(expectedVer, tr)
        }
    }

    /**
     * Unmasks [m], de-interleaves its data + EC blocks, checks zero RS syndrome on every block,
     * and decodes the Byte-mode UTF-8 payload back out to prove end-to-end spec conformance.
     */
    private fun decodeBytePayload(m: QrCode.Matrix): String {
        val s = m.size
        val isFunction = BooleanArray(s * s)
        fun mark(x: Int, y: Int) { isFunction[y * s + x] = true }

        for (i in 0 until s) { mark(6, i); mark(i, 6) }
        fun markFinder(cx: Int, cy: Int) {
            for (dy in -4..4) for (dx in -4..4) {
                val x = cx + dx; val y = cy + dy
                if (x in 0 until s && y in 0 until s) mark(x, y)
            }
        }
        markFinder(3, 3); markFinder(s - 4, 3); markFinder(3, s - 4)

        val alignPositions = when (m.version) {
            1 -> intArrayOf()
            in 2..6 -> intArrayOf(6, s - 7)
            else -> intArrayOf(6, (6 + s - 7) / 2, s - 7)
        }
        for (i in alignPositions.indices) for (j in alignPositions.indices) {
            val skip = (i == 0 && j == 0) || (i == 0 && j == alignPositions.lastIndex) || (i == alignPositions.lastIndex && j == 0)
            if (skip) continue
            for (dy in -2..2) for (dx in -2..2) mark(alignPositions[j] + dx, alignPositions[i] + dy)
        }
        for (i in 0..8) { mark(8, i); mark(i, 8) }
        for (i in 0..7) mark(s - 1 - i, 8)
        for (i in 0..7) mark(8, s - 1 - i)
        if (m.version >= 7) {
            for (i in 0 until 18) {
                val a = s - 11 + (i % 3); val b = i / 3
                mark(b, a); mark(a, b)
            }
        }

        // Read unmasked bitstream
        val bits = ArrayList<Int>()
        var upward = true
        var right = s - 1
        while (right >= 1) {
            if (right == 6) right = 5
            for (vert in 0 until s) {
                val y = if (upward) s - 1 - vert else vert
                for (j in 0..1) {
                    val x = right - j
                    if (isFunction[y * s + x]) continue
                    val invert = when (m.mask) {
                        0 -> (x + y) % 2 == 0
                        1 -> y % 2 == 0
                        2 -> x % 3 == 0
                        3 -> (x + y) % 3 == 0
                        4 -> (y / 2 + x / 3) % 2 == 0
                        5 -> (x * y) % 2 + (x * y) % 3 == 0
                        6 -> ((x * y) % 2 + (x * y) % 3) % 2 == 0
                        7 -> ((x + y) % 2 + (x * y) % 3) % 2 == 0
                        else -> false
                    }
                    val bit = if (m[x, y] xor invert) 1 else 0
                    bits.add(bit)
                }
            }
            upward = !upward
            right -= 2
        }

        val totalCw = bits.size / 8
        val codewords = ByteArray(totalCw) { idx ->
            var v = 0
            for (b in 0..7) v = (v shl 1) or bits[idx * 8 + b]
            v.toByte()
        }

        val ecPerBlock = if (m.ecLevel == QrCode.EcLevel.M) {
            intArrayOf(0, 10, 16, 26, 18, 24, 16, 18, 22, 22, 26)[m.version]
        } else {
            intArrayOf(0, 7, 10, 15, 20, 26, 18, 20, 24, 30, 18)[m.version]
        }
        val numBlocks = if (m.ecLevel == QrCode.EcLevel.M) {
            intArrayOf(0, 1, 1, 1, 2, 2, 4, 4, 4, 5, 5)[m.version]
        } else {
            intArrayOf(0, 1, 1, 1, 1, 1, 2, 2, 2, 2, 4)[m.version]
        }
        val numShortBlocks = numBlocks - (totalCw % numBlocks)
        val shortDataLen = totalCw / numBlocks - ecPerBlock

        val dataBlocks = Array(numBlocks) { i -> ByteArray(shortDataLen + if (i < numShortBlocks) 0 else 1) }
        val ecBlocks = Array(numBlocks) { ByteArray(ecPerBlock) }
        var pos = 0
        val maxDataLen = shortDataLen + if (numShortBlocks < numBlocks) 1 else 0
        for (i in 0 until maxDataLen) {
            for (b in 0 until numBlocks) {
                if (i < dataBlocks[b].size) dataBlocks[b][i] = codewords[pos++]
            }
        }
        for (i in 0 until ecPerBlock) {
            for (b in 0 until numBlocks) {
                ecBlocks[b][i] = codewords[pos++]
            }
        }

        // Verify RS EC matches for every single block
        val gen = QrCode.rsGenerator(ecPerBlock)
        for (b in 0 until numBlocks) {
            assertArrayEquals(
                "RS EC mismatch in block $b (v${m.version} ${m.ecLevel})",
                QrCode.rsRemainder(dataBlocks[b], gen),
                ecBlocks[b],
            )
        }

        // Reassemble data bytes and decode Byte-mode segment
        val dataStream = ByteArray(dataBlocks.sumOf { it.size })
        var out = 0
        for (block in dataBlocks) {
            System.arraycopy(block, 0, dataStream, out, block.size)
            out += block.size
        }
        var bitPos = 0
        fun readBits(count: Int): Int {
            var v = 0
            repeat(count) {
                val b = (dataStream[bitPos ushr 3].toInt() ushr (7 - (bitPos and 7))) and 1
                v = (v shl 1) or b
                bitPos++
            }
            return v
        }
        val mode = readBits(4)
        assertEquals(0b0100, mode)
        val len = readBits(if (m.version <= 9) 8 else 16)
        val decoded = ByteArray(len) { readBits(8).toByte() }
        return decoded.toString(Charsets.UTF_8)
    }
}
