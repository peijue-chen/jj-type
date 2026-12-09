//
//  ScrollStitcher.swift
//  jj-type
//
//  Incremental vertical stitcher for scrolling screenshots. Each new frame is
//  matched against the last SEEN frame by searching the content shift that
//  makes the overlap agree; the shifts accumulate into an absolute offset
//  against the last appended frame, so only the rows below the composite's
//  bottom edge are kept as a slice. Slices are composed into one bitmap at
//  the end.
//
//  Everything here is nonisolated and runs off the main actor: a pair match is
//  O(frameHeight² / 4) on sampled pixels, and composing a long capture is a
//  large bitmap allocation.
//
//  Sticky chrome (page header / floating footer inside the selection) is
//  excluded from the appended rows — it sits at the same viewport position in
//  every frame and would otherwise repeat down the whole image.
//

import AppKit
import CoreGraphics

nonisolated enum ScrollStitchUpdate {
    case firstFrame(totalPixelHeight: Int)
    case appended(rows: Int, totalPixelHeight: Int)
    case unchanged
    case scrolledBack
    /// No overlap with the previous frame: the user scrolled faster than the
    /// frame cadence can follow. The visible frame is appended anyway.
    case gap(rows: Int, totalPixelHeight: Int)
    case limitReached(totalPixelHeight: Int)
}

