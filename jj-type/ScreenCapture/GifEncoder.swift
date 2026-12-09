//
//  GifEncoder.swift
//  jj-type
//
//  Minimal GIF89a encoder: one shared 256-colour palette (median cut over
//  sampled frames) plus inter-frame transparency deltas — each frame writes
//  only the rectangle that changed, unchanged pixels use the transparent
//  index and frames leave the canvas in place (disposal 1). ImageIO's encoder
//  rewrites every frame in full, which is why the app's GIFs used to be far
//  larger than market tools' for the same picture quality.
//
//  Everything here is nonisolated and synchronous; the exporter drives it
//  frame by frame off the main actor.
//

import CoreGraphics
import Foundation

// MARK: - Frame pixel source

/// Reusable RGBA drawing target. The context writes B,G,R,X bytes in memory
/// (`byteOrder32Little` + `noneSkipFirst`); rows are flipped so buffer row 0
/// is the image's top row, matching the GIF's top-down row order.
nonisolated final class GifFrameRenderer {
    let width: Int
    let height: Int
    private let raw: UnsafeMutableRawPointer
    private let context: CGContext

    var pixels: UnsafePointer<UInt8> {
        UnsafePointer(raw.assumingMemoryBound(to: UInt8.self))
    }

    init?(width: Int, height: Int) {
        guard width > 0, height > 0 else { return nil }
        self.width = width
        self.height = height
        let byteCount = width * height * 4
        raw = UnsafeMutableRawPointer.allocate(byteCount: byteCount, alignment: 8)
        raw.initializeMemory(as: UInt8.self, repeating: 0, count: byteCount)
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        guard let context = CGContext(data: raw,
                                      width: width,
                                      height: height,
                                      bitsPerComponent: 8,
                                      bytesPerRow: width * 4,
                                      space: colorSpace,
                                      bitmapInfo: CGImageAlphaInfo.noneSkipFirst.rawValue
                                          | CGBitmapInfo.byteOrder32Little.rawValue) else {
            raw.deallocate()
            return nil
        }
        context.interpolationQuality = .high
        self.context = context
    }

    deinit {
        raw.deallocate()
    }

    func draw(_ image: CGImage) {
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
    }
}

// MARK: - Palette

nonisolated struct GifPalettePoint {
    let r: Int
    let g: Int
    let b: Int
    let count: Int
}

/// Colour histogram over 5-bit-per-channel bins; median cut turns it into the
/// shared palette.
nonisolated struct GifColorHistogram {
    private var counts = [Int](repeating: 0, count: 32768)
    private var redSums = [Int](repeating: 0, count: 32768)
    private var greenSums = [Int](repeating: 0, count: 32768)
    private var blueSums = [Int](repeating: 0, count: 32768)

    mutating func add(pixels: UnsafePointer<UInt8>, pixelCount: Int, stride: Int) {
        guard stride >= 1, pixelCount > 0 else { return }
        var pixel = 0
        while pixel < pixelCount {
            let base = pixel * 4
            let b = Int(pixels[base])
            let g = Int(pixels[base + 1])
            let r = Int(pixels[base + 2])
            let key = ((r >> 3) << 10) | ((g >> 3) << 5) | (b >> 3)
            counts[key] += 1
            redSums[key] += r
            greenSums[key] += g
            blueSums[key] += b
            pixel += stride
        }
    }

    func makePalette(maxColors: Int) -> GifPalette {
        var points: [GifPalettePoint] = []
        for key in 0..<counts.count where counts[key] > 0 {
            let count = counts[key]
            points.append(GifPalettePoint(r: redSums[key] / count,
                                          g: greenSums[key] / count,
                                          b: blueSums[key] / count,
                                          count: count))
        }
        guard !points.isEmpty else {
            return GifPalette(points: [GifPalettePoint(r: 0, g: 0, b: 0, count: 1)])
        }
        if points.count <= maxColors {
            return GifPalette(points: points)
        }
        return GifPalette(points: Self.medianCut(points, maxColors: maxColors))
    }

    // MARK: Median cut

    private static func medianCut(_ points: [GifPalettePoint],
                                  maxColors: Int) -> [GifPalettePoint] {
        var buckets: [[GifPalettePoint]] = [points]
        while buckets.count < maxColors {
            var bestIndex = -1
            var bestRange = 0
            for (index, bucket) in buckets.enumerated() where bucket.count > 1 {
                let range = channelRanges(bucket).max() ?? 0
                if range > bestRange {
                    bestRange = range
                    bestIndex = index
                }
            }
            guard bestIndex >= 0 else { break }

            let bucket = buckets[bestIndex]
            let ranges = channelRanges(bucket)
            let channel = ranges[0] >= ranges[1] && ranges[0] >= ranges[2]
                ? 0
                : (ranges[1] >= ranges[2] ? 1 : 2)
            let sorted = bucket.sorted {
                channelValue($0, channel) < channelValue($1, channel)
            }
            let total = sorted.reduce(0) { $0 + $1.count }
            var accumulated = 0
            var split = 1
            for (index, point) in sorted.enumerated() {
                accumulated += point.count
                if accumulated * 2 >= total {
                    split = min(max(1, index + 1), sorted.count - 1)
                    break
                }
            }
            buckets[bestIndex] = Array(sorted[0..<split])
            buckets.append(Array(sorted[split...]))
        }
        return buckets.map { bucket in
            let total = max(1, bucket.reduce(0) { $0 + $1.count })
            return GifPalettePoint(r: bucket.reduce(0) { $0 + $1.r * $1.count } / total,
                                   g: bucket.reduce(0) { $0 + $1.g * $1.count } / total,
                                   b: bucket.reduce(0) { $0 + $1.b * $1.count } / total,
                                   count: total)
        }
    }

    private static func channelRanges(_ bucket: [GifPalettePoint]) -> [Int] {
        var minR = Int.max, maxR = Int.min
        var minG = Int.max, maxG = Int.min
        var minB = Int.max, maxB = Int.min
        for point in bucket {
            minR = min(minR, point.r); maxR = max(maxR, point.r)
            minG = min(minG, point.g); maxG = max(maxG, point.g)
            minB = min(minB, point.b); maxB = max(maxB, point.b)
        }
        return [maxR - minR, maxG - minG, maxB - minB]
    }

    private static func channelValue(_ point: GifPalettePoint, _ channel: Int) -> Int {
        switch channel {
        case 0: return point.r
        case 1: return point.g
        default: return point.b
        }
    }
}

