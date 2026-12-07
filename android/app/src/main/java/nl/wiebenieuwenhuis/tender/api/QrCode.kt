package nl.wiebenieuwenhuis.tender.api

import kotlin.math.abs

/**
 * Pure-Kotlin ISO/IEC 18004 QR Code encoder (Byte mode, versions 1–10, ECC levels L and M).
 *
 * Designed for encoding OAuth 2.0 Device Authorization URLs without any third-party QR library.
 */
object QrCode {
    enum class EcLevel(internal val formatBits: Int) {
        /** ~7% error recovery; supports up to 271 UTF-8 bytes in version 10. */
        L(1),
        /** ~15% error recovery; supports up to 213 UTF-8 bytes in version 10. */
        M(0),
    }

    /** Encoded QR matrix (`size × size`), row-major (`modules[y * size + x]`, true = dark module). */
    class Matrix(
        val version: Int,
        val size: Int,
        val ecLevel: EcLevel,
        val mask: Int,
        val modules: BooleanArray,
    ) {
        operator fun get(x: Int, y: Int): Boolean = modules[y * size + x]

        override fun equals(other: Any?): Boolean {
            if (this === other) return true
            if (other !is Matrix) return false
            return version == other.version &&
                size == other.size &&
                ecLevel == other.ecLevel &&
                mask == other.mask &&
                modules.contentEquals(other.modules)
        }

        override fun hashCode(): Int {
            var h = version
            h = 31 * h + size
            h = 31 * h + ecLevel.hashCode()
            h = 31 * h + mask
            h = 31 * h + modules.contentHashCode()
            return h
        }
    }

    const val MIN_VERSION = 1
    const val MAX_VERSION = 10
    const val QUIET_ZONE_MODULES = 4

    // Indexed by version (1..10); index 0 unused.
    private val TOTAL_CODEWORDS = intArrayOf(0, 26, 44, 70, 100, 134, 172, 196, 242, 292, 346)
    private val EC_PER_BLOCK_L = intArrayOf(0, 7, 10, 15, 20, 26, 18, 20, 24, 30, 18)
    private val NUM_BLOCKS_L = intArrayOf(0, 1, 1, 1, 1, 1, 2, 2, 2, 2, 4)
    private val EC_PER_BLOCK_M = intArrayOf(0, 10, 16, 26, 18, 24, 16, 18, 22, 22, 26)
    private val NUM_BLOCKS_M = intArrayOf(0, 1, 1, 1, 2, 2, 4, 4, 4, 5, 5)

    private val ALIGNMENT_POSITIONS = arrayOf(
        intArrayOf(),
        intArrayOf(),
        intArrayOf(6, 18),
        intArrayOf(6, 22),
        intArrayOf(6, 26),
        intArrayOf(6, 30),
        intArrayOf(6, 34),
        intArrayOf(6, 22, 38),
        intArrayOf(6, 24, 42),
        intArrayOf(6, 26, 46),
        intArrayOf(6, 28, 50),
    )

    /**
     * Encodes [text] as a UTF-8 Byte-mode QR code.
     *
     * When [ecLevel] is `null`, prefers [EcLevel.M] (up to 213 bytes) and automatically falls
     * back to [EcLevel.L] (up to 271 bytes) for longer URLs.
     */
    fun encode(text: String, ecLevel: EcLevel? = null): Matrix {
        val dataBytes = text.toByteArray(Charsets.UTF_8)
        val (version, chosenEc) = selectVersion(dataBytes.size, ecLevel)
        val dataCodewords = encodeByteSegment(dataBytes, version, chosenEc)
        val allCodewords = addEccAndInterleave(dataCodewords, version, chosenEc)
        return buildMatrix(version, chosenEc, allCodewords)
    }

    private fun ecPerBlock(ec: EcLevel, version: Int): Int =
        if (ec == EcLevel.M) EC_PER_BLOCK_M[version] else EC_PER_BLOCK_L[version]

    private fun numBlocks(ec: EcLevel, version: Int): Int =
        if (ec == EcLevel.M) NUM_BLOCKS_M[version] else NUM_BLOCKS_L[version]

    private fun dataCodewordsCount(ec: EcLevel, version: Int): Int =
        TOTAL_CODEWORDS[version] - numBlocks(ec, version) * ecPerBlock(ec, version)

    private fun byteCountBits(version: Int): Int = if (version <= 9) 8 else 16

    private fun fits(byteLen: Int, version: Int, ec: EcLevel): Boolean {
        val neededBits = 4 + byteCountBits(version) + byteLen * 8
        return neededBits <= dataCodewordsCount(ec, version) * 8
    }