nonisolated final class ScrollStitcher {
    let pixelWidth: Int
    let frameHeight: Int
    let pointScale: CGFloat
    /// Cap keeps the composed bitmap + slices within a few hundred MB.
    let maxTotalPixelHeight: Int

    private(set) var totalPixelHeight = 0
    private(set) var sawGap = false
    private(set) var reachedLimit = false

    private var slices: [CGImage] = []

    /// One sampled frame plus where its viewport top sat relative to the last
    /// APPENDED frame's viewport top (0 = anchored, negative = above it).
    /// Matching only ever measures the shift BETWEEN two frames; these stored
    /// offsets turn that into an absolute position, so the stitcher always
    /// knows which rows sit below the composite's bottom edge. Without them a
    /// scroll back followed by a forward scroll re-appended already-captured
    /// rows, and a fling that skipped past the previous sample was accepted as
    /// brand-new content — both duplicated strips.
    private struct SeenFrame {
        let gray: [UInt8]
        let offset: Double
        /// Bottom sticky band measured while this frame was the current one of
        /// a pair (0 for the first frame). A band belongs to the PAIR, so the
        /// next pair may measure none — e.g. a large uniform region at the
        /// selection's bottom starts showing content. Comparing those old band
        /// rows against the new content dragged the overlap score under the
        /// accept gate, the frame fell through to the no-overlap branch and a
        /// whole strip was appended twice.
        let bandBottom: Int
    }

    /// Newest last. Older entries let a fling back (a per-tick shift beyond
    /// the search window) still be recognised against a frame it overlaps, so
    /// it is suppressed instead of appended again.
    private var recentFrames: [SeenFrame] = []
    private static let historyDepth = 8

    private var seen: SeenFrame? { recentFrames.last }

    /// Only trusted once real forward motion has been observed — the first
    /// hop starts near zero and is unambiguous, which is what anchors the
    /// prediction for everything after it.
    private var predictedForwardShift: Double? {
        lastShift > 1 ? lastShift : nil
    }

    /// Raw (unblurred) gray of the newest seen frame — band detection compares
    /// RAW rows: chrome rows are pixel-identical between frames, while the
    /// blurred copies bleed neighbouring content into the band's boundary rows
    /// and measure a band two rows short of the real one (the leftover sliver
    /// then repeats at every seam).
    private var seenRawGray: [UInt8]?

    /// Sample columns that carry scroll information for the CURRENT frame
    /// pair. Columns identical row-for-row at the same index are fixed chrome
    /// — a sticky right-hand TOC/sidebar column — and poison every shifted
    /// comparison: a Baidu Baike page's fixed sidebar added a constant row
    /// mismatch everywhere (matched fraction ~0.86-0.91, mean 2.4-5.9), and
    /// intermittently pushed frames past the mean gate into the no-overlap
    /// branch, which appended a whole duplicated viewport each misfire. Wide
    /// blank margins are excluded the same way (they discriminate no shift).
    /// `nil` = use every `sampleColumns` entry (no fixed columns detected).
    private var activeColumns: [Int]?

    /// Blurred gray of the composite's last ≤`duplicateWindow` rows. Guards
    /// the append cut: when the offset chain OVERestimates the scroll (an
    /// aliased history match, or the re-anchoring after a mid-video no-overlap
    /// guess), the rows about to be appended start with pixels that already
    /// sit above the composite's bottom edge — the duplicated strips found in
    /// the composed image ([2425, 2527) repeated at [2669, 2771) with a
    /// paragraph cut mid-glyph). Scrolled content continues ADJACENTLY, never
    /// repeats itself, so an exact probe match inside this window can only be
    /// a duplicate; the cut moves down to the true continuation.
    private var bottomGray: [UInt8] = []
    private static let duplicateWindow = 512
    private static let duplicateProbeRows = 40
    private static let duplicateMaxMean = 1.0

    private func note(_ gray: [UInt8], offset: Double, bandBottom: Int = 0) {
        recentFrames.append(SeenFrame(gray: gray, offset: offset, bandBottom: bandBottom))
        if recentFrames.count > Self.historyDepth {
            recentFrames.removeFirst(recentFrames.count - Self.historyDepth)
        }
    }

    /// The rows of the last appended slice (and where they sat in that frame).
    /// The next seam is fine-tuned against these ACTUAL composite rows: the
    /// chained fractional offset can drift a sub-row per seam, and a seam that
    /// starts a row or two too early shows as content "covering" the previous
    /// strip.
    private var tailGray: [UInt8]?
    private var tailRows: Range<Int> = 0..<0

    /// True while the composite's bottom edge still belongs to the FIRST
    /// frame. That append happened before any band could be measured, so a
    /// fixed footer in the selection entered the composite as if it were
    /// content; the first seam measures the band and trims those rows back
    /// off (`trimFirstSlice`).
    private var anchorIsFirstFrame = false

    /// Signed rows per sample of the last accepted frame-to-frame match.
    /// Scroll velocity is continuous, so this disambiguates the case that
    /// repeats content creates: tables / repeated lines make shifts a whole
    /// period apart score IDENTICALLY, and the old smallest-shift tie-break
    /// then duplicated (or skipped) whole lines at every seam.
    private var lastShift: Double = 0

    private var tick = 0

    /// Compact per-tick decisions, written to scroll.log when a session ends.
    /// A seam artifact visible in the composed image cannot be reproduced from
    /// the image alone — the wrong sticky band, a rejected shift or a seam
    /// snap only show in the numbers that produced the seam.
    private var traceLines: [String] = []
    private static let traceLimit = 600
    var decisionTrace: [String] { traceLines }

    private func logDecision(_ line: String) {
        traceLines.append(line)
        if traceLines.count > Self.traceLimit {
            traceLines.removeFirst(traceLines.count - Self.traceLimit)
        }
    }

    /// Tracks the composite's bottom pixels for `duplicateAdvance`.
    private func rememberBottom(_ gray: [UInt8], fromTop: Int, rows: Int) {
        let endRow = fromTop + rows
        let startRow = max(fromTop, endRow - Self.duplicateWindow)
        guard startRow < endRow, endRow * pixelWidth <= gray.count else { return }
        bottomGray.append(contentsOf: gray[(startRow * pixelWidth)..<(endRow * pixelWidth)])
        let keep = Self.duplicateWindow * pixelWidth
        if bottomGray.count > keep {
            bottomGray.removeFirst(bottomGray.count - keep)
        }
    }

    /// Rows the cut must move DOWN when the slice starting at `cut` would
    /// re-append content the composite already holds. The probe is the frame
    /// window at the cut, searched over every shift inside the bottom window:
    /// an exact match at shift `s` means the frame row `cut` already sits
    /// `count - s` rows above the composite's bottom edge, so the continuation
    /// actually begins that much lower. Requires an unambiguous best (a
    /// periodic tail ties many shifts and carries no evidence) and a textured
    /// probe (blank - blank matches everywhere).
    private func duplicateAdvance(gray: [UInt8], cut: Int) -> Int? {
        let probe = Self.duplicateProbeRows
        let count = bottomGray.count / pixelWidth
        guard cut + probe <= frameHeight, count >= probe + 16 else { return nil }
        let columns = comparisonColumns
        var lo = 255
        var hi = 0
        for row in cut..<(cut + probe) {
            let base = row * pixelWidth
            for column in columns {
                let value = Int(gray[base + column])
                if value < lo { lo = value }
                if value > hi { hi = value }
            }
        }
        guard hi - lo >= 24 else { return nil }
        var bestShift = -1
        var bestMean = Double.greatestFiniteMagnitude
        var secondMean = Double.greatestFiniteMagnitude
        for shift in 0...(count - probe) {
            var sum = 0
            for row in 0..<probe {
                sum += rowDifference(bottomGray, gray, rowA: shift + row, rowB: cut + row)
            }
            let mean = Double(sum) / Double(probe)
            if mean < bestMean {
                secondMean = bestMean
                bestMean = mean
                bestShift = shift
            } else if mean < secondMean {
                secondMean = mean
            }
            if bestMean == 0 { break }
        }
        guard bestShift >= 0, bestMean <= Self.duplicateMaxMean,
              secondMean - bestMean >= 0.5 else { return nil }
        let advanceBy = count - bestShift
        return advanceBy >= 1 ? advanceBy : nil
    }

    /// Sampled columns for row comparison — cheap and insensitive to per-pixel
    /// rendering noise (anti-aliasing, subpixel scroll offsets).
    private let sampleColumns: [Int]

    /// Comparison frames are vertically smoothed before matching. Trackpad
    /// scrolling renders at FRACTIONAL offsets, so two consecutive frames of
    /// the same text differ by half-pixel anti-aliasing on every glyph edge —
    /// raw row comparison then fails, the frame fell into the no-overlap
    /// branch and its whole content (old overlap included) was appended
    /// again: the duplicated strips users saw.
    private static let blurRadius = 2

    /// Per-row tolerance. Fractional matching leaves a couple of gray levels
    /// of residual (blend rounding, blur quantization), while a WRONG shift on
    /// textured content differs by tens — 12 keeps them apart.
    private static let rowMismatchLimit = 12
    private static let minMatchedFraction = 0.85
    /// Sparse pass only has to find a plausibly good candidate; the dense
    /// refinement is what accepts or rejects it. Keeping this strict used to
    /// discard correct peaks whose sparse score dipped under the bar.
    private static let sparseMinMatched = 0.6
    /// Scroll-back suppresses a frame entirely, so it needs near-perfect
    /// agreement — a coincidental partial overlap must not swallow content.
    /// The mean gate separates a true overlap (pixel-identical up to blending
    /// noise) from periodic content (tables, tiled backgrounds) that aligns
    /// ~98 % of rows at the wrong shift.
    private static let backwardMinMatched = 0.95
    private static let backwardMaxMean = 8.0
    /// Forward acceptance also caps the mean: 85 % matching rows with a huge
    /// residual (a big jump over repeating rows) is coincidence, not overlap.
    private static let forwardMaxMean = 6.0
    private static let unchangedMean = 0.8
    /// A playing video (or any in-place animation) changes every row inside
    /// its region at ANY shift, so its rows can never match — and when the
    /// region is large the matched fraction collapses below every gate and a
    /// perfectly scrolled frame pair falls into the no-overlap branch, which
    /// re-appended the whole viewport (observed: a 531-row video page frame
    /// appended twice, the duplicated video modules). When ALL mismatches form
    /// ONE contiguous band, score the remaining rows on their own: the band is
    /// animation, not evidence, and the rest of the frame still proves the
    /// shift. The exclusion is bounded (a wrong shift mismatches the WHOLE
    /// frame and is rejected), and the remaining rows face STRICTER gates than
    /// a plain match — they are the only evidence left.
    ///
    /// Row changes between two video frames are moderate, not huge: the
    /// vertical blur turns per-pixel noise into rows averaging in the 20s-40s.
    /// A 30-level start threshold measured only 4-7 of an 11-row band
    /// contiguous and the guard never fired; rows also flicker across any
    /// single threshold, so a run STARTS above animatedRowLimit and KEEPS
    /// GOING while rows stay above the much lower keep limit — the band comes
    /// out whole. The exclusion cap is high (85 %): a full-width player
    /// entering the viewport can own most of one tick's overlap, and the
    /// remaining text rows still pin the shift uniquely (matched fraction is
    /// contrast-weighted, so blank survivors cannot fake one).
    private static let animatedRowLimit = 24
    private static let animatedKeepLimit = 8
    private static let animatedMaxExcluded = 0.85
    private static let animatedMinMatched = 0.9

    init(pixelWidth: Int, frameHeight: Int, pointScale: CGFloat) {
        self.pixelWidth = pixelWidth
        self.frameHeight = frameHeight
        self.pointScale = pointScale

        let budget = 384_000_000 / max(1, pixelWidth * 4)
        self.maxTotalPixelHeight = min(20_000, max(2_000, budget))

        let sampleCount = 24
        if pixelWidth <= 1 {
            sampleColumns = [0]
        } else {
            sampleColumns = (0..<sampleCount).map {
                Int((CGFloat($0) / CGFloat(sampleCount - 1) * CGFloat(pixelWidth - 1)).rounded())
            }
        }
    }

    // MARK: - Ingest

    func append(_ image: CGImage) -> ScrollStitchUpdate {
        tick += 1
        guard let raw = ScrollGray.render(image), raw.count == pixelWidth * frameHeight else {
            return .unchanged
        }
        let gray = blurred(raw)
        let update = ingest(image, raw: raw, gray: gray)
        seenRawGray = raw
        return update
    }

    private func ingest(_ image: CGImage, raw: [UInt8], gray: [UInt8]) -> ScrollStitchUpdate {
        guard let seen else {
            note(gray, offset: 0)
            let rows = min(frameHeight, maxTotalPixelHeight)
            guard rows > 0, appendSlice(image, fromTop: 0, rows: rows) else { return .unchanged }
            rememberBottom(gray, fromTop: 0, rows: rows)
            tailGray = gray
            tailRows = 0..<rows
            anchorIsFirstFrame = true
            if rows < frameHeight { reachedLimit = true }
            logDecision("first #\(tick) w=\(pixelWidth) h=\(frameHeight) cap=\(maxTotalPixelHeight)")
            return .firstFrame(totalPixelHeight: totalPixelHeight)
        }

        // Static content: nothing scrolled, nothing to append. Compared with
        // the last SEEN frame — while the user sits scrolled back the anchored
        // frame differs, but the viewport is just as static.
        if meanDifference(seen.gray, gray, shift: 0, rowStep: max(1, frameHeight / 120)) < Self.unchangedMean {
            return .unchanged
        }

        // Sticky top band stays at the same index in both frames; excluding it
        // keeps a tall in-page header from vetoing an otherwise perfect match.
        let stickyTop = stickyBand(previous: seenRawGray, current: raw, fromTop: true)
        let stickyBottom = stickyBand(previous: seenRawGray, current: raw, fromTop: false)
        activeColumns = informativeColumns(previous: seenRawGray, current: raw)
        let minOverlap = max(32, frameHeight / 8)

        // A video update over a page that did not move: everything outside one
        // contiguous animated band is identical at the same index. Append
        // nothing — the whole-viewport append here was the duplication.
        if let animation = animationOnlyExclusion(previous: seen.gray, current: gray) {
            note(gray, offset: seen.offset, bandBottom: stickyBottom)
            logDecision(String(format: "anim #%d x=%.2f", tick, animation))
            return .scrolledBack
        }

        // Frame-to-frame relation: the common path while scrolling normally.
        if let match = bestForwardShift(previous: seen.gray,
                                        previousBand: seen.bandBottom,
                                        current: gray,
                                        stickyTop: stickyTop,
                                        stickyBottom: stickyBottom,
                                        minOverlap: minOverlap,
                                        prediction: predictedForwardShift) {
            lastShift = match.shift
            return advance(image, gray,
                           offset: seen.offset + match.shift,
                           stickyTop: stickyTop, stickyBottom: stickyBottom,
                           matchInfo: matchInfo(match))
        }
        // The user scrolled back up (or the rubber band snapped back): show
        // earlier content only, append nothing so the image never duplicates.
        if let shift = bestBackwardShift(previous: seen.gray,
                                         previousBand: seen.bandBottom,
                                         current: gray,
                                         stickyTop: stickyTop, stickyBottom: stickyBottom,
                                         minOverlap: minOverlap) {
            lastShift = -shift
            note(gray, offset: seen.offset - shift, bandBottom: stickyBottom)
            logDecision(String(format: "back #%d s=%.2f off=%.2f", tick, shift, seen.offset - shift))
            return .scrolledBack
        }

        // No relation to the immediately previous sample: a fling moves the
        // viewport beyond the search window between two ticks. A relation to
        // any recent frame still pins the absolute position, so a fling BACK
        // is suppressed instead of being appended as new content.
        for frame in recentFrames.dropLast().reversed() {
            if let match = bestForwardShift(previous: frame.gray,
                                            previousBand: frame.bandBottom,
                                            current: gray,
                                            stickyTop: stickyTop,
                                            stickyBottom: stickyBottom,
                                            minOverlap: minOverlap,
                                            prediction: predictedForwardShift) {
                lastShift = match.shift
                return advance(image, gray,
                               offset: frame.offset + match.shift,
                               stickyTop: stickyTop, stickyBottom: stickyBottom,
                               matchInfo: matchInfo(match) + " hist")
            }
            if let shift = bestBackwardShift(previous: frame.gray,
                                             previousBand: frame.bandBottom,
                                             current: gray,
                                             stickyTop: stickyTop, stickyBottom: stickyBottom,
                                             minOverlap: minOverlap) {
                lastShift = -shift
                note(gray, offset: frame.offset - shift, bandBottom: stickyBottom)
                logDecision(String(format: "back #%d s=%.2f off=%.2f hist", tick, shift, frame.offset - shift))
                return .scrolledBack
            }
        }

        // A pair dominated by identical top/bottom regions (a playing video or
        // an in-place carousel changed only the middle) is NOT new content: a
        // Baike video page scored sT=113 sB=102, failed to match on the
        // animated middle, and 142 already-captured rows were appended here —
        // the visible duplicated block.
        if stickyTop + stickyBottom >= frameHeight / 2 {
            note(gray, offset: seen.offset, bandBottom: stickyBottom)
            logDecision("skip #\(tick) sT=\(stickyTop) sB=\(stickyBottom) anim")
            return .scrolledBack
        }
        // The frame's top showing content the composite bottom already holds
        // is a duplicate of a captured region, not a jump: re-anchor at the
        // position the pixels prove and append nothing.
        if let advanceBy = duplicateAdvance(gray: gray, cut: stickyTop) {
            note(gray, offset: Double(tailRows.upperBound - advanceBy - stickyTop),
                 bandBottom: stickyBottom)
            logDecision("dup #\(tick) adj=+\(advanceBy) skip")
            return .scrolledBack
        }
        // Nothing overlaps: best effort — append what is visible, minus the
        // sticky bands, and flag the discontinuity so the HUD can warn.
        note(gray, offset: 0, bandBottom: stickyBottom)
        let start = stickyTop
        let end = max(start, frameHeight - stickyBottom)
        logDecision("nooverlap #\(tick) sT=\(stickyTop) sB=\(stickyBottom) rows=\(end - start)")
        return deliver(image, gray, fromTop: start, rows: end - start, isGap: true)
    }

    private func matchInfo(_ match: ShiftMatch) -> String {
        let base = String(format: "s=%.2f m=%.2f mean=%.2f", match.shift, match.matched, match.mean)
        return match.excluded > 0 ? base + String(format: " anim=%.2f", match.excluded) : base
    }

    /// Records the frame at its absolute offset and appends the rows below the
    /// composite's bottom edge. That edge is the row where the LAST append
    /// stopped (`tailRows.upperBound` — the frame height minus its sticky
    /// bottom band AT THAT TIME), never `frameHeight - stickyBottom` of the
    /// current frame: whenever a bottom band exists the two differ by the band
    /// height, and comparing the offset against the wrong edge dropped that
    /// many rows of real content at EVERY seam. The band can also flicker in
    /// height (a blank region at the selection's bottom is indistinguishable
    /// from chrome in a single frame pair), so the anchor's own edge is the
    /// only stable reference.
    private func advance(_ image: CGImage, _ gray: [UInt8],
                         offset: Double,
                         stickyTop: Int, stickyBottom: Int,
                         matchInfo: String) -> ScrollStitchUpdate {
        // Sub-row movement: nothing new; the offset keeps accumulating in the
        // history so the overlap is never lost.
        guard offset >= 1 else {
            note(gray, offset: offset, bandBottom: stickyBottom)
            return .scrolledBack
        }
        // First seam after the very first frame: if a bottom band is finally
        // measurable, those rows entered the composite as content but are
        // chrome — trim them and re-anchor before cutting this seam.
        if anchorIsFirstFrame, stickyBottom > 0 {
            trimFirstSlice(by: stickyBottom)
        }
        let anchorEnd = tailRows.upperBound
        let end = frameHeight - stickyBottom
        let nominalValue = Double(anchorEnd) - offset
        // The captured bottom sits at or above the viewport's first content
        // row: the content in between was never visible at any sample (a fling
        // past a viewport). Append what is visible and flag the gap.
        guard nominalValue > Double(stickyTop) else {
            note(gray, offset: 0, bandBottom: stickyBottom)
            logDecision(String(format: "gap #%d o=%.2f sT=%d sB=%d anchor=%d rows=%d",
                               tick, offset, stickyTop, stickyBottom, anchorEnd, max(0, end - stickyTop)))
            return deliver(image, gray, fromTop: stickyTop, rows: max(0, end - stickyTop), isGap: true)
        }
        // Where the seam lands: the nominal cut is the rounded offset, then
        // snapped to the row that best agrees with the composite's real tail —
        // the chained offset alone left a drifting sub-row error, and seams
        // that started early showed up as strips covering the previous strip.
        let nominal = Int(nominalValue.rounded())
        // Nothing new visible below the composite edge (the band grew, or the
        // step is sub-row against a band-padded edge): keep accumulating.
        guard nominal < end else {
            note(gray, offset: offset, bandBottom: stickyBottom)
            return .scrolledBack
        }
        // An offset that OVERestimates the scroll starts the slice on content
        // already above the composite's bottom — the duplication signature.
        // Move the cut down to the true continuation; when nothing is left
        // below the bottom, the frame is all old content: append nothing and
        // re-anchor at the position the pixels prove.
        var cut = nominal
        if let advanceBy = duplicateAdvance(gray: gray, cut: nominal) {
            cut += advanceBy
            logDecision(String(format: "dup #%d o=%.2f adj=+%d", tick, offset, advanceBy))
            guard cut < end else {
                note(gray, offset: offset - Double(advanceBy), bandBottom: stickyBottom)
                return .scrolledBack
            }
        }
        let start = alignedStart(nominal: cut, gray: gray,
                                 stickyTop: stickyTop, end: end)
        let rows = max(0, end - start)
        guard rows > 0 else {
            note(gray, offset: offset, bandBottom: stickyBottom)
            return .scrolledBack
        }
        note(gray, offset: 0, bandBottom: stickyBottom)
        logDecision(String(format: "fwd #%d o=%.2f sT=%d sB=%d anchor=%d nom=%d start=%d adj=%+d rows=%d %@",
                           tick, offset, stickyTop, stickyBottom, anchorEnd, nominal, start,
                           start - nominal, rows, matchInfo))
        return deliver(image, gray, fromTop: start, rows: rows, isGap: false)
    }

    /// Picks the integer row where the new slice starts by matching the
    /// composite's ACTUAL last rows (kept from the previous append) against
    /// the current frame, trying the nominal cut ±6 rows (±2 was too tight for
    /// the drift a long scroll-back chain accumulates). The chained fractional
    /// offset knows the position only to about a row; the composite tail is
    /// ground truth.
    ///
    /// A candidate may only override the nominal cut when MEANINGFULLY better
    /// (best mean ≥ 2 below the nominal mean). A slice tail is often blank
    /// margin (an editor scrolled past its last line): blank-vs-blank scores
    /// the same everywhere and its noise minimum used to move the cut to the
    /// ±6 window edge, re-appending or skipping a thin strip at the seam. With
    /// real text, a wrong cut is tens of gray levels off and the margin never
    /// blocks a genuine drift correction.
    private func alignedStart(nominal: Int, gray: [UInt8],
                              stickyTop: Int, end: Int) -> Int {
        guard let tailGray, tailRows.count >= 12 else { return nominal }
        let tailUpper = tailRows.upperBound
        let tailCount = min(48, tailRows.count)
        guard tailCount >= 12 else { return nominal }
        let lower = max(max(stickyTop + tailCount, nominal - 6), tailCount)
        let upper = min(max(lower, end - 1), nominal + 6)
        guard lower <= upper, lower <= nominal, nominal <= upper else { return nominal }

        func seamMean(_ candidate: Int) -> Double {
            let from = candidate - tailCount
            var sum = 0
            for index in 0..<tailCount {
                sum += rowDifference(tailGray, gray,
                                     rowA: tailUpper - tailCount + index,
                                     rowB: from + index)
            }
            return Double(sum) / Double(tailCount)
        }

        let nominalMean = seamMean(nominal)
        var bestStart = nominal
        var bestMean = nominalMean
        for candidate in lower...upper where candidate != nominal {
            let mean = seamMean(candidate)
            if mean < bestMean {
                bestMean = mean
                bestStart = candidate
            }
        }
        return bestMean + 2.0 <= nominalMean ? bestStart : nominal
    }

    /// Crops the manifest footer rows back off the FIRST slice. The first
    /// frame is appended before any band is measurable, so those rows sit in
    /// the composite as if they were content; reappending the next frame from
    /// that inflated anchor edge would lose the content positions they hid
    /// (it shows up immediately after the band in the next frame). Trimming
    /// restores the content-continuous invariant the offset chain relies on.
    private func trimFirstSlice(by rows: Int) {
        guard let slice = slices.first, slice.height > rows + 12,
              let cropped = slice.cropping(to: CGRect(x: 0, y: 0,
                                                      width: slice.width,
                                                      height: slice.height - rows)),
              let trimmed = Self.materialize(cropped) else { return }
        slices[0] = trimmed
        totalPixelHeight -= rows
        let drop = min(rows, bottomGray.count / pixelWidth)
        if drop > 0 { bottomGray.removeLast(drop * pixelWidth) }
        tailRows = 0..<trimmed.height
        logDecision("trim0 #\(tick) rows=\(rows) total=\(totalPixelHeight)")
    }

    private func deliver(_ image: CGImage, _ gray: [UInt8],
                         fromTop: Int, rows: Int, isGap: Bool) -> ScrollStitchUpdate {
        guard rows > 0 else { return .unchanged }
        if rows > maxTotalPixelHeight - totalPixelHeight {
            let usable = maxTotalPixelHeight - totalPixelHeight
            if usable <= 0 { reachedLimit = true; return .limitReached(totalPixelHeight: totalPixelHeight) }
            if appendSlice(image, fromTop: fromTop, rows: usable) {
                rememberBottom(gray, fromTop: fromTop, rows: usable)
                tailGray = gray
                tailRows = fromTop..<(fromTop + usable)
                anchorIsFirstFrame = false
            }
            reachedLimit = true
            return .limitReached(totalPixelHeight: totalPixelHeight)
        }
        guard appendSlice(image, fromTop: fromTop, rows: rows) else { return .unchanged }
        rememberBottom(gray, fromTop: fromTop, rows: rows)
        tailGray = gray
        tailRows = fromTop..<(fromTop + rows)
        anchorIsFirstFrame = false
        if isGap {
            sawGap = true
            return .gap(rows: rows, totalPixelHeight: totalPixelHeight)
        }
        return .appended(rows: rows, totalPixelHeight: totalPixelHeight)
    }

    // MARK: - Matching

    private struct ShiftMatch {
        /// May be fractional: the compositor renders a trackpad scroll by
        /// resampling the page layer at a sub-pixel offset, so consecutive
        /// frames differ by a blend of two content rows. Whole-row matching
        /// failed on every mid-inertia frame and pushed it into the
        /// no-overlap branch, which re-appended already-captured rows — the
        /// duplicated strips. Matching therefore interpolates rows at a
        /// fractional position.
        let shift: Double
        let matched: Double
        let mean: Double
        /// Fraction of the compared rows dropped as one contiguous animated
        /// band (see animatedRowLimit). Zero for a plain match; `matched` and
        /// `mean` then describe only the surviving rows.
        var excluded: Double = 0
    }

    /// Re-scores a candidate after dropping its single worst contiguous band
    /// of genuinely-changed rows (a playing video). Returns nil unless the
    /// surviving rows agree near-perfectly and carry real evidence.
    private func animatedBandScore(shift: Double,
                                   diffs: [Double],
                                   weights: [Double]) -> ShiftMatch? {
        guard diffs.count >= 16 else { return nil }
        var totalWeight = 0.0
        for weight in weights { totalWeight += weight }
        guard totalWeight > 0 else { return nil }

        var bestStart = 0
        var bestEnd = 0
        var bestWeight = 0.0
        var runStart = -1
        var runWeight = 0.0
        for index in diffs.indices {
            let diff = diffs[index]
            if runStart < 0 {
                if diff > Double(Self.animatedRowLimit) {
                    runStart = index
                    runWeight = weights[index]
                }
            } else if diff > Double(Self.animatedKeepLimit) {
                runWeight += weights[index]
            } else {
                if runWeight > bestWeight {
                    bestWeight = runWeight
                    bestStart = runStart
                    bestEnd = index
                }
                runStart = -1
            }
        }
        if runStart >= 0, runWeight > bestWeight {
            bestWeight = runWeight
            bestStart = runStart
            bestEnd = diffs.count
        }
        guard bestWeight > 0 else { return nil }
        // Rows flicker across the start threshold (blur pulls boundary rows
        // under it), leaving matched-diff rows stranded just outside the run —
        // they then count as UNMATCHED survivors and sink the match. Absorb
        // every neighbour still above the keep limit.
        while bestStart > 0, diffs[bestStart - 1] > Double(Self.animatedKeepLimit) {
            bestStart -= 1
            bestWeight += weights[bestStart]
        }
        while bestEnd < diffs.count, diffs[bestEnd] > Double(Self.animatedKeepLimit) {
            bestWeight += weights[bestEnd]
            bestEnd += 1
        }
        let excluded = bestWeight / totalWeight
        guard excluded <= Self.animatedMaxExcluded else { return nil }

        var matchedWeight = 0.0
        var sum = 0.0
        var compared = 0
        for index in diffs.indices where index < bestStart || index >= bestEnd {
            sum += diffs[index]
            compared += 1
            if diffs[index] <= Double(Self.rowMismatchLimit) { matchedWeight += weights[index] }
        }
        let remainingWeight = totalWeight - bestWeight
        // The sparse pass has only ~27 samples, so a big band can leave a
        // handful of survivors — enough to rank the candidate, and the dense
        // refinement re-checks it on every row. Dense calls own ~400 rows and
        // keep the stricter tenth.
        guard compared >= max(4, diffs.count / 10),
              remainingWeight >= 0.15 * totalWeight else { return nil }
        let matched = matchedWeight / remainingWeight
        let mean = sum / Double(compared)
        guard matched >= Self.animatedMinMatched, mean <= Self.forwardMaxMean else { return nil }
        return ShiftMatch(shift: shift, matched: matched, mean: mean, excluded: excluded)
    }

    /// Plain score first; the animated-band fallback only steps in when the
    /// plain score would not satisfy ANY acceptance gate (forward's looser
    /// mean or backward's looser fraction), so frames without a big animated
    /// region score exactly as before.
    private func combinedShiftMatch(shift: Double,
                                    diffs: [Double],
                                    weights: [Double]) -> ShiftMatch? {
        guard !diffs.isEmpty else { return nil }
        var weightSum = 0.0
        var matchedWeight = 0.0
        var sum = 0.0
        for index in diffs.indices {
            weightSum += weights[index]
            sum += diffs[index]
            if diffs[index] <= Double(Self.rowMismatchLimit) { matchedWeight += weights[index] }
        }
        guard weightSum > 0 else { return nil }
        let plain = ShiftMatch(shift: shift,
                               matched: matchedWeight / weightSum,
                               mean: sum / Double(diffs.count))
        if plain.matched >= Self.minMatchedFraction, plain.mean <= Self.backwardMaxMean {
            return plain
        }
        return animatedBandScore(shift: shift, diffs: diffs, weights: weights) ?? plain
    }

    /// Same-index change confined to ONE interior band while everything else
    /// is pixel-identical: a playing video over a page that did NOT scroll.
    /// The `unchangedMean` shortcut cannot see this (the video alone lifts the
    /// frame mean way past 0.8), so without this check a paused page whose
    /// video updated between two ticks fell all the way into the no-overlap
    /// branch and re-appended the whole viewport. A real scroll also breaks
    /// the rows outside the band, so it can never pass.
    private func animationOnlyExclusion(previous: [UInt8], current: [UInt8]) -> Double? {
        let first = Self.blurRadius
        let last = frameHeight - 2 - Self.blurRadius
        guard last - first >= 32 else { return nil }
        var diffs: [Double] = []
        var weights: [Double] = []
        var totalWeight = 0.0
        for y in first...last {
            let sample = weightedRowDifference(previous, current,
                                               rowA: y, fraction: 0, rowB: y)
            diffs.append(sample.diff)
            weights.append(sample.weight)
            totalWeight += sample.weight
        }
        guard totalWeight > 0 else { return nil }

        var bandStart = 0
        var bandEnd = 0
        var bandWeight = 0.0
        var runStart = -1
        var runWeight = 0.0
        for index in diffs.indices {
            let diff = diffs[index]
            if runStart < 0 {
                if diff > Double(Self.animatedRowLimit) {
                    runStart = index
                    runWeight = weights[index]
                }
            } else if diff > Double(Self.animatedKeepLimit) {
                runWeight += weights[index]
            } else {
                if runWeight > bandWeight {
                    bandWeight = runWeight
                    bandStart = runStart
                    bandEnd = index
                }
                runStart = -1
            }
        }
        if runStart >= 0, runWeight > bandWeight {
            bandWeight = runWeight
            bandStart = runStart
            bandEnd = diffs.count
        }
        guard bandWeight > 0 else { return nil }
        while bandStart > 0, diffs[bandStart - 1] > Double(Self.animatedKeepLimit) {
            bandStart -= 1
            bandWeight += weights[bandStart]
        }
        while bandEnd < diffs.count, diffs[bandEnd] > Double(Self.animatedKeepLimit) {
            bandWeight += weights[bandEnd]
            bandEnd += 1
        }
        guard bandStart > 8, bandEnd < diffs.count - 8 else { return nil }
        let excluded = bandWeight / totalWeight
        guard excluded >= 0.05, excluded <= 0.9 else { return nil }

        var matchedWeight = 0.0
        var sum = 0.0
        var compared = 0
        for index in diffs.indices where index < bandStart || index >= bandEnd {
            sum += diffs[index]
            compared += 1
            if diffs[index] <= Double(Self.rowMismatchLimit) { matchedWeight += weights[index] }
        }
        let remainingWeight = totalWeight - bandWeight
        guard compared >= 16, remainingWeight >= 0.1 * totalWeight else { return nil }
        guard matchedWeight / remainingWeight >= 0.95,
              sum / Double(compared) <= 1.5 else { return nil }
        return excluded
    }

    /// Finds the content shift s such that current[y] ≈ previous[y + s]
    /// (content scrolled up by s), where s may be fractional.
    ///
    /// Two stages: every half-pixel shift is probed on a sparse row set, then
    /// the peak is verified densely so a noisy sparse score cannot win. The
    /// sparse rows are sampled INSIDE the shifted overlap window: near the
    /// maximum shift only the top band overlaps, and probes spread over the
    /// whole frame all fall outside it — a 200 px step on a 300 px frame was
    /// rejected outright that way, fell into the no-overlap branch and
    /// duplicated a full strip.
    private func bestForwardShift(previous: [UInt8],
                                  previousBand: Int,
                                  current: [UInt8],
                                  stickyTop: Int,
                                  stickyBottom: Int,
                                  minOverlap: Int,
                                  prediction: Double? = nil) -> ShiftMatch? {
        let maxShift = frameHeight - minOverlap
        guard maxShift >= 2 else { return nil }
        let contentEnd = frameHeight - stickyBottom
        let firstY = max(stickyTop, Self.blurRadius)
        // Rows of the PREVIOUS frame that were its sticky bottom band are not
        // content and must not enter the overlap score (see SeenFrame).
        let previousEnd = frameHeight - previousBand

        var best = ShiftMatch(shift: 0, matched: 0, mean: .greatestFiniteMagnitude)
        for step in 1...(maxShift * 2) {
            let shift = Double(step) / 2
            let whole = Int(shift)
            let fraction = shift - Double(whole)
            let lastY = min(min(frameHeight - 2 - Self.blurRadius - whole, contentEnd - 2 - whole),
                            previousEnd - 2 - whole)
            guard lastY - firstY + 1 >= 12 else { continue }
            let rowStep = max(1, (lastY - firstY + 1) / 24)
            var diffs: [Double] = []
            var weights: [Double] = []
            var y = firstY
            while y <= lastY {
                let sample = weightedRowDifference(previous, current,
                                                   rowA: y + whole,
                                                   fraction: fraction,
                                                   rowB: y)
                diffs.append(sample.diff)
                weights.append(sample.weight)
                y += rowStep
            }
            guard diffs.count >= 12,
                  let score = combinedShiftMatch(shift: shift, diffs: diffs, weights: weights) else { continue }
            if isBetter(score, than: best, prediction: prediction) {
                best = score
            }
        }
        guard best.shift > 0, best.matched >= Self.sparseMinMatched else { return nil }

        // Refine at 0.1-row resolution around the coarse peak.
        var refined = best
        for delta in -5...5 where delta != 0 {
            let candidate = best.shift + Double(delta) / 10
            guard candidate >= 0.1, candidate <= Double(maxShift) else { continue }
            guard let score = evaluate(previous: previous, previousBand: previousBand,
                                       current: current,
                                       shift: candidate, stickyTop: stickyTop,
                                       stickyBottom: stickyBottom, rowStep: 1) else { continue }
            if isBetter(score, than: refined, prediction: prediction) {
                refined = score
            }
        }
        if refined.excluded > 0 {
            guard refined.matched >= Self.animatedMinMatched,
                  refined.mean <= Self.forwardMaxMean else { return nil }
        } else {
            guard refined.matched >= Self.minMatchedFraction,
                  refined.mean <= Self.forwardMaxMean else { return nil }
        }
        return refined
    }

    private func isBetter(_ candidate: ShiftMatch, than best: ShiftMatch,
                          prediction: Double? = nil) -> Bool {
        if candidate.matched > best.matched + 0.02 { return true }
        guard abs(candidate.matched - best.matched) <= 0.02 else { return false }
        if candidate.mean < best.mean - 0.5 { return true }
        guard abs(candidate.mean - best.mean) <= 0.5 else { return false }
        // Repetitive content (tables, repeated lines) ties on shifts a whole
        // period apart. With a velocity prediction the candidate nearest it is
        // the true one; without one fall back to the smallest shift.
        if let prediction {
            return abs(candidate.shift - prediction) < abs(best.shift - prediction)
        }
        return candidate.shift < best.shift
    }

    private func evaluate(previous: [UInt8],
                          previousBand: Int,
                          current: [UInt8],
                          shift: Double,
                          stickyTop: Int,
                          stickyBottom: Int,
                          rowStep: Int) -> ShiftMatch? {
        let whole = Int(shift)
        let fraction = shift - Double(whole)
        let contentEnd = frameHeight - stickyBottom
        let previousEnd = frameHeight - previousBand

        var diffs: [Double] = []
        var weights: [Double] = []
        var y = max(stickyTop, Self.blurRadius)
        while y + whole <= frameHeight - 2 - Self.blurRadius,
              y + whole < previousEnd,
              y + whole + 1 < contentEnd {
            let sample = weightedRowDifference(previous, current,
                                               rowA: y + whole,
                                               fraction: fraction,
                                               rowB: y)
            diffs.append(sample.diff)
            weights.append(sample.weight)
            y += rowStep
        }
        guard diffs.count >= 16 else { return nil }
        return combinedShiftMatch(shift: shift, diffs: diffs, weights: weights)
    }

    /// Finds the shift s at which current shows content that sat ABOVE the
    /// previous frame (the user scrolled back up): previous[y] ≈ current[y + s].
    /// Returns the shift so the caller can move its absolute offset; the frame
    /// is only suppressed when the agreement is near-perfect (see the
    /// threshold notes above).
    private func bestBackwardShift(previous: [UInt8],
                                   previousBand: Int,
                                   current: [UInt8],
                                   stickyTop: Int,
                                   stickyBottom: Int,
                                   minOverlap: Int) -> Double? {
        let maxShift = frameHeight - minOverlap
        guard maxShift >= 2 else { return nil }
        let contentEnd = frameHeight - stickyBottom
        let firstY = max(stickyTop, Self.blurRadius)
        let previousEnd = frameHeight - previousBand

        var best = ShiftMatch(shift: 0, matched: 0, mean: .greatestFiniteMagnitude)
        for step in 1...(maxShift * 2) {
            let shift = Double(step) / 2
            let whole = Int(shift)
            let fraction = shift - Double(whole)
            let lastY = min(min(frameHeight - 2 - Self.blurRadius - whole, contentEnd - 2 - whole),
                            previousEnd - 2)
            guard lastY - firstY + 1 >= 12 else { continue }
            let rowStep = max(1, (lastY - firstY + 1) / 24)
            var diffs: [Double] = []
            var weights: [Double] = []
            var y = firstY
            while y <= lastY {
                let sample = weightedRowDifference(current, previous,
                                                   rowA: y + whole,
                                                   fraction: fraction,
                                                   rowB: y)
                diffs.append(sample.diff)
                weights.append(sample.weight)
                y += rowStep
            }
            guard diffs.count >= 12,
                  let score = combinedShiftMatch(shift: shift, diffs: diffs, weights: weights) else { continue }
            if isBetter(score, than: best) {
                best = score
            }
        }
        guard best.shift > 0, best.matched >= Self.sparseMinMatched else { return nil }

        // Refine at 0.1-row resolution: suppressing a frame every 170 ms while
        // the user scroll-browses mostly goes through this path, and the shift
        // feeds the absolute offset chain, so precision matters.
        var refined = best
        for delta in -5...5 where delta != 0 {
            let candidate = best.shift + Double(delta) / 10
            guard candidate >= 0.1, candidate <= Double(maxShift) else { continue }
            guard let score = evaluateBackward(previous: previous, previousBand: previousBand,
                                               current: current,
                                               shift: candidate, stickyTop: stickyTop,
                                               stickyBottom: stickyBottom) else { continue }
            if isBetter(score, than: refined) {
                refined = score
            }
        }
        if refined.excluded > 0 {
            guard refined.matched >= Self.animatedMinMatched,
                  refined.mean <= Self.forwardMaxMean else { return nil }
        } else {
            guard refined.matched >= Self.backwardMinMatched,
                  refined.mean <= Self.backwardMaxMean else { return nil }
        }
        return refined.shift
    }

    /// previous[y] vs current[y + shift]; interpolated on the CURRENT frame
    /// because a captured row is a blend of two content rows.
    private func evaluateBackward(previous: [UInt8],
                                  previousBand: Int,
                                  current: [UInt8],
                                  shift: Double,
                                  stickyTop: Int,
                                  stickyBottom: Int) -> ShiftMatch? {
        let whole = Int(shift)
        let fraction = shift - Double(whole)
        let contentEnd = frameHeight - stickyBottom
        let previousEnd = frameHeight - previousBand

        var diffs: [Double] = []
        var weights: [Double] = []
        var y = max(stickyTop, Self.blurRadius)
        while y + whole <= frameHeight - 2 - Self.blurRadius,
              y + whole + 1 < contentEnd,
              y < previousEnd {
            let sample = weightedRowDifference(current, previous,
                                               rowA: y + whole,
                                               fraction: fraction,
                                               rowB: y)
            diffs.append(sample.diff)
            weights.append(sample.weight)
            y += 1
        }
        guard diffs.count >= 12 else { return nil }
        return combinedShiftMatch(shift: shift, diffs: diffs, weights: weights)
    }

    /// Length of the identical band at the top or bottom of both frames — the
    /// signature of sticky chrome. Requires 8+ contiguous rows, capped at a
    /// third of the frame so real (slow) scrolling content is never mistaken
    /// for it. Measured on RAW rows: identical chrome is pixel-identical, and
    /// the blurred copies bleed content into the boundary rows (a 40-row
    /// footer measured 38 and its leftover sliver repeated at every seam).
    /// Columns whose values barely move between the two frames are fixed
    /// chrome (or blank margin): comparing them at any shifted offset only
    /// adds noise. Whole-row band detection runs on ALL columns before this,
    /// so a fixed column can never hide a band.
    private func informativeColumns(previous: [UInt8]?, current: [UInt8]) -> [Int]? {
        guard let previous, previous.count == current.count else { return nil }
        let rowStep = max(1, frameHeight / 48)
        let dynamic = sampleColumns.filter { column in
            var sum = 0
            var compared = 0
            var y = 0
            while y < frameHeight {
                sum += abs(Int(previous[y * pixelWidth + column]) - Int(current[y * pixelWidth + column]))
                compared += 1
                y += rowStep
            }
            return Double(sum) / Double(max(1, compared)) > 1.5
        }
        guard dynamic.count >= 6, dynamic.count < sampleColumns.count else { return nil }
        return dynamic
    }

    private func stickyBand(previous: [UInt8]?, current: [UInt8], fromTop: Bool) -> Int {
        guard let previous, previous.count == current.count else { return 0 }
        let limit = min(frameHeight / 3, 260)
        guard limit >= 8 else { return 0 }
        var band = 0
        while band < limit {
            let row = fromTop ? band : frameHeight - 1 - band
            guard rowDifference(previous, current, rowA: row, rowB: row) <= 6 else { break }
            band += 1
        }
        return band >= 8 ? band : 0
    }

    /// Box-averages the vertical neighbourhood (edge-clamped) of every sampled
    /// column. Only the sample columns are filled — every comparison goes
    /// through `rowDifference`, which reads nothing else.
    private func blurred(_ gray: [UInt8]) -> [UInt8] {
        let radius = Self.blurRadius
        guard radius > 0, frameHeight > radius * 2 else { return gray }
        var out = [UInt8](repeating: 0, count: gray.count)
        let span = radius * 2 + 1
        let top = 0
        let bottom = frameHeight - 1
        for column in sampleColumns {
            var sum = 0
            for offset in -radius...radius {
                let row = min(max(offset, top), bottom)
                sum += Int(gray[row * pixelWidth + column])
            }
            out[column] = UInt8((sum + span / 2) / span)
            for y in 1..<frameHeight {
                let added = min(y + radius, bottom)
                let removed = min(max(y - radius - 1, top), bottom)
                sum += Int(gray[added * pixelWidth + column])
                sum -= Int(gray[removed * pixelWidth + column])
                out[y * pixelWidth + column] = UInt8((sum + span / 2) / span)
            }
        }
        return out
    }

    private func meanDifference(_ a: [UInt8], _ b: [UInt8], shift: Int, rowStep: Int) -> Double {
        let end = frameHeight - shift
        guard end > 0 else { return .greatestFiniteMagnitude }
        var compared = 0
        var sum = 0
        var y = 0
        while y < end {
            sum += rowDifference(a, b, rowA: y + shift, rowB: y)
            compared += 1
            y += rowStep
        }
        return compared > 0 ? Double(sum) / Double(compared) : .greatestFiniteMagnitude
    }

    @inline(__always)
    private var comparisonColumns: [Int] { activeColumns ?? sampleColumns }

    @inline(__always)
    private func rowDifference(_ a: [UInt8], _ b: [UInt8], rowA: Int, rowB: Int) -> Int {
        let baseA = rowA * pixelWidth
        let baseB = rowB * pixelWidth
        let columns = comparisonColumns
        var sum = 0
        for column in columns {
            sum += abs(Int(a[baseA + column]) - Int(b[baseB + column]))
        }
        return sum / columns.count
    }

    /// Row difference against row `rowA + fraction` (linear interpolation
    /// between two adjacent rows of `a`), which is exactly how a fractional
    /// scroll offset shows up in a captured frame — plus a contrast weight.
    /// The weight applies to the MATCHED FRACTION only: blank rows (margins,
    /// empty background) constrain the shift not at all, and letting them vote
    /// equally flattened the score peak — on sparse text a several-row range
    /// of shifts tied, the tie-break picked the smallest, and every seam
    /// duplicated a thin band. The MEAN stays unweighted: blending residuals
    /// scale with content contrast, and a weighted mean would make the accept
    /// gates depend on how contrasty the page happens to be (it rejected a
    /// true fractional shift outright at 6.2).
    @inline(__always)
    private func weightedRowDifference(_ a: [UInt8], _ b: [UInt8],
                                       rowA: Int, fraction: Double,
                                       rowB: Int) -> (diff: Double, weight: Double) {
        let baseA0 = rowA * pixelWidth
        let baseA1 = (rowA + 1) * pixelWidth
        let baseB = rowB * pixelWidth
        let columns = comparisonColumns
        var sum = 0.0
        var minB = 255
        var maxB = 0
        for column in columns {
            let top = Double(a[baseA0 + column])
            let bottom = Double(a[baseA1 + column])
            sum += abs(top + (bottom - top) * fraction - Double(b[baseB + column]))
            let value = Int(b[baseB + column])
            if value < minB { minB = value }
            if value > maxB { maxB = value }
        }
        return (sum / Double(columns.count),
                Double(max(1, maxB - minB)))
    }

    // MARK: - Slices & composition

    private func appendSlice(_ image: CGImage, fromTop: Int, rows: Int) -> Bool {
        guard rows > 0, fromTop >= 0, fromTop + rows <= image.height else { return false }
        let rect = CGRect(x: 0, y: fromTop, width: pixelWidth, height: rows)
        guard let cropped = image.cropping(to: rect),
              let slice = Self.materialize(cropped) else { return false }
        slices.append(slice)
        totalPixelHeight += rows
        return true
    }

    /// cropping(to:) may keep the whole frame's backing store alive; copying
    /// each slice into its own bitmap bounds memory to the kept pixels and
    /// normalizes the format for the final composition.
    private static func materialize(_ image: CGImage) -> CGImage? {
        guard let context = makeContext(width: image.width, height: image.height) else { return nil }
        context.interpolationQuality = .none
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        return context.makeImage()
    }

    private static func makeContext(width: Int, height: Int) -> CGContext? {
        CGContext(data: nil,
                  width: width,
                  height: height,
                  bitsPerComponent: 8,
                  bytesPerRow: 0,
                  space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
                  bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue
                      | CGBitmapInfo.byteOrder32Little.rawValue)
    }

    /// Composes the slices top-to-bottom. Both CGImage and CGContext map the
    /// first row to the top of the drawn rect, so drawing from y = totalHeight
    /// downwards keeps the visual order.
    func compose() -> CGImage? {
        guard !slices.isEmpty, totalPixelHeight > 0,
              let context = Self.makeContext(width: pixelWidth, height: totalPixelHeight) else { return nil }
        context.interpolationQuality = .none
        var y = totalPixelHeight
        for slice in slices {
            y -= slice.height
            context.draw(slice, in: CGRect(x: 0, y: y, width: pixelWidth, height: slice.height))
        }
        return context.makeImage()
    }
}

