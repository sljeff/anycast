import UIKit
import Testing
@testable import AnycastKit
@testable import Anycast

/// Contiguous multi-line transcript selection: 1–8 selectable lines,
/// expand/contract taps, gap skipping, draggable handle resizing, document
/// rebuild remapping, and inclusive kept-line coverage.
@MainActor
struct TranscriptSelectionRangeTests {

    private static func makeLines(_ count: Int, step: Int = 1_000) -> [LyricLine] {
        (0..<count).map { index in
            LyricLine(
                startMilliseconds: index * step,
                text: "Line \(index)",
                translation: nil
            )
        }
    }

    @Test("Tap expands contiguously, caps at 8 toward the tapped end, and contracts boundaries")
    func tapMathExpandContractAndCap() {
        let lines = Self.makeLines(12)

        let initial = LyricsSelectionMath.tap(at: 2, current: nil, lines: lines)
        #expect(initial == .init(range: 2...2, didHitLimit: false))

        let expanded = LyricsSelectionMath.tap(at: 5, current: 2...2, lines: lines)
        #expect(expanded == .init(range: 2...5, didHitLimit: false))

        // Tapping the upper boundary contracts by one selectable line.
        let contractUpper = LyricsSelectionMath.tap(at: 5, current: 2...5, lines: lines)
        #expect(contractUpper == .init(range: 2...4, didHitLimit: false))

        // Tapping the lower boundary contracts by one selectable line.
        let contractLower = LyricsSelectionMath.tap(at: 2, current: 2...4, lines: lines)
        #expect(contractLower == .init(range: 3...4, didHitLimit: false))

        // Tapping an interior line trims the upper end to it.
        let trimInterior = LyricsSelectionMath.tap(at: 3, current: 1...5, lines: lines)
        #expect(trimInterior == .init(range: 1...3, didHitLimit: false))

        // Tapping the sole selected line clears.
        let clearSole = LyricsSelectionMath.tap(at: 4, current: 4...4, lines: lines)
        #expect(clearSole == .init(range: nil, didHitLimit: false))

        // Expanding downward past 8 selectable lines clamps toward the tap.
        let capDown = LyricsSelectionMath.tap(at: 9, current: 0...3, lines: lines)
        #expect(capDown == .init(range: 0...7, didHitLimit: true))
        #expect(LyricsSelectionMath.selectableCount(in: capDown.range!, lines: lines) == 8)

        // Expanding upward from line 8 toward line 0 keeps the 8 nearest the
        // existing range (1...8), reporting the cap.
        let capUp = LyricsSelectionMath.tap(at: 0, current: 8...8, lines: lines)
        #expect(capUp == .init(range: 1...8, didHitLimit: true))
        #expect(LyricsSelectionMath.selectableCount(in: capUp.range!, lines: lines) == 8)
    }