    private fun selectVersion(byteLen: Int, preferredEc: EcLevel?): Pair<Int, EcLevel> {
        val levels = if (preferredEc != null) listOf(preferredEc) else listOf(EcLevel.M, EcLevel.L)
        for (ec in levels) {
            for (v in MIN_VERSION..MAX_VERSION) {
                if (fits(byteLen, v, ec)) return v to ec
            }
        }
        throw IllegalArgumentException("Payload too long for QR versions $MIN_VERSION..$MAX_VERSION ($byteLen bytes)")
    }

    private fun encodeByteSegment(data: ByteArray, version: Int, ec: EcLevel): ByteArray {
        val dataCw = dataCodewordsCount(ec, version)
        val capacityBits = dataCw * 8
        val out = ByteArray(dataCw)
        var bitPos = 0

        fun appendBits(value: Int, count: Int) {
            for (i in count - 1 downTo 0) {
                if (((value ushr i) and 1) != 0) {
                    out[bitPos ushr 3] = (out[bitPos ushr 3].toInt() or (1 shl (7 - (bitPos and 7)))).toByte()
                }
                bitPos++
            }
        }

        // Byte mode indicator (0100)
        appendBits(0b0100, 4)
        // Character count indicator (8 bits for V1-V9, 16 bits for V10)
        appendBits(data.size, byteCountBits(version))
        // Raw UTF-8 bytes
        for (b in data) appendBits(b.toInt() and 0xFF, 8)
        // Terminator (up to 4 zero bits)
        bitPos += minOf(4, capacityBits - bitPos)
        // Pad to byte boundary
        val rem = bitPos and 7
        if (rem != 0) bitPos += 8 - rem
        // Pad codewords alternating 0xEC and 0x11
        var bytePos = bitPos ushr 3
        var pad = 0xEC
        while (bytePos < dataCw) {
            out[bytePos++] = pad.toByte()
            pad = pad xor (0xEC xor 0x11)
        }
        return out
    }

    internal fun addEccAndInterleave(data: ByteArray, version: Int, ec: EcLevel): ByteArray {
        val totalCw = TOTAL_CODEWORDS[version]
        val blocks = numBlocks(ec, version)
        val ecLen = ecPerBlock(ec, version)
        val numShortBlocks = blocks - (totalCw % blocks)
        val shortBlockLen = totalCw / blocks
        val shortDataLen = shortBlockLen - ecLen

        val gen = rsGenerator(ecLen)
        val dataBlocks = Array(blocks) { ByteArray(0) }
        val ecBlocks = Array(blocks) { ByteArray(0) }

        var offset = 0
        for (i in 0 until blocks) {
            val len = shortDataLen + if (i < numShortBlocks) 0 else 1
            val block = data.copyOfRange(offset, offset + len)
            offset += len
            dataBlocks[i] = block
            ecBlocks[i] = rsRemainder(block, gen)
        }

        val result = ByteArray(totalCw)
        var outIdx = 0
        val maxDataLen = shortDataLen + if (numShortBlocks < blocks) 1 else 0
        for (i in 0 until maxDataLen) {
            for (b in 0 until blocks) {
                if (i < dataBlocks[b].size) result[outIdx++] = dataBlocks[b][i]
            }
        }
        for (i in 0 until ecLen) {
            for (b in 0 until blocks) {
                result[outIdx++] = ecBlocks[b][i]
            }
        }
        return result
    }

