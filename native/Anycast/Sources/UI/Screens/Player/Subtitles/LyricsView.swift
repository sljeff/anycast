import AnycastKit
import UIKit

/// Pure range math for contiguous transcript selection (1...8 selectable,
/// non-gap lines). Keeping the rules here makes tap expansion/contraction,
/// the cap, and handle resizing testable without a view.
enum LyricsSelectionMath {
    static let maxLines = 8

    enum Edge: Equatable {
        case top
        case bottom
    }

    struct TapResult: Equatable {
        let range: ClosedRange<Int>?
        let didHitLimit: Bool
    }

    static func isSelectable(_ line: LyricLine) -> Bool {
        !line.isUntranscribedGap
            && !line.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    static func selectableIndices(in lines: [LyricLine]) -> [Int] {
        lines.indices.filter { isSelectable(lines[$0]) }
    }

    static func selectableIndices(in range: ClosedRange<Int>, lines: [LyricLine]) -> [Int] {
        guard !lines.isEmpty else { return [] }
        let lower = max(range.lowerBound, lines.startIndex)
        let upper = min(range.upperBound, lines.endIndex - 1)
        guard lower <= upper else { return [] }
        return (lower...upper).filter { isSelectable(lines[$0]) }
    }

    static func selectableCount(in range: ClosedRange<Int>, lines: [LyricLine]) -> Int {
        selectableIndices(in: range, lines: lines).count
    }

    /// Normalizes a range to its first and last selectable lines.
    static func normalized(_ range: ClosedRange<Int>, lines: [LyricLine]) -> ClosedRange<Int>? {
        let selected = selectableIndices(in: range, lines: lines)
        guard let first = selected.first, let last = selected.last, first <= last else { return nil }
        return first...last
    }

    /// Applies a tap to the current selection. Expanding beyond 8 selectable
    /// lines clamps toward the tapped direction and reports `didHitLimit`.
    static func tap(at index: Int, current: ClosedRange<Int>?, lines: [LyricLine]) -> TapResult {
        guard lines.indices.contains(index) else { return TapResult(range: nil, didHitLimit: false) }
        guard isSelectable(lines[index]) else {
            if lines[index].isUntranscribedGap {
                return TapResult(range: current, didHitLimit: false)
            }
            return TapResult(range: nil, didHitLimit: false)
        }
        guard let current, let normalized = normalized(current, lines: lines) else {
            return TapResult(range: index...index, didHitLimit: false)
        }
        if normalized.lowerBound == normalized.upperBound, index == normalized.lowerBound {
            return TapResult(range: nil, didHitLimit: false)
        }
        if index >= normalized.lowerBound, index <= normalized.upperBound {
            let selected = selectableIndices(in: normalized, lines: lines)
            guard selected.count > 1 else { return TapResult(range: nil, didHitLimit: false) }
            if index == normalized.lowerBound {
                guard let next = selected.dropFirst().first else {
                    return TapResult(range: nil, didHitLimit: false)
                }
                return TapResult(range: next...normalized.upperBound, didHitLimit: false)
            }
            if index == normalized.upperBound {
                guard let previous = selected.dropLast().last else {
                    return TapResult(range: nil, didHitLimit: false)
                }
                return TapResult(range: normalized.lowerBound...previous, didHitLimit: false)
            }
            return TapResult(range: normalized.lowerBound...index, didHitLimit: false)
        }
        let raw = min(normalized.lowerBound, index)...max(normalized.upperBound, index)
        let candidates = selectableIndices(in: raw, lines: lines)
        if candidates.count <= maxLines {
            return TapResult(range: raw, didHitLimit: false)
        }
        if index < normalized.lowerBound {
            let kept = Array(candidates.suffix(maxLines))
            guard let first = kept.first, let last = kept.last else {
                return TapResult(range: normalized, didHitLimit: true)
            }
            return TapResult(range: first...last, didHitLimit: true)
        }
        let kept = Array(candidates.prefix(maxLines))
        guard let first = kept.first, let last = kept.last else {
            return TapResult(range: normalized, didHitLimit: true)
        }
        return TapResult(range: first...last, didHitLimit: true)
    }

    /// Resizes one edge of `range` to `target`, skipping gaps and clamping to
    /// the 8-line cap. Returns nil only when there is no valid current range.
    static func resize(
        _ range: ClosedRange<Int>,
        edge: Edge,
        to target: Int,
        lines: [LyricLine]
    ) -> ClosedRange<Int>? {
        guard let current = normalized(range, lines: lines) else { return nil }
        guard lines.indices.contains(target), isSelectable(lines[target]) else { return current }
        switch edge {
        case .top:
            let upper = current.upperBound
            guard target <= upper else { return current }
            let candidates = selectableIndices(in: target...upper, lines: lines)
            guard let last = candidates.last else { return current }
            let kept = candidates.count > maxLines ? Array(candidates.suffix(maxLines)) : candidates
            guard let first = kept.first else { return current }
            return first...last
        case .bottom:
            let lower = current.lowerBound
            guard target >= lower else { return current }
            let candidates = selectableIndices(in: lower...target, lines: lines)
            guard let first = candidates.first else { return current }
            let kept = candidates.count > maxLines ? Array(candidates.prefix(maxLines)) : candidates
            guard let last = kept.last else { return current }
            return first...last
        }
    }

    static func initialRange(at index: Int, lines: [LyricLine]) -> ClosedRange<Int>? {
        guard lines.indices.contains(index), isSelectable(lines[index]) else { return nil }
        return index...index
    }
}

/// Inclusive-range coverage for kept lines. A Moment stores the start
/// timestamp of its final selected line as `endMilliseconds`, so every
/// non-gap line whose start lies inside the inclusive range gets the bar —
/// and the next unselected line (whose start is greater) never does.
enum TranscriptKeptMarks {
    static func coveredLineIndices(
        lines: [LyricLine],
        millisecondRanges: [ClosedRange<Int>]
    ) -> Set<Int> {
        guard !lines.isEmpty, !millisecondRanges.isEmpty else { return [] }
        var covered = Set<Int>()
        for (index, line) in lines.enumerated() {
            guard LyricsSelectionMath.isSelectable(line) else { continue }
            let start = line.startMilliseconds
            if millisecondRanges.contains(where: { $0.lowerBound <= start && start <= $0.upperBound }) {
                covered.insert(index)
            }
        }
        return covered
    }
}

/// The lyrics renderer (self-drawn widget #1, docs/migration/07 §2.5):
/// a line-granular UICollectionView port of the flutter_lyric
/// configuration in lib/pages/player.dart:958-991 —
/// - one cell per LRC line; the optional translation renders inside the
///   same cell as a second paragraph (`translationLineGap` 6 below the
///   main text), so a bilingual pair is a single selectable row;
/// - main 14 pt grey[200] → active 16 pt greenAccent; translation
///   greenAccent → grey[300] when active (reversed colors, 03 §2.10);
/// - `lineGap` 12, content padding top 100 / sides 20 / bottom 100,
///   anchor 0.5 (active line vertically centered);
/// - scroll animation 240 ms easeOutCubic, 500 ms ≥500 pt; longer than the
///   viewport jumps without animation (no empty list in flight);
/// - top/bottom soft edges as an alpha-gradient mask on a NON-scrolling
///   wrapper (`fadeHost`). The page backdrop is a gradient, so
///   `ScrollEdgeChrome`'s solid page-colour scrim would show as dark bands,
///   and the fade must never live on the scrolling layer: a UIScrollView's
///   layer bounds origin is its contentOffset, so a mask there stays at the
///   content top and blanks every line once the list scrolls a viewport;
/// - a user drag stops following for good (`LyricsFollowStateMachine`);
///   `returnToNow()` scrolls back to the active line and resumes it;
/// - tapping a line reports it (the page seeks); the list itself never
///   scrolls for a tap, so the touched line stays put and only the
///   highlight moves;
/// - long-pressing a line selects it: a thin frame with corner handles is
///   drawn over it inside the scrolling content (the text never moves).
///   While a line is selected a tap moves the frame (or clears it on the
///   selected line / empty space) instead of seeking, and following pauses
///   through the same detach the drag uses.
final class LyricsView: UIView, UICollectionViewDataSource, UICollectionViewDelegate, UIGestureRecognizerDelegate {