    @Test("Gap and blank spacer rows are skipped in counts and range endpoints")
    func gapSkipping() {
        let lines = [
            LyricLine(startMilliseconds: 0, text: "One", translation: nil),
            LyricLine(startMilliseconds: 500, text: "···", translation: nil, isUntranscribedGap: true, gapIndex: 0),
            LyricLine(startMilliseconds: 1_000, text: "Two", translation: nil),
            LyricLine(startMilliseconds: 1_500, text: "", translation: nil),
            LyricLine(startMilliseconds: 2_000, text: "Three", translation: nil),
            LyricLine(startMilliseconds: 2_500, text: "···", translation: nil, isUntranscribedGap: true, gapIndex: 1),
            LyricLine(startMilliseconds: 3_000, text: "Four", translation: nil),
        ]

        let first = LyricsSelectionMath.tap(at: 0, current: nil, lines: lines)
        #expect(first == .init(range: 0...0, didHitLimit: false))

        let expanded = LyricsSelectionMath.tap(at: 6, current: 0...0, lines: lines)
        #expect(expanded == .init(range: 0...6, didHitLimit: false))
        #expect(LyricsSelectionMath.selectableIndices(in: 0...6, lines: lines) == [0, 2, 4, 6])
        #expect(LyricsSelectionMath.selectableCount(in: 0...6, lines: lines) == 4)

        // Contracting from the lower boundary skips the gap and lands on 2.
        let contracted = LyricsSelectionMath.tap(at: 0, current: 0...6, lines: lines)
        #expect(contracted == .init(range: 2...6, didHitLimit: false))

        // Tapping a gap leaves the current range untouched.
        let gapTap = LyricsSelectionMath.tap(at: 1, current: 2...6, lines: lines)
        #expect(gapTap == .init(range: 2...6, didHitLimit: false))

        // A blank (non-gap) spacer is not selectable; tapping clears.
        let blankTap = LyricsSelectionMath.tap(at: 3, current: 2...6, lines: lines)
        #expect(blankTap == .init(range: nil, didHitLimit: false))

        // Eight-line cap counts selectable lines only, never gaps.
        var gapped: [LyricLine] = []
        for index in 0..<10 {
            gapped.append(LyricLine(startMilliseconds: index * 1_000, text: "S\(index)", translation: nil))
            gapped.append(LyricLine(
                startMilliseconds: index * 1_000 + 500, text: "···", translation: nil,
                isUntranscribedGap: true, gapIndex: index
            ))
        }
        let capped = LyricsSelectionMath.tap(at: 18, current: 0...0, lines: gapped)
        #expect(capped.didHitLimit)
        #expect(LyricsSelectionMath.selectableCount(in: capped.range!, lines: gapped) == 8)
        #expect(LyricsSelectionMath.isSelectable(gapped[capped.range!.lowerBound]))
        #expect(LyricsSelectionMath.isSelectable(gapped[capped.range!.upperBound]))
    }

    @Test("Handle resizing moves one edge, skips gaps, and respects the 8-line cap")
    func resizeMath() {
        let lines = Self.makeLines(14)
        #expect(LyricsSelectionMath.resize(2...4, edge: .bottom, to: 6, lines: lines) == 2...6)
        #expect(LyricsSelectionMath.resize(2...4, edge: .top, to: 0, lines: lines) == 0...4)
        #expect(LyricsSelectionMath.resize(2...4, edge: .top, to: 9, lines: lines) == 2...4)

        let cappedBottom = LyricsSelectionMath.resize(2...3, edge: .bottom, to: 12, lines: lines)
        #expect(cappedBottom == 2...9)
        #expect(cappedBottom.map { LyricsSelectionMath.selectableCount(in: $0, lines: lines) } == 8)

        let cappedTop = LyricsSelectionMath.resize(9...10, edge: .top, to: 0, lines: lines)
        #expect(cappedTop == 3...10)
        #expect(cappedTop.map { LyricsSelectionMath.selectableCount(in: $0, lines: lines) } == 8)

        let gapped = [
            LyricLine(startMilliseconds: 0, text: "One", translation: nil),
            LyricLine(startMilliseconds: 500, text: "···", translation: nil, isUntranscribedGap: true, gapIndex: 0),
            LyricLine(startMilliseconds: 1_000, text: "Two", translation: nil),
            LyricLine(startMilliseconds: 2_000, text: "Three", translation: nil),
        ]
        #expect(LyricsSelectionMath.resize(2...3, edge: .top, to: 1, lines: gapped) == 2...3)
        #expect(LyricsSelectionMath.resize(2...3, edge: .top, to: 0, lines: gapped) == 0...3)
    }

    @Test("Document rebuild remaps both range endpoints or cancels on a vanished endpoint")
    func updateDocumentRemapsRange() {
        let lyrics = LyricsView()
        let window = LyricsViewScrollTests.mount(lyrics)
        defer { window.isHidden = true }

        let base = Self.makeLines(4)
        lyrics.updateDocument(lines: base, positionMilliseconds: 0)
        window.layoutIfNeeded()
        lyrics.select(range: 1...2)
        #expect(lyrics.selectedRange == 1...2)

        // Inserting a gap before line 1 shifts both endpoints by one.
        let gapped = [
            base[0],
            LyricLine(
                startMilliseconds: 500, text: "···", translation: nil,
                isUntranscribedGap: true, gapIndex: 0
            ),
            base[1], base[2], base[3],
        ]
        lyrics.updateDocument(lines: gapped, positionMilliseconds: 0)
        #expect(lyrics.selectedRange == 2...3)
        #expect(lyrics.selectedIndex == 2)

        // Removing an endpoint line cancels cleanly instead of leaving a
        // stale/out-of-bounds range.
        let truncated = [base[0], base[1]]
        lyrics.updateDocument(lines: truncated, positionMilliseconds: 0)
        #expect(lyrics.selectedRange == nil)
        #expect(lyrics.selectedIndex == nil)

        // Re-selecting and then replacing the upper endpoint text also
        // cancels cleanly.
        lyrics.updateDocument(lines: base, positionMilliseconds: 0)
        lyrics.select(range: 1...2)
        let replaced = [
            base[0], base[1],
            LyricLine(startMilliseconds: 2_000, text: "Replacement", translation: nil),
        ]
        lyrics.updateDocument(lines: replaced, positionMilliseconds: 0)
        #expect(lyrics.selectedRange == nil)
        #expect(lyrics.selectionFrameAlphaForTests == 0)
    }