    private fun buildMatrix(version: Int, ec: EcLevel, codewords: ByteArray): Matrix {
        val size = 4 * version + 17
        val base = BooleanArray(size * size)
        val isFunction = BooleanArray(size * size)

        fun setFunction(x: Int, y: Int, dark: Boolean) {
            val idx = y * size + x
            base[idx] = dark
            isFunction[idx] = true
        }

        // Timing patterns
        for (i in 0 until size) {
            setFunction(6, i, i % 2 == 0)
            setFunction(i, 6, i % 2 == 0)
        }

        // Finder patterns + 1-module white separators
        fun drawFinder(cx: Int, cy: Int) {
            for (dy in -4..4) {
                for (dx in -4..4) {
                    val x = cx + dx
                    val y = cy + dy
                    if (x in 0 until size && y in 0 until size) {
                        val dist = maxOf(abs(dx), abs(dy))
                        setFunction(x, y, dist != 2 && dist != 4)
                    }
                }
            }
        }
        drawFinder(3, 3)
        drawFinder(size - 4, 3)
        drawFinder(3, size - 4)

        // Alignment patterns (V2+)
        val align = ALIGNMENT_POSITIONS[version]
        for (i in align.indices) {
            for (j in align.indices) {
                val skip = (i == 0 && j == 0) ||
                    (i == 0 && j == align.lastIndex) ||
                    (i == align.lastIndex && j == 0)
                if (skip) continue
                val cx = align[j]
                val cy = align[i]
                for (dy in -2..2) {
                    for (dx in -2..2) {
                        setFunction(cx + dx, cy + dy, maxOf(abs(dx), abs(dy)) != 1)
                    }
                }
            }
        }

        // Reserve format information modules + fixed dark module
        drawFormatBits(base, isFunction, size, ec, mask = 0)
        setFunction(8, size - 8, true)

        // Version information (V7+)
        if (version >= 7) {
            val bits = versionInfoBits(version)
            for (i in 0 until 18) {
                val dark = ((bits ushr i) and 1) != 0
                val a = size - 11 + (i % 3)
                val b = i / 3
                setFunction(b, a, dark)
                setFunction(a, b, dark)
            }
        }

        // Place data + EC bits in 2-column zigzag strips
        var bitIdx = 0
        val totalBits = codewords.size * 8
        var upward = true
        var right = size - 1
        while (right >= 1) {
            if (right == 6) right = 5
            for (vert in 0 until size) {
                val y = if (upward) size - 1 - vert else vert
                for (j in 0..1) {
                    val x = right - j
                    val idx = y * size + x
                    if (!isFunction[idx]) {
                        val dark = if (bitIdx < totalBits) {
                            ((codewords[bitIdx ushr 3].toInt() ushr (7 - (bitIdx and 7))) and 1) != 0
                        } else {
                            false
                        }
                        base[idx] = dark
                        bitIdx++
                    }
                }
            }
            upward = !upward
            right -= 2
        }

        // Try all 8 mask patterns and choose the lowest ISO/IEC 18004 penalty score
        var bestMask = 0
        var bestScore = Int.MAX_VALUE
        var bestModules = base
        for (mask in 0..7) {
            val candidate = base.copyOf()
            applyMask(candidate, isFunction, size, mask)
            drawFormatBits(candidate, null, size, ec, mask)
            val score = penaltyScore(candidate, size)
            if (score < bestScore) {
                bestScore = score
                bestMask = mask
                bestModules = candidate
            }
        }
        return Matrix(version = version, size = size, ecLevel = ec, mask = bestMask, modules = bestModules)
    }

    internal fun formatInfoBits(ec: EcLevel, mask: Int): Int {
        val data = (ec.formatBits shl 3) or mask
        var rem = data
        repeat(10) {
            rem = (rem shl 1) xor ((rem ushr 9) * 0x537)
        }
        return ((data shl 10) or rem) xor 0x5412
    }

    internal fun versionInfoBits(version: Int): Int {
        var rem = version
        repeat(12) {
            rem = (rem shl 1) xor ((rem ushr 11) * 0x1F25)
        }
        return (version shl 12) or rem
    }

    private fun drawFormatBits(
        modules: BooleanArray,
        isFunction: BooleanArray?,
        size: Int,
        ec: EcLevel,
        mask: Int,
    ) {
        val bits = formatInfoBits(ec, mask)
        fun set(x: Int, y: Int, dark: Boolean) {
            val idx = y * size + x
            modules[idx] = dark
            if (isFunction != null) isFunction[idx] = true
        }
        // Copy 1: around top-left finder
        for (i in 0..5) set(8, i, ((bits ushr i) and 1) != 0)
        set(8, 7, ((bits ushr 6) and 1) != 0)
        set(8, 8, ((bits ushr 7) and 1) != 0)
        set(7, 8, ((bits ushr 8) and 1) != 0)
        for (i in 9..14) set(14 - i, 8, ((bits ushr i) and 1) != 0)
        // Copy 2: top-right and bottom-left
        for (i in 0..7) set(size - 1 - i, 8, ((bits ushr i) and 1) != 0)
        for (i in 8..14) set(8, size - 15 + i, ((bits ushr i) and 1) != 0)
    }