    // Dart _lyricStyle values (player.dart:981-986 over default1).
    // Aria "Words" look: 22 pt bold lines, 20 pt apart, 3 pt line spacing,
    // active line anchored 30% from the top. The content column already
    // carries the page inset, so the cell padding only tops it up to ~28.
    static let lineGap: CGFloat = 20
    static let horizontalPadding: CGFloat = 0
    static let topPadding: CGFloat = 36
    /// Minimum bottom padding; the layout raises it so the last line can
    /// still reach the anchor.
    static let bottomPadding: CGFloat = 100
    static let lineSpacing: CGFloat = 3
    /// Length of the top/bottom fade ramps.
    static let edgeLength: CGFloat = 48
    /// A kept line's mark: a 2 pt bar this far left of the text, in the
    /// page's own side margin, so the text never moves.
    static let keptBarWidth: CGFloat = 2
    static let keptBarOffset: CGFloat = 12
    /// How long after a tap-jump position ticks that still report the old
    /// line are ignored (the seek is asynchronous).
    private static let jumpGraceSeconds: TimeInterval = 1.5

    /// Line tap → the page seeks to the line's start.
    var onTapLine: ((Int) -> Void)?
    /// Fires when following starts or stops (true = following).
    var onFollowingChanged: ((Bool) -> Void)?
    /// Fires when the selected contiguous range changes, or nil when the
    /// selection was cleared.
    var onSelectionChanged: ((ClosedRange<Int>?) -> Void)?
    /// Fires when a tap would grow the selection past the 8-line cap.
    var onSelectionLimitReached: (() -> Void)?
    /// VoiceOver actions of a line (the long-press menu's functions).
    var lineActionsProvider: ((Int) -> [UIAccessibilityCustomAction])?
    /// Fires when the user begins dragging the scroll view directly.
    var onUserDragBegan: (() -> Void)?

    /// Gap between the line's text and its selection frame.
    static let selectionOutsetX: CGFloat = 8
    static let selectionOutsetY: CGFloat = 6
    private static let selectionMoveDuration: TimeInterval = 0.2
    private static let longPressDuration: TimeInterval = 0.35
    private var longPressRecognizer: UILongPressGestureRecognizer?
    private var emptyTapRecognizer: UITapGestureRecognizer?

    /// The selected contiguous range of rendered line indices, nil when
    /// nothing is selected.
    private(set) var selectedRange: ClosedRange<Int>?
    /// Compatibility view of the range's first line for callers that only
    /// need a line anchor (selection itself is always range-based).
    var selectedIndex: Int? { selectedRange?.lowerBound }
    private let selectionFrame = TranscriptSelectionFrameView()
    /// Whether following was on when the selection began; clearing the
    /// selection resumes it.
    private var followedBeforeSelection = false

    private(set) var lines: [LyricLine] = []
    private var transcriptLines: [LyricLine] = []
    private var renderedIndices: [Int] = []
    private var gapRows: [Int: Int] = [:]

    private func activeRow(at milliseconds: Int) -> Int {
        guard !renderedIndices.isEmpty else { return 0 }
        return renderedIndices[LyricDocument.activeLineIndex(lines: transcriptLines, positionMilliseconds: milliseconds)]
    }
    /// Millisecond ranges (inclusive `start...end`) of Moments on the loaded
    /// episode. The final selected line's start timestamp is the range end.
    var keptRanges: [ClosedRange<Int>] = [] {
        didSet {
            guard keptRanges != oldValue else { return }
            recomputeKeptLineIndices()
            reconfigureVisibleCells()
        }
    }
    /// Start timestamps of kept ranges (compatibility accessor; setting this
    /// installs single-line ranges).
    var keptStarts: Set<Int> {
        get { Set(keptRanges.map(\.lowerBound)) }
        set { keptRanges = newValue.sorted().map { $0...$0 } }
    }
    /// Precomputed rendered line indices covered by `keptRanges`.
    private(set) var keptLineIndices: Set<Int> = []
    /// Aliases for callers that describe the covered passage lines.
    var keptIndices: Set<Int> { keptLineIndices }
    var keptCoveredIndices: Set<Int> { keptLineIndices }

    private func recomputeKeptLineIndices() {
        keptLineIndices = TranscriptKeptMarks.coveredLineIndices(
            lines: lines, millisecondRanges: keptRanges
        )
    }

    private func isKept(at index: Int) -> Bool {
        keptLineIndices.contains(index)
    }

    private(set) var activeIndex: Int = 0
    /// Characters of the active line already spoken (word-snapped).
    private var activeSpoken: Int = 0
    private var follow = LyricsFollowStateMachine()
    private var scrollAnimator: UIViewPropertyAnimator?
    /// The line a tap just jumped to, until a position tick confirms it.
    private var pendingJump: (index: Int, deadline: Date)?
    /// Deferred line scroll when `scrollToLine` or `updateDocument` ran before
    /// the collection view received a non-zero height.
    private var pendingScroll: (line: Int, animated: Bool)?
    private var findState = TranscriptFindState()

    /// How each line presents its translation. Rendering only — the lines
    /// keep both strings and the V2 word timings regardless of the mode.
    private(set) var display = TranscriptDisplayPreferences()

    var isFollowing: Bool { follow.mode == .following }

    /// The text of the active line (empty for spacer lines).
    var activeLineText: String? {
        guard lines.indices.contains(activeIndex), !lines[activeIndex].isUntranscribedGap else { return nil }
        let text = lines[activeIndex].text.trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? nil : text
    }

    /// The active line's anchor point sits this far down the viewport
    /// (Aria Words: `UnitPoint(y: 0.3)`).
    static let activeAnchorFraction: CGFloat = 0.3

    private let layout = LyricsLinearLayout()
    private let fadeHost = UIView()
    private let fadeMask = CAGradientLayer()
    /// Internal for the hosted regression tests (visibility checks).
    let collectionView: UICollectionView
    private var cellRegistration: UICollectionView.CellRegistration<LyricLineCell, Int>?