/// Opaque palette (at most 255 entries; index 255 is reserved for frame
/// transparency) plus a precomputed 5-bit → index lookup table.
nonisolated final class GifPalette {
    let colors: [UInt8]
    let count: Int
    private let lut: [UInt8]

    init(points: [GifPalettePoint]) {
        let limited = Array(points.prefix(255))
        var colors = [UInt8]()
        colors.reserveCapacity(max(1, limited.count) * 3)
        for point in limited {
            colors.append(UInt8(clamping: point.r))
            colors.append(UInt8(clamping: point.g))
            colors.append(UInt8(clamping: point.b))
        }
        if colors.isEmpty { colors = [0, 0, 0] }
        self.colors = colors
        let paletteCount = max(1, limited.count)
        self.count = paletteCount

        var lut = [UInt8](repeating: 0, count: 32768)
        for r5 in 0..<32 {
            let r = (r5 << 3) | 4
            for g5 in 0..<32 {
                let g = (g5 << 3) | 4
                for b5 in 0..<32 {
                    let b = (b5 << 3) | 4
                    var best = 0
                    var bestDistance = Int.max
                    for index in 0..<paletteCount {
                        let dr = r - Int(colors[index * 3])
                        let dg = g - Int(colors[index * 3 + 1])
                        let db = b - Int(colors[index * 3 + 2])
                        let distance = dr * dr + dg * dg + db * db
                        if distance < bestDistance {
                            bestDistance = distance
                            best = index
                        }
                    }
                    lut[(r5 << 10) | (g5 << 5) | b5] = UInt8(best)
                }
            }
        }
        self.lut = lut
    }

    func index(r: UInt8, g: UInt8, b: UInt8) -> UInt8 {
        lut[(Int(r >> 3) << 10) | (Int(g >> 3) << 5) | Int(b >> 3)]
    }
}

// MARK: - Writer