    private fun applyMask(modules: BooleanArray, isFunction: BooleanArray, size: Int, mask: Int) {
        for (y in 0 until size) {
            val rowOffset = y * size
            for (x in 0 until size) {
                val idx = rowOffset + x
                if (isFunction[idx]) continue
                val invert = when (mask) {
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
                if (invert) modules[idx] = !modules[idx]
            }
        }
    }

    private fun penaltyScore(modules: BooleanArray, size: Int): Int {
        var score = 0

        // Rule 1 (adjacent runs >= 5) + Rule 3 (finder-like 1:1:3:1:1 with 4 light modules) in rows
        for (y in 0 until size) {
            val row = y * size
            var runColor = modules[row]
            var runLen = 1
            for (x in 1 until size) {
                val c = modules[row + x]
                if (c == runColor) {
                    runLen++
                } else {
                    if (runLen >= 5) score += 3 + (runLen - 5)
                    runColor = c
                    runLen = 1
                }
            }
            if (runLen >= 5) score += 3 + (runLen - 5)

            for (x in 0..size - 11) {
                if (matchesFinderLikeHorizontal(modules, row + x)) score += 40
            }
        }

        // Rule 1 + Rule 3 in columns
        for (x in 0 until size) {
            var runColor = modules[x]
            var runLen = 1
            for (y in 1 until size) {
                val c = modules[y * size + x]
                if (c == runColor) {
                    runLen++
                } else {
                    if (runLen >= 5) score += 3 + (runLen - 5)
                    runColor = c
                    runLen = 1
                }
            }
            if (runLen >= 5) score += 3 + (runLen - 5)

            for (y in 0..size - 11) {
                if (matchesFinderLikeVertical(modules, y, x, size)) score += 40
            }
        }

        // Rule 2: 2×2 monochrome blocks
        for (y in 0 until size - 1) {
            val r0 = y * size
            val r1 = r0 + size
            for (x in 0 until size - 1) {
                val c = modules[r0 + x]
                if (c == modules[r0 + x + 1] && c == modules[r1 + x] && c == modules[r1 + x + 1]) {
                    score += 3
                }
            }
        }

        // Rule 4: dark-to-light balance
        var dark = 0
        for (m in modules) if (m) dark++
        val total = size * size
        val k = abs(dark * 20 - total * 10) / total
        score += k * 10

        return score
    }

    private fun matchesFinderLikeHorizontal(m: BooleanArray, i: Int): Boolean {
        val leftPattern = m[i] && !m[i + 1] && m[i + 2] && m[i + 3] && m[i + 4] && !m[i + 5] && m[i + 6] &&
            !m[i + 7] && !m[i + 8] && !m[i + 9] && !m[i + 10]
        if (leftPattern) return true
        return !m[i] && !m[i + 1] && !m[i + 2] && !m[i + 3] &&
            m[i + 4] && !m[i + 5] && m[i + 6] && m[i + 7] && m[i + 8] && !m[i + 9] && m[i + 10]
    }

    private fun matchesFinderLikeVertical(m: BooleanArray, y: Int, x: Int, size: Int): Boolean {
        fun at(dy: Int) = m[(y + dy) * size + x]
        val topPattern = at(0) && !at(1) && at(2) && at(3) && at(4) && !at(5) && at(6) &&
            !at(7) && !at(8) && !at(9) && !at(10)
        if (topPattern) return true
        return !at(0) && !at(1) && !at(2) && !at(3) &&
            at(4) && !at(5) && at(6) && at(7) && at(8) && !at(9) && at(10)
    }

    // MARK: GF(256) Reed-Solomon (primitive polynomial 0x11D)

    internal fun gfMul(x: Int, y: Int): Int {
        var z = 0
        for (i in 7 downTo 0) {
            z = (z shl 1) xor ((z ushr 7) * 0x11D)
            z = z xor (((y ushr i) and 1) * x)
        }
        return z
    }

    internal fun rsGenerator(degree: Int): IntArray {
        val result = IntArray(degree)
        result[degree - 1] = 1
        var root = 1
        for (i in 0 until degree) {
            for (j in 0 until degree) {
                result[j] = gfMul(result[j], root)
                if (j + 1 < degree) result[j] = result[j] xor result[j + 1]
            }
            root = gfMul(root, 0x02)
        }
        return result
    }

    internal fun rsRemainder(data: ByteArray, gen: IntArray): ByteArray {
        val rem = IntArray(gen.size)
        for (b in data) {
            val factor = (b.toInt() and 0xFF) xor rem[0]
            System.arraycopy(rem, 1, rem, 0, rem.size - 1)
            rem[rem.size - 1] = 0
            for (i in gen.indices) {
                rem[i] = rem[i] xor gfMul(gen[i], factor)
            }
        }
        return ByteArray(rem.size) { rem[it].toByte() }
    }
}