/// Full-resolution grayscale copy of a frame (row 0 = top row) for matching.
///
/// Luma is computed from the sRGB-ENCODED bytes, deliberately with no color
/// management: the compositor renders a fractional scroll by filtering the
/// layer's encoded values, so a frame pixel is a linear blend of two encoded
/// content pixels. A DeviceGray context converts through linear light, which
/// makes `gray(mix(a,b)) ≠ mix(gray(a),gray(b))` by several levels on every
/// glyph edge — fractional matching could then never score a clean overlap.
nonisolated enum ScrollGray {
    static func render(_ image: CGImage) -> [UInt8]? {
        let width = image.width
        let height = image.height
        guard width > 0, height > 0 else { return nil }
        guard let context = CGContext(data: nil,
                                      width: width,
                                      height: height,
                                      bitsPerComponent: 8,
                                      bytesPerRow: width * 4,
                                      space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue
                                          | CGBitmapInfo.byteOrder32Little.rawValue) else { return nil }
        context.interpolationQuality = .none
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        guard let base = context.data else { return nil }
        let pixels = base.assumingMemoryBound(to: UInt8.self)
        var gray = [UInt8](repeating: 0, count: width * height)
        for index in 0..<(width * height) {
            let offset = index * 4
            let blue = Int(pixels[offset])
            let green = Int(pixels[offset + 1])
            let red = Int(pixels[offset + 2])
            gray[index] = UInt8((red * 299 + green * 587 + blue * 114) / 1000)
        }
        return gray
    }
}