/// Streams GIF89a frames. Frame rects are the changed bounding box only;
/// unchanged pixels use the transparent index and disposal 1 leaves the
/// previous frame visible underneath.
nonisolated final class GifWriter {
    /// Reserved palette slot for "keep what was here".
    static let transparentIndex: UInt8 = 255

    private let width: Int
    private let height: Int
    private let palette: GifPalette
    private var output = Data()
    private var previousIndices: [UInt8]?
    private var currentIndices: [UInt8]
    private var lastDelayRange: Range<Int>?
    private var finished = false

    init(width: Int, height: Int, palette: GifPalette) {
        self.width = max(1, width)
        self.height = max(1, height)
        self.palette = palette
        currentIndices = [UInt8](repeating: 0, count: self.width * self.height)
        writeHeader()
    }

    /// Per-channel tolerance for treating a pixel as unchanged. Codec noise in
    /// the source MP4 makes edges flicker between neighbouring colours every
    /// frame; without this, those shimmer pixels are re-encoded in every delta
    /// and the GIF never gets small. Visually invisible at 8-bit RGB.
    static let deltaTolerance = 12

    /// Adds one frame; returns the number of pixels that actually changed.
    /// Zero means nothing changed: no frame is written (the caller folds the
    /// delay into the previous frame) so a static stretch costs nothing.
    @discardableResult
    func addFrame(pixels: UnsafePointer<UInt8>, delayCentiseconds: Int) -> Int {
        guard !finished else { return 0 }
        let total = width * height
        let previous = previousIndices
        let colors = palette.colors
        let tolerance = previous == nil ? 0 : Self.deltaTolerance
        var minX = width
        var minY = height
        var maxX = -1
        var maxY = -1
        var changed = 0

        if let previous {
            var pixel = 0
            while pixel < total {
                let base = pixel * 4
                let b = pixels[base]
                let g = pixels[base + 1]
                let r = pixels[base + 2]
                let index = palette.index(r: r, g: g, b: b)
                let oldIndex = previous[pixel]
                if index == oldIndex {
                    currentIndices[pixel] = index
                    pixel += 1
                    continue
                }
                if tolerance > 0 {
                    let old = Int(oldIndex) * 3
                    if abs(Int(r) - Int(colors[old])) <= tolerance,
                       abs(Int(g) - Int(colors[old + 1])) <= tolerance,
                       abs(Int(b) - Int(colors[old + 2])) <= tolerance {
                        currentIndices[pixel] = oldIndex
                        pixel += 1
                        continue
                    }
                }
                currentIndices[pixel] = index
                changed += 1
                let x = pixel % width
                let y = pixel / width
                if x < minX { minX = x }
                if x > maxX { maxX = x }
                if y < minY { minY = y }
                if y > maxY { maxY = y }
                pixel += 1
            }
        } else {
            var pixel = 0
            while pixel < total {
                let base = pixel * 4
                currentIndices[pixel] = palette.index(r: pixels[base + 2],
                                                      g: pixels[base + 1],
                                                      b: pixels[base])
                pixel += 1
            }
            changed = total
            minX = 0
            minY = 0
            maxX = width - 1
            maxY = height - 1
        }

        // Nothing changed: write no frame at all (not even a 1×1 transparent
        // one) — the caller extends the previous frame's delay instead.
        if maxX < 0 || maxY < 0 {
            previousIndices = currentIndices
            return 0
        }

        let rectWidth = maxX - minX + 1
        let rectHeight = maxY - minY + 1
        var rect = [UInt8]()
        rect.reserveCapacity(rectWidth * rectHeight)
        for y in minY...maxY {
            let row = y * width
            for x in minX...maxX {
                let index = currentIndices[row + x]
                if let previous, index == previous[row + x] {
                    rect.append(Self.transparentIndex)
                } else {
                    rect.append(index)
                }
            }
        }
        writeGraphicControl(delayCentiseconds: delayCentiseconds,
                            transparent: previous != nil)
        writeImageDescriptor(left: minX, top: minY,
                             width: rectWidth, height: rectHeight)
        writeLZW(rect)

        previousIndices = currentIndices
        return changed
    }

    /// Folds skipped identical frames into the most recent frame's delay so the
    /// animation keeps the recording's real duration.
    func extendLastDelay(by centiseconds: Int) {
        guard !finished, centiseconds > 0, let range = lastDelayRange,
              range.upperBound <= output.count else { return }
        let start = output.startIndex + range.lowerBound
        let low = Int(output[start])
        let high = Int(output[start + 1])
        let current = low | (high << 8)
        let merged = min(65_535, current + centiseconds)
        output[start] = UInt8(merged & 0xFF)
        output[start + 1] = UInt8((merged >> 8) & 0xFF)
    }

    func finish() -> Data {
        guard !finished else { return output }
        finished = true
        output.append(0x3B)
        return output
    }

    // MARK: Structure

    private func writeHeader() {
        output.reserveCapacity(width * height)
        output.append(contentsOf: Array("GIF89a".utf8))
        appendUInt16(width)
        appendUInt16(height)
        // Global colour table, 8-bit resolution, 256 entries.
        output.append(0xF7)
        output.append(0) // background colour index
        output.append(0) // pixel aspect ratio
        var table = palette.colors
        while table.count < 768 { table.append(0) }
        output.append(contentsOf: table)
        // NETSCAPE2.0 application extension: loop forever.
        output.append(contentsOf: [0x21, 0xFF, 0x0B])
        output.append(contentsOf: Array("NETSCAPE2.0".utf8))
        output.append(contentsOf: [0x03, 0x01, 0x00, 0x00, 0x00])
    }

    private func writeGraphicControl(delayCentiseconds: Int, transparent: Bool) {
        output.append(0x21)
        output.append(0xF9)
        output.append(0x04)
        // Disposal 1 (leave in place) | transparent colour flag.
        output.append(0x04 | (transparent ? 0x01 : 0x00))
        lastDelayRange = output.count..<(output.count + 2)
        appendUInt16(delayCentiseconds)
        output.append(Self.transparentIndex)
        output.append(0)
    }

    private func writeImageDescriptor(left: Int, top: Int, width: Int, height: Int) {
        output.append(0x2C)
        appendUInt16(left)
        appendUInt16(top)
        appendUInt16(width)
        appendUInt16(height)
        output.append(0) // no local colour table, no interlace
    }

    private func appendUInt16(_ value: Int) {
        output.append(UInt8(value & 0xFF))
        output.append(UInt8((value >> 8) & 0xFF))
    }

    // MARK: LZW

    private func writeLZW(_ indices: [UInt8]) {
        let minimumCodeSize = 8
        output.append(UInt8(minimumCodeSize))

        var block: [UInt8] = []
        block.reserveCapacity(255)
        var bitBuffer: UInt32 = 0
        var bitCount = 0

        func flushBlock() {
            guard !block.isEmpty else { return }
            output.append(UInt8(block.count))
            output.append(contentsOf: block)
            block.removeAll(keepingCapacity: true)
        }

        func emit(_ byte: UInt8) {
            block.append(byte)
            if block.count == 255 { flushBlock() }
        }

        func writeCode(_ code: Int, bits: Int) {
            bitBuffer |= UInt32(truncatingIfNeeded: code) << UInt32(bitCount)
            bitCount += bits
            while bitCount >= 8 {
                emit(UInt8(bitBuffer & 0xFF))
                bitBuffer >>= 8
                bitCount -= 8
            }
        }

        let clearCode = 1 << minimumCodeSize
        let endCode = clearCode + 1
        var nextCode = endCode + 1
        var codeSize = minimumCodeSize + 1
        var table = [Int32](repeating: -1, count: 5003)
        var codes = [Int16](repeating: 0, count: 5003)

        func clearTable() {
            for index in 0..<table.count { table[index] = -1 }
            nextCode = endCode + 1
            codeSize = minimumCodeSize + 1
        }

        writeCode(clearCode, bits: codeSize)

        guard var prefix = indices.first.map(Int.init) else {
            writeCode(endCode, bits: codeSize)
            if bitCount > 0 { emit(UInt8(bitBuffer & 0xFF)) }
            flushBlock()
            output.append(0)
            return
        }

        for value in indices.dropFirst() {
            let character = Int(value)
            let key = (prefix << 8) | character
            var slot = key % 5003
            var found = -1
            var emptySlot = -1
            while true {
                let entry = table[slot]
                if entry == Int32(key) {
                    found = Int(codes[slot])
                    break
                }
                if entry == -1 {
                    emptySlot = slot
                    break
                }
                slot += 1
                if slot == table.count { slot = 0 }
            }
            if found >= 0 {
                prefix = found
                continue
            }

            writeCode(prefix, bits: codeSize)
            if nextCode < 4096, emptySlot >= 0 {
                table[emptySlot] = Int32(key)
                codes[emptySlot] = Int16(nextCode)
                nextCode += 1
                // The decoder's table trails the encoder by one entry (it adds
                // its entry only after reading the NEXT code), so the width
                // grows one code later than the raw table-size check suggests.
                if nextCode > (1 << codeSize), codeSize < 12 {
                    codeSize += 1
                }
            } else {
                writeCode(clearCode, bits: codeSize)
                clearTable()
            }
            prefix = character
        }

        writeCode(prefix, bits: codeSize)
        writeCode(endCode, bits: codeSize)
        if bitCount > 0 { emit(UInt8(bitBuffer & 0xFF)) }
        flushBlock()
        output.append(0)
    }
}
