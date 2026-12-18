import Foundation
import Testing
import AnycastKit

/// On-device Moment Markdown export: grouping by show/episode, multi-line
/// blockquotes, timestamps, optional translation/note, and user-text escaping.
struct MomentMarkdownExporterTests {

    private func moment(
        enclosureURL: String = "https://example.test/a.mp3",
        episodeTitle: String = "Episode",
        showTitle: String = "Show",
        start: Int,
        end: Int? = nil,
        text: String,
        translation: String? = nil,
        note: String? = nil,
        source: MomentSource = .transcript
    ) -> Moment {
        Moment(
            enclosureURL: enclosureURL,
            rssFeedURL: nil,
            episodeTitle: episodeTitle,
            showTitle: showTitle,
            artworkURL: nil,
            startMilliseconds: start,
            endMilliseconds: end ?? start,
            text: text,
            translation: translation,
            note: note,
            source: source,
            createdAt: Date(timeIntervalSince1970: 1_000)
        )
    }

    @Test("Empty input exports an empty document")
    func empty() {
        #expect(MomentMarkdownExporter.markdown(for: []) == "")
        #expect(MomentMarkdownExporter.export([]) == "")
        #expect(MomentMarkdownExporter.data(for: []).isEmpty)
    }

    @Test("Content is grouped by show and episode with timestamps, blockquotes, translation and note")
    func groupingAndLayout() throws {
        let b = moment(
            enclosureURL: "https://example.test/b.mp3",
            episodeTitle: "Beta Episode",
            showTitle: "Beta Show",
            start: 61_000,
            text: "Beta quote",
            source: .summaryQuote
        )
        let a1 = moment(
            enclosureURL: "https://example.test/a.mp3",
            episodeTitle: "Alpha Episode",
            showTitle: "Alpha Show",
            start: 731_000,
            end: 754_000,
            text: "First line\nSecond line",
            translation: "第一行\n第二行",
            note: "Worth remembering"
        )
        let a2 = moment(
            enclosureURL: "https://example.test/a.mp3",
            episodeTitle: "Alpha Episode",
            showTitle: "Alpha Show",
            start: 10_000,
            text: "Earlier line"
        )

        let markdown = MomentMarkdownExporter.markdown(for: [b, a1, a2])
        let data = MomentMarkdownExporter.data(for: [b, a1, a2])
        #expect(String(data: data, encoding: .utf8) == markdown)

        #expect(markdown.hasPrefix("# Moments\n"))
        // Shows and episodes are grouped and sorted deterministically.
        let alphaRange = try #require(markdown.range(of: "## Alpha Show"))
        let betaRange = try #require(markdown.range(of: "## Beta Show"))
        #expect(alphaRange.lowerBound < betaRange.lowerBound)
        #expect(markdown.components(separatedBy: "### Alpha Episode").count == 2, "one episode heading groups both quotes")
        #expect(markdown.components(separatedBy: "### Beta Episode").count == 2)

        // Multi-line quote has a blockquote marker on every line.
        #expect(markdown.contains("> First line\n> Second line"))
        #expect(markdown.contains("> Earlier line"))
        #expect(markdown.contains("> Beta quote"))
        // Timestamp range, translation, note and summary source metadata.
        #expect(markdown.contains("**12:11 – 12:34**"))
        #expect(markdown.contains("*Translation:* 第一行\n第二行"))
        #expect(markdown.contains("**Note:** Worth remembering"))
        #expect(markdown.components(separatedBy: "**12:11 – 12:34**").count == 2)
    }

    @Test("User-controlled titles, quotes, notes and links are escaped from Markdown structure")
    func escaping() {
        #expect(MomentMarkdownExporter.escape("Hi *there* [link](url) _x_ `code` #1")
            == "Hi \\*there\\* \\[link\\]\\(url\\) \\_x\\_ \\`code\\` \\#1")
        #expect(MomentMarkdownExporter.escapeLinkDestination("https://example.test/a (b)?x=1&y=2")
            == "https://example.test/a%20\\(b\\)?x=1&y=2")

        let injected = moment(
            episodeTitle: "Episode [evil](https://example.test) *bold*",
            showTitle: "# Show _title_",
            start: 1_000,
            text: "- not a list\n> not a nested quote *emph*",
            translation: "translation [x](y)",
            note: "# note heading\n- note item `code`"
        )
        let markdown = MomentMarkdownExporter.markdown(for: [injected])

        #expect(markdown.contains("## \\# Show \\_title\\_"))
        #expect(markdown.contains("### Episode \\[evil\\]\\(https://example.test\\) \\*bold\\*"))
        #expect(MomentMarkdownExporter.escape("1. ordered") == "1\\. ordered")
        // Every quote line remains inside the blockquote, with Markdown syntax escaped.
        #expect(markdown.contains("> \\- not a list\n> \\> not a nested quote \\*emph\\*"))
        #expect(markdown.contains("*Translation:* translation \\[x\\]\\(y\\)"))
        #expect(markdown.contains("**Note:** \\# note heading\n\\- note item \\`code\\`"))
        #expect(!markdown.contains("[evil](https://example.test)"))
        #expect(!markdown.contains("## # Show"))
        #expect(!markdown.contains("**Note:** # note heading"))
    }

    @Test("Setext/entity escaping, flattened multiline headings, and CRLF link normalization")
    func hardenedEscaping() {
        #expect(MomentMarkdownExporter.escape("Title\n===") == "Title\n\\=\\=\\=")
        #expect(MomentMarkdownExporter.escape("&copy;") == "\\&copy;")
        #expect(MomentMarkdownExporter.escape("a\r\nb") == "a\nb")
        #expect(MomentMarkdownExporter.escapeLinkDestination("https://example.test/a\r\nb")
            == "https://example.test/a%20b")
        #expect(MomentMarkdownExporter.escapeLinkDestination("https://example.test/a\rb")
            == "https://example.test/a%20b")

        let moment = moment(
            episodeTitle: "Episode line one\nEpisode line two",
            showTitle: "Show line one\nShow line two",
            start: 1_000,
            text: "Setext title\n===",
            note: "Q&A &copy; text"
        )
        let markdown = MomentMarkdownExporter.markdown(for: [moment])
        #expect(markdown.contains("## Show line one Show line two"))
        #expect(markdown.contains("### Episode line one Episode line two"))
        #expect(!markdown.contains("\n===\n"))
        #expect(markdown.contains("> Setext title\n> \\=\\=\\="))
        #expect(markdown.contains("**Note:** Q\\&A \\&copy; text"))
    }
}