    @Test("Kept bars cover an inclusive [start, end] range without bleeding onto the next line")
    func inclusiveKeptCoverage() {
        let lines = [
            LyricLine(startMilliseconds: 1_000, text: "One", translation: nil),
            LyricLine(startMilliseconds: 2_000, text: "Two", translation: nil),
            LyricLine(startMilliseconds: 3_000, text: "Three", translation: nil),
            LyricLine(startMilliseconds: 4_000, text: "Four", translation: nil),
        ]
        #expect(TranscriptKeptMarks.coveredLineIndices(lines: lines, millisecondRanges: [1_000...2_000]) == [0, 1])
        #expect(TranscriptKeptMarks.coveredLineIndices(lines: lines, millisecondRanges: [1_000...1_000]) == [0])
        #expect(TranscriptKeptMarks.coveredLineIndices(lines: lines, millisecondRanges: []) == [])

        let gapped = [
            LyricLine(startMilliseconds: 1_000, text: "One", translation: nil),
            LyricLine(
                startMilliseconds: 1_500, text: "···", translation: nil,
                isUntranscribedGap: true, gapIndex: 0
            ),
            LyricLine(startMilliseconds: 2_000, text: "Two", translation: nil),
            LyricLine(startMilliseconds: 2_500, text: "", translation: nil),
            LyricLine(startMilliseconds: 3_000, text: "Three", translation: nil),
        ]
        // Moment over lines at 1s and 2s: final line start 2s is the stored end.
        #expect(TranscriptKeptMarks.coveredLineIndices(lines: gapped, millisecondRanges: [1_000...2_000]) == [0, 2])
        // Inclusive end equals the final selected line start, never the next line.
        #expect(TranscriptKeptMarks.coveredLineIndices(lines: gapped, millisecondRanges: [2_000...2_000]) == [2])

        let view = LyricsView()
        let window = LyricsViewScrollTests.mount(view)
        defer { window.isHidden = true }
        view.updateDocument(lines: gapped, positionMilliseconds: 0)
        window.layoutIfNeeded()
        view.keptRanges = [1_000...2_000]
        #expect(view.keptLineIndices == [0, 2])
        #expect(view.keptStarts == [1_000])
    }