    init() {
        collectionView = UICollectionView(frame: .zero, collectionViewLayout: layout)
        super.init(frame: .zero)

        // The player is always dark; the line context menu and its preview
        // follow this view's traits.
        overrideUserInterfaceStyle = .dark
        layout.view = self

        collectionView.backgroundColor = .clear
        // The kept-line bar sits in the page margin beside the column; the
        // fade host's mask is what bounds the list vertically.
        collectionView.clipsToBounds = false
        collectionView.showsVerticalScrollIndicator = false
        collectionView.showsHorizontalScrollIndicator = false
        collectionView.dataSource = self
        collectionView.delegate = self
        collectionView.delaysContentTouches = false
        collectionView.canCancelContentTouches = true
        collectionView.translatesAutoresizingMaskIntoConstraints = false
        fadeHost.translatesAutoresizingMaskIntoConstraints = false
        fadeHost.layer.mask = fadeMask
        fadeMask.startPoint = CGPoint(x: 0.5, y: 0)
        fadeMask.endPoint = CGPoint(x: 0.5, y: 1)
        fadeMask.colors = [UIColor.clear, .white, .white, UIColor.clear].map(\.cgColor)
        addSubview(fadeHost)
        fadeHost.addSubview(collectionView)

        selectionFrame.alpha = 0
        selectionFrame.isHidden = true
        selectionFrame.layer.zPosition = 10
        collectionView.addSubview(selectionFrame)
        selectionFrame.onHandleDrag = { [weak self] edge, state, point in
            self?.handleSelectionHandleDrag(edge: edge, state: state, point: point)
        }
        selectionFrame.topHandle.onStep = { [weak self] direction in
            self?.stepSelection(edge: .top, direction: direction)
        }
        selectionFrame.bottomHandle.onStep = { [weak self] direction in
            self?.stepSelection(edge: .bottom, direction: direction)
        }
        let longPress = UILongPressGestureRecognizer(target: self, action: #selector(handleLongPress(_:)))
        longPress.minimumPressDuration = Self.longPressDuration
        longPress.delegate = self
        longPressRecognizer = longPress
        collectionView.addGestureRecognizer(longPress)
        // Empty space (between lines, blank spacer rows) clears the
        // selection; taps on lines go through didSelectItemAt.
        let emptyTap = UITapGestureRecognizer(target: self, action: #selector(handleEmptyTap(_:)))
        emptyTap.cancelsTouchesInView = false
        emptyTap.delegate = self
        emptyTapRecognizer = emptyTap
        collectionView.addGestureRecognizer(emptyTap)
        for pan in selectionFrame.panGestureRecognizers {
            collectionView.panGestureRecognizer.require(toFail: pan)
        }

        NSLayoutConstraint.activate([
            fadeHost.leadingAnchor.constraint(equalTo: leadingAnchor),
            fadeHost.trailingAnchor.constraint(equalTo: trailingAnchor),
            fadeHost.topAnchor.constraint(equalTo: topAnchor),
            fadeHost.bottomAnchor.constraint(equalTo: bottomAnchor),
            collectionView.leadingAnchor.constraint(equalTo: fadeHost.leadingAnchor),
            collectionView.trailingAnchor.constraint(equalTo: fadeHost.trailingAnchor),
            collectionView.topAnchor.constraint(equalTo: fadeHost.topAnchor),
            collectionView.bottomAnchor.constraint(equalTo: fadeHost.bottomAnchor),
        ])

        cellRegistration = UICollectionView.CellRegistration<LyricLineCell, Int> {
            [weak self] (cell: LyricLineCell, indexPath: IndexPath, _: Int) in
            guard let self else { return }
            let line = self.lines[indexPath.item]
            cell.configure(
                line: line,
                state: self.state(forLine: indexPath.item),
                display: self.display,
                isActive: indexPath.item == self.activeIndex,
                isKept: self.keptLineIndices.contains(indexPath.item),
                highlight: self.findState.highlight(forLine: indexPath.item, line: line),
                traits: self.traitCollection
            )
            if line.isUntranscribedGap {
                cell.onActivate = nil
                cell.accessibilityCustomActions = nil
                return
            }
            cell.onActivate = { [weak self] in self?.onTapLine?(indexPath.item) }
            cell.accessibilityCustomActions = self.lineActionsProvider?(indexPath.item) ?? []
        }

        registerForTraitChanges([UITraitPreferredContentSizeCategory.self]) {
            (view: LyricsView, _: UITraitCollection) in
            view.rebuildForTraits()
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func layoutSubviews() {
        super.layoutSubviews()
        let height = bounds.height
        guard height > 0 else { return }
        let ramp = min(Self.edgeLength / height, 0.5)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        fadeMask.frame = fadeHost.bounds.insetBy(dx: -(Self.keptBarOffset + Self.keptBarWidth), dy: 0)
        fadeMask.locations = [0, NSNumber(value: ramp), NSNumber(value: 1 - ramp), 1]
        CATransaction.commit()
        if let pending = pendingScroll {
            fadeHost.layoutIfNeeded()
            if collectionView.bounds.height > 0 {
                pendingScroll = nil
                collectionView.layoutIfNeeded()
                scrollToLineImmediate(pending.line, animated: pending.animated)
            }
        }
        if !selectionFrame.isMoving { placeSelectionFrame() }
    }

    // MARK: - Document / progress

    /// Replaces the lines. Follows the active line when following; a
    /// detached list keeps its place (clamped to the new content).
    func updateDocument(
        lines: [LyricLine],
        positionMilliseconds: Int = 0,
        findState: TranscriptFindState? = nil
    ) {
        let newIndices = lines.indices.filter { !lines[$0].isUntranscribedGap }
        func remapped(_ index: Int) -> Int? {
            guard self.lines.indices.contains(index), !self.lines[index].isUntranscribedGap else { return nil }
            let original = self.lines[index]
            if let ordinal = renderedIndices.firstIndex(of: index), newIndices.indices.contains(ordinal) {
                let candidate = newIndices[ordinal]
                if lines[candidate].startMilliseconds == original.startMilliseconds, lines[candidate].text == original.text {
                    return candidate
                }
            }
            return newIndices.first { lines[$0].startMilliseconds == original.startMilliseconds && lines[$0].text == original.text }
        }
        var viewport: (index: Int, offset: CGFloat)?
        if !isFollowing, renderedIndices != newIndices {
            for item in collectionView.indexPathsForVisibleItems.sorted() {
                if let next = remapped(item.item), let frame = layout.layoutAttributesForItem(at: item)?.frame {
                    viewport = (next, collectionView.contentOffset.y - frame.minY)
                    break
                }
            }
        }
        var remappedSelection: ClosedRange<Int>?
        var selectionVanished = false
        if let range = selectedRange {
            let lower = remapped(range.lowerBound)
            let upper = remapped(range.upperBound)
            if let lower, let upper, lower <= upper,
               lines.indices.contains(lower), lines.indices.contains(upper),
               LyricsSelectionMath.isSelectable(lines[lower]),
               LyricsSelectionMath.isSelectable(lines[upper]),
               let candidate = LyricsSelectionMath.normalized(lower...upper, lines: lines),
               LyricsSelectionMath.selectableCount(in: candidate, lines: lines) <= LyricsSelectionMath.maxLines {
                remappedSelection = candidate
            } else {
                selectionVanished = true
            }
        }
        if selectionVanished {
            clearSelection(animated: false, restoreFollow: true, scrollToNow: false)
        }
        if let pending = pendingScroll, let next = remapped(pending.line) {
            pendingScroll = (next, pending.animated)
        }
        if let findState {
            self.findState = findState
        } else if lines != self.lines {
            self.findState.clear()
        }
        self.lines = lines
        renderedIndices = newIndices
        transcriptLines = renderedIndices.count == lines.count ? lines : renderedIndices.map { lines[$0] }
        recomputeKeptLineIndices()
        if let remappedSelection {
            selectedRange = remappedSelection
            // Always refresh the range summary: interior gap rows may have
            // turned into selectable text (or vice versa) even when the
            // endpoint indices themselves are unchanged.
            onSelectionChanged?(selectedRange)
        }
        gapRows.removeAll(keepingCapacity: true)
        for (index, line) in lines.enumerated() {
            if let gap = line.gapIndex { gapRows[gap] = index }
        }
        activeIndex = activeRow(at: positionMilliseconds)
        activeSpoken = spokenCount(positionMilliseconds: positionMilliseconds)
        pendingJump = nil
        layout.invalidateLayout()
        collectionView.reloadData()
        collectionView.layoutIfNeeded()
        if isFollowing {
            pendingScroll = nil
            scrollToActiveLine(animated: false)
        } else if let pending = pendingScroll, lines.indices.contains(pending.line) {
            if collectionView.bounds.height > 0 {
                pendingScroll = nil
                scrollToLineImmediate(pending.line, animated: pending.animated)
            }
        } else if let viewport,
                  let frame = layout.layoutAttributesForItem(at: IndexPath(item: viewport.index, section: 0))?.frame {
            applyOffset(frame.minY + viewport.offset, animated: false)
        } else {
            let clamped = min(max(collectionView.contentOffset.y, 0), maxOffset)
            collectionView.setContentOffset(CGPoint(x: 0, y: clamped), animated: false)
        }
        if selectedRange != nil && !selectionFrame.isMoving {
            placeSelectionFrame()
        }
    }

    /// Updates in-page find highlights in place without invalidating cell
    /// heights (fonts and paragraph metrics do not change).
    func setFindState(_ state: TranscriptFindState) {
        guard state != findState else { return }
        findState = state
        reconfigureVisibleCells()
    }

    /// Applies a display preference: re-measures every line (bilingual cells
    /// are taller), keeps the active line anchored while following, and keeps
    /// a detached list roughly where the reader left it.
    func setDisplay(_ newDisplay: TranscriptDisplayPreferences) {
        guard newDisplay != display else { return }
        let previousMaxOffset = maxOffset
        let previousOffset = collectionView.contentOffset.y
        let scrollRatio = previousMaxOffset > 0 ? previousOffset / previousMaxOffset : 0

        display = newDisplay
        layout.invalidateLayout()
        collectionView.reloadData()
        collectionView.layoutIfNeeded()
        if isFollowing {
            scrollToActiveLine(animated: false)
        } else {
            let clamped = min(max(scrollRatio * maxOffset, 0), maxOffset)
            collectionView.setContentOffset(CGPoint(x: 0, y: clamped), animated: false)
        }
        if selectedRange != nil, !selectionFrame.isMoving {
            placeSelectionFrame()
        }
    }

    /// `ever(positionData)` → `setProgress` (player.dart:1019-1021). The
    /// four-condition progress filter lives in the playback service (K11);
    /// this only renders what arrives.
    func setProgress(positionMilliseconds: Int) {
        setProgress(mapping: .transcript(milliseconds: positionMilliseconds))
    }

    func setProgress(mapping: AudioTimeMap.PlaybackMapping, immediately: Bool = false) {
        let index: Int, positionMilliseconds: Int
        switch mapping {
        case .transcript(let milliseconds):
            positionMilliseconds = milliseconds
            index = activeRow(at: milliseconds)
        case .untranscribedGap(let gap):
            guard let row = gapRows[gap] else { return }
            index = row
            positionMilliseconds = lines[row].startMilliseconds
        }
        if immediately { pendingJump = nil }
        if let pendingJump {
            // A tap just moved the highlight; the seek lands a moment
            // later, and ticks that still report the old line must not
            // pull the highlight (and the list) back.
            if index == pendingJump.index || Date() >= pendingJump.deadline {
                self.pendingJump = nil
            } else {
                return
            }
        }
        guard index != activeIndex else {
            // Same line: only the word fill moves. Restyle the active cell
            // in place (same font in every state, so no relayout).
            let spoken = spokenCount(positionMilliseconds: positionMilliseconds)
            if spoken != activeSpoken {
                activeSpoken = spoken
                refreshActiveCell()
            }
            return
        }
        activeIndex = index
        activeSpoken = spokenCount(positionMilliseconds: positionMilliseconds)
        reconfigureVisibleCells()
        layout.invalidateLayout()
        // Prepare synchronously: the target offset reads the layout's
        // frames, which must already carry the new active line's (taller)
        // measurement — without this the scroll lands a few points off.
        collectionView.layoutIfNeeded()
        if isFollowing {
            scrollToActiveLine(animated: true)
        }
    }

    func jump(to mapping: AudioTimeMap.PlaybackMapping) {
        switch mapping {
        case .transcript(let milliseconds):
            jump(toLine: activeRow(at: milliseconds), scrollsToAnchor: isFollowing)
        case .untranscribedGap(let gap):
            if let row = gapRows[gap] { jump(toLine: row, scrollsToAnchor: isFollowing) }
        }
    }

    /// Moves the highlight to `index`. Direct line taps keep `scrollsToAnchor`
    /// false so the touched line stays exactly where it is; programmatic jumps
    /// (such as AI citations) pass `scrollsToAnchor: true`.
    func jump(toLine index: Int, scrollsToAnchor: Bool = false) {
        guard lines.indices.contains(index) else { return }
        pendingJump = (index, Date().addingTimeInterval(Self.jumpGraceSeconds))
        if index != activeIndex {
            activeIndex = index
            activeSpoken = 0
            reconfigureVisibleCells()
            layout.invalidateLayout()
            collectionView.layoutIfNeeded()
        }
        if scrollsToAnchor {
            scrollToLine(index, animated: true)
        }
    }

    /// Enters detached (non-following) mode without requiring a user drag.
    func detachFollowing() {
        pendingScroll = nil
        setFollow(.dragBegan)
    }

    /// Scrolls `index` onto the 0.3 viewport anchor without changing
    /// `activeIndex` or seeking playback.
    func scrollToLine(_ index: Int, animated: Bool) {
        guard lines.indices.contains(index) else { return }
        guard collectionView.bounds.height > 0 else {
            pendingScroll = (index, animated)
            return
        }
        pendingScroll = nil
        collectionView.layoutIfNeeded()
        scrollToLineImmediate(index, animated: animated)
    }

    /// "Back to now": scrolls to the active line and resumes following.
    func returnToNow() {
        pendingScroll = nil
        if selectedRange != nil { clearSelection(animated: true, restoreFollow: false, scrollToNow: false) }
        setFollow(.backToNowRequested)
        scrollToActiveLine(animated: true)
    }

    /// A fresh document starts out following again.
    func resetFollowing() {
        pendingScroll = nil
        setFollow(.backToNowRequested)
    }

    private func setFollow(_ event: LyricsFollowStateMachine.Event) {
        let was = isFollowing
        follow.handle(event)
        if was != isFollowing { onFollowingChanged?(isFollowing) }
    }

    // MARK: - UICollectionViewDataSource / Delegate

    func collectionView(_ collectionView: UICollectionView, numberOfItemsInSection section: Int) -> Int {
        lines.count
    }

    func collectionView(_ collectionView: UICollectionView, cellForItemAt indexPath: IndexPath) -> UICollectionViewCell {
        collectionView.dequeueConfiguredReusableCell(
            using: cellRegistration!, for: indexPath, item: indexPath.item
        )
    }

    func collectionView(_ collectionView: UICollectionView, didSelectItemAt indexPath: IndexPath) {
        collectionView.deselectItem(at: indexPath, animated: false)
        let index = indexPath.item
        guard lines.indices.contains(index), !lines[index].isUntranscribedGap else { return }
        guard selectedRange != nil else {
            onTapLine?(index)
            return
        }
        // While a range is selected a tap edits the range, never seeks.
        let result = LyricsSelectionMath.tap(at: index, current: selectedRange, lines: lines)
        if result.didHitLimit { onSelectionLimitReached?() }
        if let next = result.range {
            applySelection(next, animated: true)
        } else {
            clearSelection()
        }
    }

    // MARK: - Selection

    private func isSelectable(_ index: Int) -> Bool {
        lines.indices.contains(index) && LyricsSelectionMath.isSelectable(lines[index])
    }

    @objc private func handleLongPress(_ recognizer: UILongPressGestureRecognizer) {
        guard recognizer.state == .began,
              let indexPath = collectionView.indexPathForItem(at: recognizer.location(in: collectionView)),
              isSelectable(indexPath.item)
        else { return }
        if let selectedRange, selectedRange.contains(indexPath.item) { return }
        Haptics.tap()
        select(indexPath.item)
    }

    @objc private func handleEmptyTap(_ recognizer: UITapGestureRecognizer) {
        guard recognizer.state == .ended, selectedRange != nil,
              collectionView.indexPathForItem(at: recognizer.location(in: collectionView)) == nil
        else { return }
        clearSelection()
    }

    private func isTouchInsideSelectionHandle(_ touch: UITouch) -> Bool {
        var node = touch.view
        while let view = node {
            if view is SelectionHandleView { return true }
            if view === selectionFrame { break }
            node = view.superview
        }
        return false
    }

    func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer,
        shouldReceive touch: UITouch
    ) -> Bool {
        guard gestureRecognizer === longPressRecognizer
            || gestureRecognizer === emptyTapRecognizer
        else { return true }
        return !isTouchInsideSelectionHandle(touch)
    }

    private func selectionRect(for range: ClosedRange<Int>) -> CGRect? {
        guard let first = layout.layoutAttributesForItem(
            at: IndexPath(item: range.lowerBound, section: 0)
        )?.frame,
            let last = layout.layoutAttributesForItem(
                at: IndexPath(item: range.upperBound, section: 0)
            )?.frame
        else { return nil }
        let union = CGRect(
            x: min(first.minX, last.minX),
            y: min(first.minY, last.minY),
            width: max(first.maxX, last.maxX) - min(first.minX, last.minX),
            height: max(first.maxY, last.maxY) - min(first.minY, last.minY)
        )
        return union.insetBy(dx: -Self.selectionOutsetX, dy: -Self.selectionOutsetY)
    }

    private func placeSelectionFrame() {
        guard let range = selectedRange, let rect = selectionRect(for: range) else { return }
        selectionFrame.frame = rect
        collectionView.bringSubviewToFront(selectionFrame)
    }

    /// Selects one line as a fresh range.
    func select(_ index: Int) {
        guard let range = LyricsSelectionMath.initialRange(at: index, lines: lines) else { return }
        applySelection(range, animated: true)
    }

    /// Selects a contiguous range (normalized to selectable lines and capped).
    func select(range: ClosedRange<Int>) {
        guard let normalized = LyricsSelectionMath.normalized(range, lines: lines) else { return }
        let selected = LyricsSelectionMath.selectableIndices(in: normalized, lines: lines)
        let capped: ClosedRange<Int>
        if selected.count > LyricsSelectionMath.maxLines {
            let kept = Array(selected.prefix(LyricsSelectionMath.maxLines))
            guard let first = kept.first, let last = kept.last else { return }
            capped = first...last
        } else {
            capped = normalized
        }
        applySelection(capped, animated: true)
    }

    private func applySelection(_ newRange: ClosedRange<Int>, animated: Bool) {
        guard let normalized = LyricsSelectionMath.normalized(newRange, lines: lines) else { return }
        let wasSelected = selectedRange != nil
        if selectedRange == normalized, wasSelected { return }
        guard let rect = selectionRect(for: normalized) else {
            if !wasSelected {
                followedBeforeSelection = isFollowing
                setFollow(.dragBegan)
            }
            selectedRange = normalized
            selectionFrame.isHidden = false
            selectionFrame.alpha = animated && window != nil && !Motion.reduceMotion ? 0 : 1
            if animated, window != nil, !Motion.reduceMotion {
                UIView.animate(withDuration: Motion.quick) { self.selectionFrame.alpha = 1 }
            }
            onSelectionChanged?(normalized)
            return
        }
        selectedRange = normalized
        if !wasSelected {
            followedBeforeSelection = isFollowing
            setFollow(.dragBegan)
            selectionFrame.layer.removeAllAnimations()
            selectionFrame.isMoving = false
            selectionFrame.isHidden = false
            selectionFrame.frame = rect
            selectionFrame.layoutIfNeeded()
            collectionView.bringSubviewToFront(selectionFrame)
            if animated, window != nil, !Motion.reduceMotion {
                selectionFrame.alpha = 0
                UIView.animate(withDuration: Motion.quick) { self.selectionFrame.alpha = 1 }
            } else {
                selectionFrame.alpha = 1
            }
            onSelectionChanged?(normalized)
            return
        }
        onSelectionChanged?(normalized)
        selectionFrame.isMoving = true
        let finish = { [weak self] in
            guard let self else { return }
            self.selectionFrame.isMoving = false
            if self.selectedRange == normalized {
                self.placeSelectionFrame()
            } else if let latest = self.selectedRange {
                self.selectionFrame.frame = self.selectionRect(for: latest) ?? self.selectionFrame.frame
            }
        }
        if !animated || Motion.reduceMotion || window == nil {
            selectionFrame.layer.removeAllAnimations()
            selectionFrame.frame = rect
            selectionFrame.layoutIfNeeded()
            finish()
            return
        }
        UIView.animate(
            withDuration: Self.selectionMoveDuration, delay: 0, options: [.curveEaseOut, .beginFromCurrentState],
            animations: {
                self.selectionFrame.frame = rect
                self.selectionFrame.layoutIfNeeded()
            },
            completion: { _ in finish() }
        )
    }

    // MARK: - Selection handle dragging

    private func handleSelectionHandleDrag(
        edge: LyricsSelectionMath.Edge,
        state: UIGestureRecognizer.State,
        point: CGPoint
    ) {
        switch state {
        case .began:
            selectionFrame.isMoving = true
        case .changed:
            guard let target = nearestSelectableLineIndex(toY: point.y) else { return }
            resizeSelection(edge: edge, to: target, haptic: true, animated: false)
        case .ended, .cancelled, .failed:
            selectionFrame.isMoving = false
            placeSelectionFrame()
        default:
            break
        }
    }

    /// Moves one edge of the current range to `target` (which must be a
    /// selectable line index). Gaps are skipped by the caller choosing the
    /// nearest selectable line; the 8-line cap is enforced by the math.
    @discardableResult
    func resizeSelection(
        edge: LyricsSelectionMath.Edge,
        to target: Int,
        haptic: Bool = true,
        animated: Bool = false
    ) -> Bool {
        guard let current = selectedRange,
              let next = LyricsSelectionMath.resize(current, edge: edge, to: target, lines: lines),
              next != current
        else { return false }
        selectedRange = next
        if haptic { Haptics.selection() }
        selectionFrame.isMoving = false
        if let rect = selectionRect(for: next) {
            selectionFrame.frame = rect
            selectionFrame.layoutIfNeeded()
        }
        onSelectionChanged?(next)
        _ = animated
        return true
    }

    private func stepSelection(edge: LyricsSelectionMath.Edge, direction: Int) {
        guard let range = selectedRange else { return }
        let selectable = LyricsSelectionMath.selectableIndices(in: lines)
        let edgeIndex = edge == .top
            ? selectable.firstIndex(of: range.lowerBound)
            : selectable.firstIndex(of: range.upperBound)
        guard let edgeIndex else { return }
        let target = edgeIndex + direction
        guard selectable.indices.contains(target) else { return }
        _ = resizeSelection(
            edge: edge, to: selectable[target], haptic: true, animated: false
        )
    }

    /// Finds the selectable line closest to a vertical point in content
    /// coordinates, skipping gap and blank spacer rows.
    private func nearestSelectableLineIndex(toY y: CGFloat) -> Int? {
        var best: (index: Int, distance: CGFloat)?
        for index in LyricsSelectionMath.selectableIndices(in: lines) {
            guard let frame = layout.layoutAttributesForItem(
                at: IndexPath(item: index, section: 0)
            )?.frame else { continue }
            if y >= frame.minY, y <= frame.maxY { return index }
            let distance: CGFloat
            if y < frame.minY { distance = frame.minY - y }
            else { distance = y - frame.maxY }
            if best == nil || distance < best!.distance {
                best = (index, distance)
            }
        }
        return best?.index
    }

    /// Drops the selection. Following resumes when it was on before the
    /// selection began.
    func clearSelection(
        animated: Bool = true, restoreFollow: Bool = true, scrollToNow: Bool = true
    ) {
        guard selectedRange != nil else { return }
        selectedRange = nil
        selectionFrame.isMoving = false
        selectionFrame.layer.removeAllAnimations()
        let hide = { [selectionFrame] in
            selectionFrame.alpha = 0
            selectionFrame.isHidden = true
        }
        if animated, window != nil, !Motion.reduceMotion {
            UIView.animate(withDuration: Motion.quick, animations: { self.selectionFrame.alpha = 0 }) { _ in
                if self.selectedRange == nil { hide() }
            }
        } else {
            hide()
        }
        onSelectionChanged?(nil)
        if restoreFollow, followedBeforeSelection {
            setFollow(.backToNowRequested)
            if scrollToNow { scrollToActiveLine(animated: animated) }
        }
    }

    // MARK: - UIScrollViewDelegate (drag detaches)

    func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
        // A user drag must win over an in-flight follow scroll: stop the
        // running animator where it currently is and cancel the collection
        // view's residual scrolling, so the drag starts from under the
        // finger instead of fighting the animator.
        pendingScroll = nil
        if scrollAnimator?.state == .active {
            scrollAnimator?.stopAnimation(true)
            scrollAnimator?.finishAnimation(at: .current)
        }
        scrollAnimator = nil
        scrollView.setContentOffset(scrollView.contentOffset, animated: false)
        onUserDragBegan?()
        setFollow(.dragBegan)
    }

    // MARK: - Follow scrolling

    /// Put the active line on the 0.3 anchor. Duration ladder from
    /// default1 `scrollDurations` (240 / 500 ms) on easeOutCubic.
    private func scrollToActiveLine(animated: Bool) {
        scrollToLineImmediate(activeIndex, animated: animated)
    }

    private func scrollToLineImmediate(_ index: Int, animated: Bool) {
        guard lines.indices.contains(index), collectionView.bounds.height > 0 else { return }
        let target = layout.targetOffset(
            forLine: index, viewportHeight: collectionView.bounds.height
        )
        applyOffset(target, animated: animated)
    }

    private func applyOffset(_ target: CGFloat, animated: Bool) {
        scrollAnimator?.stopAnimation(true)
        let clamped = min(max(target, 0), maxOffset)
        guard animated else {
            collectionView.setContentOffset(CGPoint(x: 0, y: clamped), animated: false)
            return
        }
        let distance = abs(collectionView.contentOffset.y - clamped)
        // A property-animated contentOffset only lays out cells for the
        // final bounds, so a scroll longer than the viewport shows an empty
        // list in flight (a far seek, Back to now): jump instead.
        if distance < 0.1 || distance > collectionView.bounds.height {
            collectionView.setContentOffset(CGPoint(x: 0, y: clamped), animated: false)
            return
        }
        let duration: TimeInterval = distance >= 500 ? 0.5 : 0.24
        let animator = UIViewPropertyAnimator(
            duration: duration,
            timingParameters: UICubicTimingParameters(
                controlPoint1: CGPoint(x: 0.215, y: 0.61),
                controlPoint2: CGPoint(x: 0.355, y: 1)
            )
        )
        animator.addAnimations { [weak self] in
            self?.collectionView.contentOffset = CGPoint(x: 0, y: clamped)
        }
        animator.startAnimation()
        scrollAnimator = animator
    }

    private var maxOffset: CGFloat {
        max(
            0,
            layout.collectionViewContentSize.height + collectionView.contentInset.bottom
                - collectionView.bounds.height
        )
    }

    // MARK: - Word fill

    private func state(forLine index: Int) -> LyricsTextStyling.LineState {
        if index < activeIndex { return .spoken }
        if index > activeIndex { return .upcoming }
        return .active(spokenCharacters: activeSpoken)
    }

    /// Characters said so far in the active line: uses exact word timestamps
    /// when available (`granularity == "word"`), degrading to interpolated
    /// line-level progress when absent (`granularity == "line"`).
    private func spokenCount(positionMilliseconds: Int) -> Int {
        guard lines.indices.contains(activeIndex) else { return 0 }
        let line = lines[activeIndex]
        guard !line.isUntranscribedGap else { return 0 }
        let nextStart = lines[(activeIndex + 1)...].first { !$0.isUntranscribedGap }?.startMilliseconds
        return LyricDocument.spokenCharacterCount(
            for: line,
            positionMilliseconds: positionMilliseconds,
            nextLineStartMilliseconds: nextStart
        )
    }

    private func refreshActiveCell() {
        guard lines.indices.contains(activeIndex),
              let cell = collectionView.cellForItem(at: IndexPath(item: activeIndex, section: 0)) as? LyricLineCell
        else { return }
        let line = lines[activeIndex]
        cell.configure(
            line: line, state: state(forLine: activeIndex),
            display: display,
            isActive: true,
            isKept: isKept(at: activeIndex),
            highlight: findState.highlight(forLine: activeIndex, line: line),
            traits: traitCollection
        )
    }

    // MARK: - Traits / cells

    private func reconfigureVisibleCells() {
        let visible = collectionView.indexPathsForVisibleItems
        guard !visible.isEmpty else { return }
        collectionView.reconfigureItems(at: visible)
    }

    /// Reconfigures visible rows so their VoiceOver custom actions reflect the
    /// current kept-Moment identities even when covered ranges are unchanged.
    func reloadLineActions() {
        reconfigureVisibleCells()
    }

    private func rebuildForTraits() {
        let wasFollowing = isFollowing
        var anchor: (index: Int, offset: CGFloat)?
        if !wasFollowing, collectionView.bounds.height > 0 {
            if let range = selectedRange,
               let frame = layout.layoutAttributesForItem(
                   at: IndexPath(item: range.lowerBound, section: 0)
               )?.frame {
                anchor = (range.lowerBound, collectionView.contentOffset.y - frame.minY)
            } else {
                for item in collectionView.indexPathsForVisibleItems.sorted() {
                    if let frame = layout.layoutAttributesForItem(at: item)?.frame {
                        anchor = (item.item, collectionView.contentOffset.y - frame.minY)
                        break
                    }
                }
            }
        }
        layout.invalidateLayout()
        collectionView.reloadData()
        collectionView.layoutIfNeeded()
        if wasFollowing {
            scrollToActiveLine(animated: false)
        } else if let anchor,
                  let frame = layout.layoutAttributesForItem(
                      at: IndexPath(item: anchor.index, section: 0)
                  )?.frame {
            applyOffset(frame.minY + anchor.offset, animated: false)
        }
        if selectedRange != nil {
            placeSelectionFrame()
        }
    }

    #if DEBUG
    /// Hosted-test hooks for real hit testing and handle drag delivery.
    var selectionFrameForTests: TranscriptSelectionFrameView { selectionFrame }

    func rebuildForTraitsForTests() { rebuildForTraits() }

    func simulateHandleDragForTests(
        edge: LyricsSelectionMath.Edge,
        state: UIGestureRecognizer.State,
        at point: CGPoint
    ) {
        handleSelectionHandleDrag(edge: edge, state: state, point: point)
    }
    #endif

    deinit {
        MainActor.assumeIsolated {
            scrollAnimator?.stopAnimation(true)
        }
    }
}

// MARK: - Cell

/// One lyric line: a single label whose attributed string carries the main
/// paragraph and, when aligned, the translation paragraph 6 pt below
/// (docs/migration/07 §2.5 — one UILabel styled through a two-paragraph
/// NSAttributedString).
final class LyricLineCell: UICollectionViewCell {

    private let label = UILabel()
    private let keptBar = UIView()
    /// Whether the kept-moment bar is showing, and its frame in the cell's
    /// content view (the label's frame is `label` below; tests compare them).
    var showsKeptMark: Bool { !keptBar.isHidden }
    var keptMarkFrame: CGRect { keptBar.frame }
    var textFrame: CGRect { label.frame }

    /// VoiceOver double-tap on the line — the same jump-to-line the
    /// collection view's didSelectItemAt serves for touch. Deliberately NO
    /// `.button` trait: the line's semantics stay "text with selection
    /// state"; only the activation hook is added.
    var onActivate: (() -> Void)?

    override init(frame: CGRect) {
        super.init(frame: frame)
        label.numberOfLines = 0
        label.backgroundColor = .clear
        label.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(label)
        keptBar.backgroundColor = Theme.primary
        keptBar.layer.cornerRadius = LyricsView.keptBarWidth / 2
        keptBar.isHidden = true
        keptBar.isUserInteractionEnabled = false
        keptBar.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(keptBar)
        NSLayoutConstraint.activate([
            keptBar.widthAnchor.constraint(equalToConstant: LyricsView.keptBarWidth),
            keptBar.trailingAnchor.constraint(
                equalTo: label.leadingAnchor, constant: -(LyricsView.keptBarOffset - LyricsView.keptBarWidth)
            ),
            keptBar.topAnchor.constraint(equalTo: contentView.topAnchor),
            keptBar.bottomAnchor.constraint(equalTo: contentView.bottomAnchor),
            label.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: LyricsView.horizontalPadding),
            label.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -LyricsView.horizontalPadding),
            label.topAnchor.constraint(equalTo: contentView.topAnchor),
            label.bottomAnchor.constraint(equalTo: contentView.bottomAnchor),
        ])
        isAccessibilityElement = true
        accessibilityTraits = .staticText
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func accessibilityActivate() -> Bool {
        guard let onActivate else { return false }
        onActivate()
        return true
    }

    func configure(
        line: LyricLine,
        state: LyricsTextStyling.LineState,
        display: TranscriptDisplayPreferences = TranscriptDisplayPreferences(),
        isActive: Bool,
        isKept: Bool = false,
        highlight: TranscriptLineHighlight? = nil,
        traits: UITraitCollection?
    ) {
        keptBar.isHidden = !isKept || line.isUntranscribedGap
        if line.isUntranscribedGap {
            let dots = LyricsTextStyling.attributedText(for: line, state: isActive ? .active(spokenCharacters: 3) : .upcoming, traits: traits)
            if label.text == line.text, !UIAccessibility.isReduceMotionEnabled {
                UIView.transition(with: label, duration: Motion.quick, options: .transitionCrossDissolve) {
                    self.label.attributedText = dots
                }
            } else {
                label.attributedText = dots
            }
            accessibilityLabel = "Untranscribed audio"
            accessibilityHint = nil
            accessibilityValue = nil
            accessibilityTraits = isActive ? [.staticText, .selected] : .staticText
            return
        }
        label.attributedText = LyricsTextStyling.attributedText(
            for: line, state: state, display: display, highlight: highlight, traits: traits
        )
        let spokenPieces: [String] = {
            switch display.mode {
            case .original:
                return [line.text]
            case .translation:
                return [line.hasTranslationText ? (line.translation ?? line.text) : line.text]
            case .bilingual:
                guard line.hasTranslationText, let translation = line.translation else {
                    return [line.text]
                }
                return display.translationFirst ? [translation, line.text] : [line.text, translation]
            }
        }()
        accessibilityLabel = spokenPieces
            .filter { !$0.isEmpty }
            .joined(separator: ", ")
        accessibilityTraits = isActive ? [.staticText, .selected] : .staticText
        accessibilityHint = "Plays from this line"
        if isKept { accessibilityValue = "Kept moment" } else { accessibilityValue = nil }
    }
}

// MARK: - Text styling

/// Aria "Words" typography: every primary line is 22 pt bold (Dynamic Type via
/// `.title2`) in every state, so heights never change when the highlight
/// moves. State is colour only: spoken lines 0.42, upcoming 0.30, the active
/// line full colour for the spoken part and 0.5 for the rest.
///
/// Display preferences choose which strings occupy the primary (22 pt) and
/// secondary (meta) slots; the transcript line always keeps both strings and
/// its word timings, so switching modes never mutates data.
enum LyricsTextStyling {

