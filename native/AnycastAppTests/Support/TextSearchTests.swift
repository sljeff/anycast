import Foundation
import Testing
@testable import Anycast

/// Shared `TextSearch` matching, script thresholds, all-ranges scanning, and
/// one-line meta snippet windowing.
struct TextSearchTests {

    // MARK: - Thresholds (CJK ≥ 1, Latin ≥ 2)

    @Test("Word-search threshold requires ≥2 chars for Latin and ≥1 char for CJK")
    func thresholds() {
        #expect(!TextSearch.meetsThreshold(""))
        #expect(!TextSearch.meetsThreshold("   \n\t "))
        #expect(!TextSearch.meetsThreshold("r"))
        #expect(!TextSearch.meetsThreshold(" r "))
        #expect(!TextSearch.meetsThreshold("é"))
        #expect(TextSearch.meetsThreshold("re"))
        #expect(TextSearch.meetsThreshold(" re "))
        #expect(TextSearch.meetsThreshold("café"))

        // Single CJK character meets threshold immediately.
        #expect(TextSearch.meetsThreshold("配"))
        #expect(TextSearch.meetsThreshold(" 配方 "))
        #expect(TextSearch.meetsThreshold("食"))
        // Japanese Kana & Korean Hangul also count as CJK.
        #expect(TextSearch.meetsThreshold("あ"))
        #expect(TextSearch.meetsThreshold("한"))
        // Mixed 1 Latin + 1 CJK passes because CJK is present.
        #expect(TextSearch.meetsThreshold("a配"))
    }

    // MARK: - Matching (English, Chinese, mixed, diacritics, width)

    @Test("Case-insensitive English substring matching and allRanges")
    func englishMatching() {
        let text = "Secret Recipe: every family recipe has two recipes."
        #expect(TextSearch.contains("recipe", in: text))
        #expect(TextSearch.contains("RECIPE", in: text))
        #expect(!TextSearch.contains("velvet", in: text))

        let ranges = TextSearch.allRanges(of: "recipe", in: text)
        #expect(ranges.count == 3)
        let matchedSlices = ranges.map { String(text[$0]) }
        #expect(matchedSlices == ["Recipe", "recipe", "recipe"])
    }

    @Test("Chinese and mixed CJK-English matching")
    func chineseAndMixedMatching() {
        let zh = "老字号凉茶铺从不外传的草本配方，如何在三代人手里留住原配方。"
        let zhRanges = TextSearch.allRanges(of: "配方", in: zh)
        #expect(zhRanges.count == 2)
        #expect(zhRanges.map { String(zh[$0]) } == ["配方", "配方"])

        let mixed = "节目第 897 期讨论了 AI配方 与 Home Recipe 的区别，ai配方 很难复刻。"
        let mixedRanges = TextSearch.allRanges(of: "AI配方", in: mixed)
        #expect(mixedRanges.count == 2)
        #expect(mixedRanges.map { String(mixed[$0]) } == ["AI配方", "ai配方"])
    }

    @Test("Diacritic- and width-insensitive matching preserves whole grapheme clusters")
    func diacriticsAndFullwidth() {
        let nfc = "Samin’s café résumé and naïve soufflé"
        #expect(TextSearch.contains("cafe", in: nfc))
        #expect(TextSearch.contains("RESUME", in: nfc))
        #expect(TextSearch.contains("naive", in: nfc))
        #expect(TextSearch.contains("souffle", in: nfc))

        let nfcRanges = TextSearch.allRanges(of: "cafe", in: nfc)
        #expect(nfcRanges.map { String(nfc[$0]) } == ["café"])

        // NFD decomposed accents (`e` + U+0301) stay attached to the base character.
        let nfd = "Morning cafe\u{0301}s and evening cafe\u{0301}"
        let nfdRanges = TextSearch.allRanges(of: "cafe", in: nfd)
        #expect(nfdRanges.count == 2)
        for range in nfdRanges {
            #expect(String(nfd[range]) == "cafe\u{0301}")
        }

        // Fullwidth ASCII folds to standard ASCII.
        let fullwidth = "百年 ＲＥＣＩＰＥ 档案"
        let fwRanges = TextSearch.allRanges(of: "recipe", in: fullwidth)
        #expect(fwRanges.count == 1)
        #expect(fwRanges.first.map { String(fullwidth[$0]) } == "ＲＥＣＩＰＥ")
    }

    @Test("allRanges guards zero-length collation matches through endIndex without crashing")
    func allRangesZeroLengthAtEndIndexGuard() {
        let zeroWeightQueries = [
            "\u{0301}", // combining acute accent (folds to zero primary weight under .diacriticInsensitive)
            "\u{0300}", // combining grave accent
            "\u{00AD}", // soft hyphen
            "\u{200B}", // zero-width space
            "\u{034F}", // combining grapheme joiner
            "\u{FE0F}", // variation selector-16
        ]
        let haystacks = [
            "a",
            "abc",
            "cafe\u{0301}",
            "test\u{FE0F}",
            "trailing\u{00AD}",
        ]
        for query in zeroWeightQueries {
            for haystack in haystacks {
                let ranges = TextSearch.allRanges(of: query, in: haystack)
                for range in ranges {
                    #expect(!range.isEmpty)
                    #expect(range.lowerBound >= haystack.startIndex)
                    #expect(range.upperBound <= haystack.endIndex)
                }
            }
        }
    }

    // MARK: - Snippet windowing (Latin 16–20 word boundary, CJK 6–8, start/end, intact word)