    @Test("Taps, cap toast callback, boundary contraction, and handle resizing drive selection")
    func viewTapAndResizeBehavior() {
        let lyrics = LyricsView()
        let window = LyricsViewScrollTests.mount(lyrics)
        defer { window.isHidden = true }
        let lines = Self.makeLines(12)
        lyrics.updateDocument(lines: lines, positionMilliseconds: 0)
        window.layoutIfNeeded()

        var tapped: [Int] = []
        var changes: [ClosedRange<Int>?] = []
        var limitNotices = 0
        lyrics.onTapLine = { tapped.append($0) }
        lyrics.onSelectionChanged = { changes.append($0) }
        lyrics.onSelectionLimitReached = { limitNotices += 1 }

        // Unselected tap seeks and creates no selection.
        lyrics.collectionView(
            lyrics.collectionView, didSelectItemAt: IndexPath(item: 2, section: 0)
        )
        #expect(tapped == [2])
        #expect(lyrics.selectedRange == nil)
        #expect(lyrics.isFollowing)

        lyrics.select(0)
        #expect(lyrics.selectedRange == 0...0)
        #expect(!lyrics.isFollowing)

        lyrics.collectionView(
            lyrics.collectionView, didSelectItemAt: IndexPath(item: 3, section: 0)
        )
        #expect(lyrics.selectedRange == 0...3)
        #expect(tapped == [2], "selected taps never seek")

        // Tapping past the cap clamps to 8 lines and fires the English toast callback.
        lyrics.collectionView(
            lyrics.collectionView, didSelectItemAt: IndexPath(item: 9, section: 0)
        )
        #expect(lyrics.selectedRange == 0...7)
        #expect(limitNotices == 1)

        // Boundary taps contract by one selectable line.
        lyrics.collectionView(
            lyrics.collectionView, didSelectItemAt: IndexPath(item: 0, section: 0)
        )
        #expect(lyrics.selectedRange == 1...7)
        lyrics.collectionView(
            lyrics.collectionView, didSelectItemAt: IndexPath(item: 7, section: 0)
        )
        #expect(lyrics.selectedRange == 1...6)

        // Handle resizing moves one edge and hits the 8-line cap.
        #expect(lyrics.resizeSelection(edge: .top, to: 0))
        #expect(lyrics.selectedRange == 0...6)
        #expect(lyrics.resizeSelection(edge: .bottom, to: 11))
        #expect(lyrics.selectedRange == 0...7)
        #expect(!lyrics.resizeSelection(edge: .top, to: 11))

        lyrics.clearSelection(animated: false)
        #expect(lyrics.selectedRange == nil)
        #expect(lyrics.isFollowing, "clearing restores follow when it was active")
        #expect(changes.last.map { $0 == nil } == true)
    }

    @Test("Selection handles have 44x44 hit targets, nearest-edge tie-breaking, and pan without scrolling")
    func handleHitTestingAndPanPriority() {
        let lyrics = LyricsView()
        let window = LyricsViewScrollTests.mount(lyrics, size: CGSize(width: 402, height: 700))
        defer { window.isHidden = true }
        let lines = Self.makeLines(24)
        lyrics.updateDocument(lines: lines, positionMilliseconds: 0)
        window.layoutIfNeeded()
        lyrics.select(range: 2...4)
        window.layoutIfNeeded()

        let frame = lyrics.selectionFrameForTests
        frame.layoutIfNeeded()
        let top = frame.topHandle
        let bottom = frame.bottomHandle
        #expect(top.bounds.size == CGSize(width: 44, height: 44))
        #expect(bottom.bounds.size == CGSize(width: 44, height: 44))
        #expect(frame.bounds.height > 0)

        // The outer half of each handle (outside the frame bounds) is hit.
        let above = frame.convert(CGPoint(x: frame.bounds.midX, y: -16), to: window)
        let below = frame.convert(
            CGPoint(x: frame.bounds.midX, y: frame.bounds.height + 16), to: window
        )
        #expect(window.hitTest(above, with: nil) === top)
        #expect(window.hitTest(below, with: nil) === bottom)

        // The frame body never intercepts taps or scrolls.
        let body = frame.convert(CGPoint(x: frame.bounds.midX, y: frame.bounds.midY), to: window)
        let bodyHit = window.hitTest(body, with: nil)
        #expect(bodyHit !== top && bodyHit !== bottom)

        // On a one-line selection the two 44 pt targets overlap; the nearest
        // edge wins.
        lyrics.select(2)
        window.layoutIfNeeded()
        frame.layoutIfNeeded()
        #expect(frame.bounds.height < TranscriptSelectionFrameView.handleHitSize.height)
        let midY = frame.bounds.height / 2
        let topSide = frame.convert(CGPoint(x: frame.bounds.midX, y: midY - 1), to: window)
        let bottomSide = frame.convert(CGPoint(x: frame.bounds.midX, y: midY + 1), to: window)
        #expect(window.hitTest(topSide, with: nil) === top)
        #expect(window.hitTest(bottomSide, with: nil) === bottom)

        // Handle drag resizes the range while scrolling remains enabled and
        // the viewport does not move.
        lyrics.select(range: 2...4)
        window.layoutIfNeeded()
        let collection = lyrics.collectionView
        #expect(collection.isScrollEnabled)
        #expect(collection.panGestureRecognizer.isEnabled)
        #expect(frame.panGestureRecognizers.count == 2)
        let before = collection.contentOffset
        let targetY = collection.collectionViewLayout
            .layoutAttributesForItem(at: IndexPath(item: 6, section: 0))?.frame.midY ?? 0
        lyrics.simulateHandleDragForTests(
            edge: .bottom, state: .began, at: CGPoint(x: 0, y: targetY)
        )
        #expect(lyrics.selectedRange == 2...4)
        lyrics.simulateHandleDragForTests(
            edge: .bottom, state: .changed, at: CGPoint(x: 0, y: targetY)
        )
        #expect(lyrics.selectedRange == 2...6)
        lyrics.simulateHandleDragForTests(
            edge: .bottom, state: .ended, at: CGPoint(x: 0, y: targetY)
        )
        #expect(lyrics.selectedRange == 2...6)
        #expect(collection.contentOffset == before)
    }