    enum LineState: Equatable {
        case spoken
        case upcoming
        /// `spokenCharacters` of the line's text are already said.
        case active(spokenCharacters: Int)
    }

    static let spokenAlpha: CGFloat = 0.42
    static let upcomingAlpha: CGFloat = 0.30
    static let activeRestAlpha: CGFloat = 0.5
    static let currentMatchLineAlpha: CGFloat = 0.78
    static let currentMatchTranslationAlpha: CGFloat = 0.68
    static let matchHighlightAlpha: CGFloat = 0.20
    static let currentMatchHighlightAlpha: CGFloat = 0.40

    private static let lineStyle = TypographyV2.Style(
        size: 22, lineHeight: 28, weight: .bold, color: Theme.playerText, scalingTextStyle: .title2
    )

    static func attributedText(
        for line: LyricLine,
        state: LineState,
        display: TranscriptDisplayPreferences = TranscriptDisplayPreferences(),
        highlight: TranscriptLineHighlight? = nil,
        traits: UITraitCollection?
    ) -> NSAttributedString {
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = LyricsView.lineSpacing
        paragraph.paragraphSpacing = Self.translationParagraphSpacing

        let mainFont = lineStyle.font(traits: traits)
        let secondaryFont = TypographyV2.meta.font(traits: traits)
        let hasTranslation = line.hasTranslationText && line.translation != nil
        let translation = hasTranslation ? (line.translation ?? "") : ""

        // Which string occupies the primary slot, and what (if anything)
        // follows it in the meta slot.
        let primaryIsTranslation: Bool
        switch display.mode {
        case .original:
            primaryIsTranslation = false
        case .translation:
            primaryIsTranslation = hasTranslation
        case .bilingual:
            primaryIsTranslation = hasTranslation && display.translationFirst
        }
        let showsSecondary = display.mode == .bilingual && hasTranslation
        let secondaryIsTranslation = showsSecondary && !primaryIsTranslation
        let rendersOriginal = !primaryIsTranslation || showsSecondary
        let rendersTranslation = hasTranslation && display.mode != .original

        let attributed = NSMutableAttributedString()
        let isFocusedMatch = highlight?.isCurrentMatch == true

        func main(_ text: String, _ alpha: CGFloat) -> NSAttributedString {
            NSAttributedString(string: text, attributes: [
                .font: mainFont,
                .foregroundColor: Theme.playerText.withAlphaComponent(alpha),
                .paragraphStyle: paragraph,
            ])
        }

        func meta(_ text: String, _ color: UIColor) -> NSAttributedString {
            NSAttributedString(string: text, attributes: [
                .font: secondaryFont,
                .foregroundColor: color,
                .paragraphStyle: paragraph,
            ])
        }

        /// Spoken/unspoken split of the ORIGINAL line text, used by the
        /// primary slot (`.original`, `.bilingual` original-first) and by the
        /// meta slot of `.bilingual` translation-first.
        func appendSpokenSplit(_ text: String, spoken: Int?, color: UIColor) {
            guard let spoken else {
                attributed.append(NSAttributedString(string: text, attributes: [
                    .font: mainFont, .foregroundColor: color, .paragraphStyle: paragraph,
                ]))
                return
            }
            let characters = Array(text)
            let cut = min(max(spoken, 0), characters.count)
            let spokenText = String(characters[..<cut])
            let rest = String(characters[cut...])
            attributed.append(NSAttributedString(string: spokenText, attributes: [
                .font: mainFont, .foregroundColor: color, .paragraphStyle: paragraph,
            ]))
            attributed.append(NSAttributedString(string: rest, attributes: [
                .font: mainFont,
                .foregroundColor: color.withAlphaComponent(Self.activeRestAlpha),
                .paragraphStyle: paragraph,
            ]))
        }

        func stateAlpha(forActive active: CGFloat) -> CGFloat {
            switch state {
            case .spoken:
                return isFocusedMatch ? currentMatchLineAlpha : spokenAlpha
            case .upcoming:
                return isFocusedMatch ? currentMatchLineAlpha : upcomingAlpha
            case .active:
                return active
            }
        }

        func translationSecondaryAlpha() -> CGFloat {
            switch state {
            case .spoken:
                return isFocusedMatch ? currentMatchTranslationAlpha : spokenAlpha
            case .upcoming:
                return isFocusedMatch ? currentMatchTranslationAlpha : upcomingAlpha
            case .active:
                return 1
            }
        }

        let activeSpoken: Int? = {
            if case .active(let spoken) = state { return spoken }
            return nil
        }()

        // Primary slot.
        if primaryIsTranslation {
            // The translation is a whole line: the active state lights it at
            // full alpha and original-language word indices are never applied.
            attributed.append(main(translation, stateAlpha(forActive: 1)))
        } else if let activeSpoken {
            appendSpokenSplit(line.text, spoken: activeSpoken, color: Theme.playerText)
        } else {
            attributed.append(main(line.text, stateAlpha(forActive: 1)))
        }

        // Secondary slot (bilingual only).
        if showsSecondary {
            let secondaryText = secondaryIsTranslation ? translation : line.text
            let secondaryAlpha = translationSecondaryAlpha()
            let secondaryColor = Theme.playerSecondary.withAlphaComponent(secondaryAlpha)
            attributed.append(NSAttributedString(string: "\n", attributes: [
                .font: secondaryFont, .foregroundColor: secondaryColor, .paragraphStyle: paragraph,
            ]))
            if !secondaryIsTranslation, let activeSpoken {
                let characters = Array(line.text)
                let cut = min(max(activeSpoken, 0), characters.count)
                attributed.append(meta(String(characters[..<cut]), secondaryColor))
                attributed.append(meta(
                    String(characters[cut...]),
                    secondaryColor.withAlphaComponent(Self.activeRestAlpha)
                ))
            } else {
                attributed.append(meta(secondaryText, secondaryColor))
            }
        }

        if let highlight {
            let backgroundAlpha = highlight.isCurrentMatch
                ? currentMatchHighlightAlpha
                : matchHighlightAlpha
            let backgroundColor = Theme.primary.withAlphaComponent(backgroundAlpha)
            let isActiveLine: Bool
            if case .active = state { isActiveLine = true } else { isActiveLine = false }

            let textUTF16Length = (line.text as NSString).length
            let translationUTF16Length = (translation as NSString).length
            let textOffset = primaryIsTranslation ? translationUTF16Length + 1 : 0
            let translationOffset = primaryIsTranslation ? 0 : textUTF16Length + 1

            if rendersOriginal {
                // Preserve the V2 word-level spoken/unspoken foreground alpha split
                // on the active line instead of flattening matched words to full alpha.
                let textHighlightAttributes: [NSAttributedString.Key: Any] = isActiveLine
                    ? [.backgroundColor: backgroundColor]
                    : [.foregroundColor: Theme.playerText, .backgroundColor: backgroundColor]
                for localRange in highlight.textRanges
                where localRange.location != NSNotFound
                    && localRange.length > 0
                    && NSMaxRange(localRange) <= textUTF16Length {
                    let nsRange = NSRange(
                        location: textOffset + localRange.location,
                        length: localRange.length
                    )
                    if NSMaxRange(nsRange) <= attributed.length {
                        attributed.addAttributes(textHighlightAttributes, range: nsRange)
                    }
                }
            }

            if rendersTranslation {
                let translationHighlightAttributes: [NSAttributedString.Key: Any] = [
                    .foregroundColor: Theme.playerText,
                    .backgroundColor: backgroundColor,
                ]
                for localRange in highlight.translationRanges
                where localRange.location != NSNotFound
                    && localRange.length > 0
                    && NSMaxRange(localRange) <= translationUTF16Length {
                    let nsRange = NSRange(
                        location: translationOffset + localRange.location,
                        length: localRange.length
                    )
                    if NSMaxRange(nsRange) <= attributed.length {
                        attributed.addAttributes(translationHighlightAttributes, range: nsRange)
                    }
                }
            }
        }
        return attributed
    }