    @Test("Latin snippet keeps 16–20 pre-context chars cut cleanly on a word boundary")
    func latinWordBoundaryWindowing() throws {
        let text = "Every cousin in our family swore they owned the only authentic dumpling recipe from Harbin."
        let snippet = try #require(TextSearch.snippet(for: "recipe", in: text))

        #expect(snippet.hasLeadingEllipsis)
        #expect(snippet.text.hasPrefix("…"))
        #expect(String(snippet.text[snippet.matchRange]) == "recipe")

        // Strip leading ellipsis and measure pre-context before "recipe".
        let withoutEllipsis = String(snippet.text.dropFirst())
        let matchInTrimmed = try #require(withoutEllipsis.range(of: "recipe"))
        let preContext = String(withoutEllipsis[..<matchInTrimmed.lowerBound])
        // "authentic dumpling " is 19 chars (within 16...20) and starts on a word boundary.
        #expect(preContext == "authentic dumpling ")
        #expect((16...20).contains(preContext.count))
    }

    @Test("Latin snippet snaps forward to the next word boundary when a long word spans 16–20")
    func latinLongWordNeverCutMidWord() throws {
        let text = "The committee internationally standardized recipe cards across libraries."
        let snippet = try #require(TextSearch.snippet(for: "recipe", in: text))

        #expect(snippet.hasLeadingEllipsis)
        // "internationally" spans across -20...-16, so window snaps cleanly to "standardized ".
        #expect(snippet.text == "…standardized recipe cards across libraries.")
        #expect(String(snippet.text[snippet.matchRange]) == "recipe")
    }

    @Test("Substring match never cuts the enclosing matched word")
    func neverCutsMatchedWord() throws {
        let text = "Archivists in Georgia compared handwriting against unauthenticated counterrecipes yesterday."
        let snippet = try #require(TextSearch.snippet(for: "recipe", in: text))

        #expect(snippet.hasLeadingEllipsis)
        #expect(snippet.text.contains("counterrecipes"))
        #expect(String(snippet.text[snippet.matchRange]) == "recipe")
    }

    @Test("CJK snippet keeps 6–8 characters of pre-context and skips leading punctuation")
    func cjkWindowing() throws {
        let text = "亚特兰大周日特刊登出了一张照片，木桌上摊开着一本药房老配方笔记本。"
        let snippet = try #require(TextSearch.snippet(for: "配方", in: text))

        #expect(snippet.hasLeadingEllipsis)
        #expect(snippet.text.hasPrefix("…"))
        #expect(String(snippet.text[snippet.matchRange]) == "配方")

        let withoutEllipsis = String(snippet.text.dropFirst())
        let hit = try #require(withoutEllipsis.range(of: "配方"))
        let pre = String(withoutEllipsis[..<hit.lowerBound])
        #expect((6...8).contains(pre.count), "CJK pre-context was '\(pre)' (\(pre.count) chars)")
        #expect(!pre.hasPrefix("，"))
    }

    @Test("Mixed CJK and English pre-context avoids slicing embedded Latin words")
    func mixedWindowing() throws {
        // English query after Chinese pre-context uses compact CJK window.
        let zhThenEn = "这一期节目深入讨论了百年老字号代代相传的 secret recipe 背后的故事"
        let s1 = try #require(TextSearch.snippet(for: "recipe", in: zhThenEn))
        #expect(s1.hasLeadingEllipsis)
        #expect(String(s1.text[s1.matchRange]) == "recipe")
        #expect(s1.text.contains("secret recipe"))

        // CJK query after embedded English word does not leave a broken word fragment.
        let embedded = "这一期节目深入讨论了百年老字号在 iPhone 上记录的配方故事"
        let s2 = try #require(TextSearch.snippet(for: "配方", in: embedded))
        #expect(s2.hasLeadingEllipsis)
        #expect(!s2.text.hasPrefix("…Phone"))
        #expect(!s2.text.hasPrefix("…hone"))
        #expect(!s2.text.hasPrefix("…ne"))
        #expect(String(s2.text[s2.matchRange]) == "配方")
    }

    @Test("Hits near the start omit leading ellipsis; hits at the very end preserve the matched word")
    func hitNearStartAndEnd() throws {
        // Hit at index 0.
        let atStart = try #require(TextSearch.snippet(for: "recipe", in: "Recipes handed down without scales."))
        #expect(!atStart.hasLeadingEllipsis)
        #expect(!atStart.text.hasPrefix("…"))
        #expect(atStart.text == "Recipes handed down without scales.")
        #expect(String(atStart.text[atStart.matchRange]) == "Recipe")

        // Hit within 20 Latin chars of start ("Coca-Cola calls the " == 20 chars).
        let nearStartLatin = try #require(
            TextSearch.snippet(for: "recipe", in: "Coca-Cola calls the recipe a secret.")
        )
        #expect(!nearStartLatin.hasLeadingEllipsis)
        #expect(nearStartLatin.text == "Coca-Cola calls the recipe a secret.")

        // Hit within 8 CJK chars of start ("外婆手抄的家传老" == 8 chars).
        let nearStartCJK = try #require(
            TextSearch.snippet(for: "配方", in: "外婆手抄的家传老配方一直放在抽屉里")
        )
        #expect(!nearStartCJK.hasLeadingEllipsis)
        #expect(nearStartCJK.text == "外婆手抄的家传老配方一直放在抽屉里")

        // Hit at the very end of a long string, plus internal newline collapsing.
        let atEnd = try #require(
            TextSearch.snippet(
                for: "recipe",
                in: "Three nervous wedding toasts,\nand one borrowed Tuscan soup   recipe"
            )
        )
        #expect(atEnd.hasLeadingEllipsis)
        #expect(!atEnd.text.contains("\n"))
        #expect(atEnd.text.hasSuffix("recipe"))
        #expect(String(atEnd.text[atEnd.matchRange]) == "recipe")
    }
}
