import UIKit
import Testing
@testable import Anycast

@MainActor
struct ExpandableTextTests {
    private func make(_ text: String, width: CGFloat = 200) -> ExpandableText {
        let view = ExpandableText(text: text)
        view.traitOverrides.preferredContentSizeCategory = .large
        view.frame = CGRect(x: 0, y: 0, width: width, height: 60)
        view.layoutIfNeeded()
        return view
    }

    private func label(_ view: ExpandableText) -> UILabel { view.subviews.compactMap { $0 as? UILabel }.first! }

    @Test("Fitting text has no token, button trait, or tap action")
    func shortText() {
        let view = make("Short line")
        #expect(!view.isTruncated)
        #expect(label(view).text == "Short line")
        #expect(!view.accessibilityTraits.contains(.button))
        #expect(view.accessibilityValue == nil)
        var toggled = false
        view.onToggle = { _ in toggled = true }
        view.handleTap()
        #expect(!toggled)
    }

    @Test("Two lines fit; a third line adds an accented trailing more token")
    func boundary() {
        #expect(!make("First line\nSecond line", width: 300).isTruncated)
        let view = make("First line\nSecond line\nThird line", width: 300)
        #expect(view.isTruncated)
        #expect(label(view).text?.hasSuffix(String(localized: "… more")) == true)
        let text = label(view).attributedText!
        #expect(text.attribute(.foregroundColor, at: text.length - 1, effectiveRange: nil) as? UIColor == Theme.primary)
        #expect(view.accessibilityLabel == "First line\nSecond line\nThird line")
        #expect(view.accessibilityTraits.contains(.button))
        #expect(view.accessibilityValue == String(localized: "Collapsed"))
    }

    @Test("Tapping the view toggles both directions and exposes the full-text accessibility label")
    func toggle() {
        let full = String(repeating: "word ", count: 80).trimmingCharacters(in: .whitespaces)
        let view = make(full)
        view.handleTap()
        #expect(view.isExpanded)
        #expect(label(view).text == full + String(localized: " less"))
        #expect(view.accessibilityValue == String(localized: "Expanded"))
        #expect(view.accessibilityLabel == full)
        #expect(view.accessibilityActivate())
        #expect(!view.isExpanded)
        #expect(view.accessibilityValue == String(localized: "Collapsed"))
        #expect(label(view).text?.hasSuffix(String(localized: "… more")) == true)
    }

    @Test("Blank lines collapse in fitting, collapsed and expanded text")
    func blankLineCollapse() {
        let fitting = make("one\n\n\ntwo", width: 300)
        #expect(!fitting.isTruncated)
        #expect(label(fitting).text == "one\ntwo")
        let view = make(Array(repeating: "paragraph", count: 20).joined(separator: "\n\n"))
        #expect(label(view).text?.contains("\n\n") == false)
        view.handleTap()
        #expect(label(view).text?.contains("\n\n") == false)
        #expect(view.accessibilityLabel?.contains("\n\n") == false)
    }

    @Test("Width and Dynamic Type changes recompute truncation; composed characters stay intact")
    func measurementChanges() {
        let view = make(String(repeating: "👨‍👩‍👧‍👦 café ", count: 40), width: 90)
        #expect(view.isTruncated)
        view.frame.size.width = 1000
        view.setNeedsLayout()
        view.layoutIfNeeded()
        #expect(!view.isTruncated)
        #expect(label(view).text == view.normalizedText)
        view.frame.size.width = 200
        view.traitOverrides.preferredContentSizeCategory = .accessibilityExtraExtraExtraLarge
        view.setNeedsLayout()
        view.layoutIfNeeded()
        #expect(view.isTruncated)
        #expect(!label(view).text!.contains("�"))
        let body = String(label(view).text!.dropLast(String(localized: "… more").count))
        #expect(Array(view.normalizedText).starts(with: Array(body)))
    }

    @Test("Two fallback-font lines fit without a token and truncation fills both lines")
    func fallbackFontLines() {
        let view = make("👨‍👩‍👧‍👦 café 中文\n👨‍👩‍👧‍👦 café 中文", width: 300)
        #expect(!view.isTruncated)
        #expect(label(view).text == view.normalizedText)
        view.text += "\nA third line"
        view.layoutIfNeeded()
        #expect(view.isTruncated)
        #expect(label(view).text?.contains("\n") == true)
        #expect(label(view).text?.hasSuffix(String(localized: "… more")) == true)
    }

    @Test("The host receives state changes and can retain full text during a collapse")
    func hostOwnsTransition() {
        let view = make(String(repeating: "word ", count: 80))
        var changes: [Bool] = []
        view.onToggle = { expanded in
            changes.append(expanded)
            view.setExpanded(expanded, retainingFullText: !expanded)
        }
        view.handleTap()
        view.handleTap()
        #expect(changes == [true, false])
        #expect(!view.isExpanded)
        #expect(label(view).text?.hasSuffix(String(localized: " less")) == true)
        view.finishTransition()
        #expect(label(view).text?.hasSuffix(String(localized: "… more")) == true)
        #expect(view.layer.animationKeys()?.isEmpty != false)
    }
}