    /// Text height at a given width. Fonts and visible slots are identical in
    /// every state for a fixed display mode, so one measurement serves all of
    /// them.
    static func height(
        for line: LyricLine,
        width: CGFloat,
        display: TranscriptDisplayPreferences = TranscriptDisplayPreferences(),
        traits: UITraitCollection?
    ) -> CGFloat {
        let constraint = CGSize(width: max(width, 1), height: .greatestFiniteMagnitude)
        let options: NSStringDrawingOptions = [.usesLineFragmentOrigin, .usesFontLeading]
        return ceil(attributedText(for: line, state: .upcoming, display: display, traits: traits)
            .boundingRect(with: constraint, options: options, context: nil).height)
    }

    /// Paragraph gap between a line and its translation.
    static let translationParagraphSpacing: CGFloat = 6
}

// MARK: - Layout

/// Deterministic line layout: frames are computed from pre-measured text
/// heights (Dart `LyricLayout.compute`), so follow offsets are exact —
/// no self-sizing dance.
final class LyricsLinearLayout: UICollectionViewLayout {

    weak var view: LyricsView?

    private var frames: [CGRect] = []
    private var contentHeight: CGFloat = 0
    private var lastPreparedWidth: CGFloat = 0

    override func prepare() {
        super.prepare()
        guard let view, let collectionView else { return }
        let width = collectionView.bounds.width
        lastPreparedWidth = width

        let textWidth = width - LyricsView.horizontalPadding * 2
        var y = LyricsView.topPadding
        frames.removeAll(keepingCapacity: true)
        for (index, line) in view.lines.enumerated() {
            let height = LyricsTextStyling.height(
                for: line, width: textWidth, display: view.display,
                traits: collectionView.traitCollection
            )
            frames.append(CGRect(x: 0, y: y, width: width, height: height))
            y += height + LyricsView.lineGap
        }
        if !frames.isEmpty {
            y -= LyricsView.lineGap
            // Enough room under the last line for it to reach the anchor.
            y += max(
                LyricsView.bottomPadding,
                collectionView.bounds.height * (1 - LyricsView.activeAnchorFraction)
            )
        }
        contentHeight = y
    }