    @Test("Gap-to-text rebuild keeps the endpoints and refreshes the selection summary callback")
    func gapToTextRefreshesSelection() {
        let lyrics = LyricsView()
        let window = LyricsViewScrollTests.mount(lyrics)
        defer { window.isHidden = true }
        let line0 = LyricLine(startMilliseconds: 0, text: "One", translation: nil)
        let gap = LyricLine(
            startMilliseconds: 500, text: "···", translation: nil,
            isUntranscribedGap: true, gapIndex: 0
        )
        let line2 = LyricLine(startMilliseconds: 1_000, text: "Two", translation: nil)
        let line3 = LyricLine(startMilliseconds: 2_000, text: "Three", translation: nil)
        lyrics.updateDocument(lines: [line0, gap, line2, line3], positionMilliseconds: 0)
        window.layoutIfNeeded()
        lyrics.select(range: 0...3)
        #expect(lyrics.selectedRange == 0...3)

        var changes: [ClosedRange<Int>?] = []
        lyrics.onSelectionChanged = { changes.append($0) }
        let spoken = LyricLine(startMilliseconds: 500, text: "Now spoken", translation: nil)
        lyrics.updateDocument(lines: [line0, spoken, line2, line3], positionMilliseconds: 0)
        #expect(lyrics.selectedRange == 0...3)
        #expect(changes.last.map { $0 == 0...3 } == true, "summary refresh fires even with unchanged endpoint indices")
        #expect(LyricsSelectionMath.selectableCount(in: 0...3, lines: lyrics.lines) == 4)
    }

    @Test("Dynamic Type rebuild preserves detached selection and viewport instead of jumping to active")
    func rebuildPreservesDetachedSelection() {
        let lyrics = LyricsView()
        let window = LyricsViewScrollTests.mount(lyrics, size: CGSize(width: 402, height: 420))
        defer { window.isHidden = true }
        let lines = Self.makeLines(200)
        lyrics.updateDocument(lines: lines, positionMilliseconds: 0)
        window.layoutIfNeeded()
        lyrics.detachFollowing()
        lyrics.scrollToLine(80, animated: false)
        window.layoutIfNeeded()
        lyrics.select(range: 80...82)
        window.layoutIfNeeded()
        let before = lyrics.collectionView.contentOffset.y
        #expect(before > 200)
        lyrics.rebuildForTraitsForTests()
        window.layoutIfNeeded()
        #expect(lyrics.selectedRange == 80...82)
        let after = lyrics.collectionView.contentOffset.y
        #expect(abs(after - before) < 160, "detached viewport stays near the selected passage")
        #expect(after > 200, "rebuild must not jump back to active line 0")
    }
}

/// Test-only accessors for private selection state.
private extension LyricsView {
    var selectionFrameAlphaForTests: CGFloat {
        // The frame is hidden when alpha is zero; inspect recursively without
        // exposing production internals.
        func allViews(in view: UIView) -> [UIView] {
            view.subviews.flatMap { [$0] + allViews(in: $0) }
        }
        guard let frame = allViews(in: self).compactMap({ $0 as? TranscriptSelectionFrameView }).first
        else { return -1 }
        return frame.isHidden ? 0 : frame.alpha
    }
}
