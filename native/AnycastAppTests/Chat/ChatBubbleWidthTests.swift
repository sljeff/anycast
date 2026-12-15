import UIKit
import Testing
@testable import Anycast

/// Regression for the long-token overflow: the bubble's 0.75×viewport width
/// cap, the edge-pinned margins, and a `.required` horizontal compression
/// resistance on the text label are jointly unsatisfiable when an AI reply
/// contains a long unbreakable URL — Auto Layout broke the cap and the
/// bubble extended past the list. The label now yields (750) and word
/// wrapping breaks the overlong token per character, so the cap must hold.
@MainActor
struct ChatBubbleWidthTests {

    @Test("listener messages sit in a player-palette bubble; replies read on the sheet")
    func bubblesUseV2Colors() {
        let human = ChatBubbleView(frame: .zero)
        human.configure(with: ChatMessage(
            id: UUID(), author: .human, createdAt: Date(), text: "Hello"
        ))
        let assistant = ChatBubbleView(frame: .zero)
        assistant.configure(with: ChatMessage(
            id: UUID(), author: .ai, createdAt: Date(), text: "Hi"
        ))

        for style in [UIUserInterfaceStyle.light, .dark] {
            let traits = UITraitCollection(userInterfaceStyle: style)
            #expect(human.bubble.backgroundColor?.resolvedColor(with: traits)
                == ChatBubbleView.humanFill.resolvedColor(with: traits))
            #expect(assistant.bubble.backgroundColor == .clear)
        }
    }

    @Test("bubble width cap holds for a long unbreakable URL")
    func longURLKeepsBubbleInsideCap() {
        let host = UIView(frame: CGRect(x: 0, y: 0, width: 402, height: 600))
        let bubble = ChatBubbleView(frame: .zero)
        bubble.configure(
            with: ChatMessage(
                id: UUID(),
                author: .ai,
                createdAt: Date(),
                text: "https://example.com/very/long/path/segments/that/keep/going/and/going/and/going?q=\(String(repeating: "x", count: 180))"
            )
        )
        bubble.translatesAutoresizingMaskIntoConstraints = false
        host.addSubview(bubble)
        // The view's own cap constant at init is the default viewportWidth
        // 320 (apply() later multiplies the 0.75 fraction); either way it
        // sits well below the text's single-line width.
        NSLayoutConstraint.activate([
            bubble.leadingAnchor.constraint(equalTo: host.leadingAnchor),
            bubble.topAnchor.constraint(equalTo: host.topAnchor, constant: 8),
        ])
        host.layoutIfNeeded()

        #expect(
            bubble.bounds.width <= 320.5,
            "bubble laid out at \(bubble.bounds.width) pt — the width cap broke"
        )
        #expect(bubble.frame.maxX <= host.bounds.maxX, "bubble extends past the list width")
    }

    @Test("a cell sized for the placeholder re-wraps at full width when reconfigured with a long reply")
    func reconfiguredLongTextIsNotNarrowStrip() {
        let long = String(repeating: "A long assistant reply that must wrap across several lines. ", count: 6)
        for author in [ChatMessage.Author.ai, .human] {
            // In a window so constraint invalidation propagates as on device.
            let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 900))
            let host = UIView(frame: window.bounds)
            window.addSubview(host)
            window.isHidden = false
            let view = ChatBubbleView(frame: .zero)
            view.translatesAutoresizingMaskIntoConstraints = false
            host.addSubview(view)
            NSLayoutConstraint.activate([
                view.leadingAnchor.constraint(equalTo: host.leadingAnchor),
                view.topAnchor.constraint(equalTo: host.topAnchor),
            ])
            view.configure(with: ChatMessage(id: UUID(), author: .ai, createdAt: Date(), text: "..."))
            host.layoutIfNeeded()

            view.configure(with: ChatMessage(id: UUID(), author: author, createdAt: Date(), text: long))
            host.layoutIfNeeded()

            // Self-sizing as the collection cell does.
            let fitted = view.systemLayoutSizeFitting(
                CGSize(width: 390, height: UIView.layoutFittingCompressedSize.height),
                withHorizontalFittingPriority: .fittingSizeLevel,
                verticalFittingPriority: .fittingSizeLevel
            )
            #expect(fitted.width > 200, "\(author): fitted \(fitted) — one-character strip")
            #expect(fitted.height < 400, "\(author): fitted \(fitted)")
        }
    }

    @Test("a failed message is dimmed and shows the resend button, which calls back")
    func failedMessageShowsResend() {
        let bubble = ChatBubbleView(frame: .zero)
        var resent = false
        bubble.onResend = { resent = true }
        bubble.configure(with: ChatMessage(
            id: UUID(), author: .human, createdAt: Date(), text: "And when it's cold?",
            deliveryState: .failed
        ))
        let host = UIView(frame: CGRect(x: 0, y: 0, width: 402, height: 300))
        bubble.translatesAutoresizingMaskIntoConstraints = false
        host.addSubview(bubble)
        NSLayoutConstraint.activate([
            bubble.trailingAnchor.constraint(equalTo: host.trailingAnchor),
            bubble.topAnchor.constraint(equalTo: host.topAnchor),
        ])
        host.layoutIfNeeded()

        let button = Self.buttons(in: bubble).first
        #expect(button?.isHidden == false)
        #expect((button?.bounds.height ?? 0) >= 44)
        #expect(bubble.bubble.alpha < 1)
        button?.sendActions(for: .touchUpInside)
        #expect(resent)

        bubble.configure(with: ChatMessage(
            id: UUID(), author: .human, createdAt: Date(), text: "ok"
        ))
        #expect(Self.buttons(in: bubble).first?.isHidden == true)
        #expect(bubble.bubble.alpha == 1)
    }

    @Test("assistant replies render Markdown and link all inline timestamps")
    func assistantReplyRendersMarkdownAndInlineTimestamps() throws {
        let reply = """
        ### 节目摘要
        - **开场** (0:26-7:58)：介绍背景
        - **核心讨论** (12:52-22:30)：深入分析
        - **结语** (45:10)：总结观点
        """
        let rendered = EpisodeChapters.linkingTimestamps(in: ChatMarkdownRenderer.render(reply))
        let plain = rendered.string
        #expect(!plain.contains("**"))
        #expect(!plain.contains("###"))
        #expect(plain.contains("• 开场"))

        var targets: [Int] = []
        rendered.enumerateAttribute(.link, in: NSRange(location: 0, length: rendered.length)) { value, _, _ in
            if let url = value as? URL, let ms = EpisodeChapters.seekTarget(of: url) {
                targets.append(ms)
            }
        }
        #expect(targets == [26_000, 478_000, 772_000, 1_350_000, 2_710_000])
    }

    @Test("Markdown handles mid-stream unclosed syntax without losing text")
    func markdownHandlesMidStreamUnclosedSyntax() {
        let partial = "这期节目主要讨论了 **经济周期与 *通胀"
        let rendered = ChatMarkdownRenderer.render(partial)
        #expect(rendered.string.contains("经济周期"))
        #expect(rendered.string.contains("通胀"))
    }

    @Test("Markdown preserves web links, inline code, ordered lists, and CJK bold")
    func markdownHandlesCommonLLMOutputs() throws {
        let reply = """
        1. **第一点**：参考 [节目官网](https://example.com/12:30) 的说明，重点在 08:15。
        2. 使用 `Whisper` 模型转写，*英文术语* 保持原样。

        > 引用一句话（不吞字）
        """
        let rendered = EpisodeChapters.linkingTimestamps(in: ChatMarkdownRenderer.render(reply))
        let plain = rendered.string
        #expect(plain.contains("1. 第一点"))
        #expect(plain.contains("节目官网"))
        #expect(plain.contains("Whisper"))
        #expect(plain.contains("引用一句话"))

        let webRange = (plain as NSString).range(of: "节目官网")
        let webURL = try #require(rendered.attribute(.link, at: webRange.location, effectiveRange: nil) as? URL)
        #expect(webURL.absoluteString == "https://example.com/12:30")

        let tsRange = (plain as NSString).range(of: "08:15")
        let seekURL = try #require(rendered.attribute(.link, at: tsRange.location, effectiveRange: nil) as? URL)
        #expect(EpisodeChapters.seekTarget(of: seekURL) == 495_000)
    }

    @Test("Markdown handles empty and whitespace-only input safely")
    func markdownHandlesEmptyInput() {
        #expect(ChatMarkdownRenderer.render("").string == "")
        #expect(ChatMarkdownRenderer.render("   \n\n  ").string == "   \n\n  ")
    }

    private static func buttons(in view: UIView) -> [UIButton] {
        view.subviews.flatMap { sub in
            (sub as? UIButton).map { [$0] } ?? buttons(in: sub)
        }
    }
}