    override var collectionViewContentSize: CGSize {
        guard let collectionView else { return .zero }
        return CGSize(width: collectionView.bounds.width, height: contentHeight)
    }

    override func layoutAttributesForElements(in rect: CGRect) -> [UICollectionViewLayoutAttributes]? {
        frames.enumerated().compactMap { index, frame in
            guard frame.intersects(rect) else { return nil }
            return attributes(at: index, frame: frame)
        }
    }

    override func layoutAttributesForItem(at indexPath: IndexPath) -> UICollectionViewLayoutAttributes? {
        guard frames.indices.contains(indexPath.item) else { return nil }
        return attributes(at: indexPath.item, frame: frames[indexPath.item])
    }

    override func shouldInvalidateLayout(forBoundsChange newBounds: CGRect) -> Bool {
        // Width changes re-measure; vertical scrolls do not invalidate.
        newBounds.width != lastPreparedWidth
    }

    /// Offset putting the line's anchor point (the same relative height
    /// inside the line) on the viewport's anchor fraction, like SwiftUI's
    /// `scrollTo(anchor: UnitPoint(y: 0.3))`.
    func targetOffset(forLine index: Int, viewportHeight: CGFloat) -> CGFloat {
        guard frames.indices.contains(index), viewportHeight > 0 else { return 0 }
        let fraction = LyricsView.activeAnchorFraction
        return frames[index].minY + frames[index].height * fraction - viewportHeight * fraction
    }

    private func attributes(at index: Int, frame: CGRect) -> UICollectionViewLayoutAttributes {
        let attributes = UICollectionViewLayoutAttributes(forCellWith: IndexPath(item: index, section: 0))
        attributes.frame = frame
        return attributes
    }
}

// MARK: - Selection frame

/// The selected passage's frame: a thin outline with subtle corner marks and
/// warm-gold, draggable 44×44 top and bottom handles. Hit testing expands
/// beyond the frame's bounds so the outer half of each handle is touchable.
final class TranscriptSelectionFrameView: UIView {

    private static let handleSide: CGFloat = 6
    private static let radius: CGFloat = 6
    private static let pillWidth: CGFloat = 28
    private static let pillHeight: CGFloat = 4
    static let handleHitSize = CGSize(width: 44, height: 44)

    /// Fires while a top/bottom handle is dragged. The point is in the
    /// enclosing collection view's content coordinates.
    var onHandleDrag: ((LyricsSelectionMath.Edge, UIGestureRecognizer.State, CGPoint) -> Void)?

    private let cornerHandles = (0..<4).map { _ in UIView() }
    let topHandle = SelectionHandleView(edge: .top)
    let bottomHandle = SelectionHandleView(edge: .bottom)
    /// Pan recognizers attached to the handles, exposed so the host scroll
    /// view can defer its scroll pan until a handle drag fails.
    private(set) var panGestureRecognizers: [UIPanGestureRecognizer] = []
    /// True while the owner animates the frame to another range.
    var isMoving = false

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = true
        clipsToBounds = false
        isAccessibilityElement = false
        layer.borderWidth = Spacing.hairline
        layer.borderColor = Theme.playerText.withAlphaComponent(0.5).cgColor
        layer.cornerRadius = Self.radius
        layer.cornerCurve = .continuous
        for handle in cornerHandles {
            handle.backgroundColor = Theme.playerText.withAlphaComponent(0.9)
            handle.bounds = CGRect(x: 0, y: 0, width: Self.handleSide, height: Self.handleSide)
            handle.isUserInteractionEnabled = false
            addSubview(handle)
        }
        for handle in [topHandle, bottomHandle] {
            addSubview(handle)
            let pan = UIPanGestureRecognizer(target: self, action: #selector(handlePan(_:)))
            pan.maximumNumberOfTouches = 1
            pan.cancelsTouchesInView = true
            handle.addGestureRecognizer(pan)
            panGestureRecognizers.append(pan)
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    private var topHandleHitRect: CGRect {
        topHandle.frame.isEmpty
            ? CGRect(
                x: bounds.midX - Self.handleHitSize.width / 2,
                y: -Self.handleHitSize.height / 2,
                width: Self.handleHitSize.width,
                height: Self.handleHitSize.height
            )
            : topHandle.frame
    }

    private var bottomHandleHitRect: CGRect {
        bottomHandle.frame.isEmpty
            ? CGRect(
                x: bounds.midX - Self.handleHitSize.width / 2,
                y: bounds.height - Self.handleHitSize.height / 2,
                width: Self.handleHitSize.width,
                height: Self.handleHitSize.height
            )
            : bottomHandle.frame
    }

    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
        if super.point(inside: point, with: event) { return true }
        return topHandleHitRect.contains(point) || bottomHandleHitRect.contains(point)
    }

    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        guard !isHidden, alpha > 0.01, isUserInteractionEnabled else { return nil }
        let inTop = topHandleHitRect.contains(point)
        let inBottom = bottomHandleHitRect.contains(point)
        switch (inTop, inBottom) {
        case (true, true):
            // Overlapping 44 pt targets: pick the handle nearest this edge.
            let topDistance = abs(point.y - topHandleHitRect.midY)
            let bottomDistance = abs(point.y - bottomHandleHitRect.midY)
            return topDistance <= bottomDistance ? topHandle : bottomHandle
        case (true, false):
            return topHandle
        case (false, true):
            return bottomHandle
        case (false, false):
            // The frame body never intercepts taps or scrolls; only handles do.
            return nil
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let corners = [
            CGPoint(x: 0, y: 0), CGPoint(x: bounds.width, y: 0),
            CGPoint(x: 0, y: bounds.height), CGPoint(x: bounds.width, y: bounds.height),
        ]
        for (handle, corner) in zip(cornerHandles, corners) { handle.center = corner }
        let midX = bounds.width / 2
        topHandle.bounds = CGRect(origin: .zero, size: Self.handleHitSize)
        bottomHandle.bounds = CGRect(origin: .zero, size: Self.handleHitSize)
        topHandle.center = CGPoint(x: midX, y: 0)
        bottomHandle.center = CGPoint(x: midX, y: bounds.height)
    }

    @objc private func handlePan(_ recognizer: UIPanGestureRecognizer) {
        guard let handle = recognizer.view as? SelectionHandleView else { return }
        let location = recognizer.location(in: self)
        let contentPoint = superview?.convert(location, from: self) ?? location
        onHandleDrag?(handle.edge, recognizer.state, contentPoint)
    }
}

/// Interactive 44×44 handle hit area with a centered warm-gold pill glyph.
final class SelectionHandleView: UIView {
    let edge: LyricsSelectionMath.Edge
    private let pill = UIView()
    var onStep: ((Int) -> Void)?

    init(edge: LyricsSelectionMath.Edge) {
        self.edge = edge
        super.init(frame: .zero)
        isUserInteractionEnabled = true
        backgroundColor = .clear
        pill.backgroundColor = Theme.primary.withAlphaComponent(0.92)
        pill.layer.cornerRadius = 2
        pill.layer.cornerCurve = .continuous
        pill.isUserInteractionEnabled = false
        addSubview(pill)
        isAccessibilityElement = true
        accessibilityTraits = .adjustable
        accessibilityLabel = edge == .top ? "Adjust selection start" : "Adjust selection end"
        accessibilityHint = "Swipe up or down to resize the selection"
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func layoutSubviews() {
        super.layoutSubviews()
        pill.frame = CGRect(
            x: (bounds.width - 28) / 2,
            y: (bounds.height - 4) / 2,
            width: 28,
            height: 4
        )
    }

    override func accessibilityIncrement() { onStep?(1) }
    override func accessibilityDecrement() { onStep?(-1) }
}

/// `mm:ss` (or `h:mm:ss`) stamp for a line start.
enum LyricsTimestamp {
    static func string(milliseconds: Int) -> String {
        let total = max(milliseconds, 0) / 1000
        let hours = total / 3600
        let minutes = (total / 60) % 60
        let seconds = total % 60
        return hours > 0
            ? String(format: "%d:%02d:%02d", hours, minutes, seconds)
            : String(format: "%02d:%02d", minutes, seconds)
    }
}
