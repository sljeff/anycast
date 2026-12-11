import Foundation
import Testing
@testable import AnycastKit

/// `TranslationRow` storage compatibility: V2 rows carry `id` on every
/// segment, legacy V1 rows do not. Both shapes must decode without a schema
/// migration, and the raw JSON stays readable by LRC/export paths.
struct TranslationStorageTests {

    @Test("v2Segments decodes V2 rows (with ids) and legacy V1 rows (without)")
    func v2SegmentsDecodesBothShapes() throws {
        let v2 = TranslationRow(
            enclosureUrl: "https://example.test/ep.mp3",
            status: "succeeded",
            translation: #"[{"id":3,"start":0.0,"end":4.0,"text":"你好"},{"id":8,"start":4.5,"end":9.0,"text":"世界"}]"#,
            language: "zh"
        )
        let v2Segments = try #require(v2.v2Segments)
        #expect(v2Segments.count == 2)
        #expect(v2Segments[0].id == 3)
        #expect(v2Segments[0].text == "你好")
        #expect(v2Segments[1].id == 8)

        let legacy = TranslationRow(
            enclosureUrl: "https://example.test/ep.mp3",
            status: "succeeded",
            translation: #"[{"start":0.0,"end":4.0,"text":"你好"}]"#,
            language: "zh"
        )
        let legacySegments = try #require(legacy.v2Segments)
        #expect(legacySegments.count == 1)
        #expect(legacySegments[0].id == nil)
        #expect(legacySegments[0].text == "你好")
    }

    @Test("segments keeps decoding V2 and V1 rows for LRC and export")
    func segmentsDecodesBothShapes() throws {
        for json in [
            #"[{"id":1,"start":0.0,"end":4.0,"text":"你好"}]"#,
            #"[{"start":0.0,"end":4.0,"text":"你好"}]"#,
        ] {
            let row = TranslationRow(translation: json, language: "zh")
            let segments = try #require(row.segments)
            #expect(segments.first?.start == 0)
            #expect(segments.first?.end == 4)
            #expect(segments.first?.text == "你好")
        }

        // Empty / "null" payloads stay absent instead of decoding as rubbish.
        #expect(TranslationRow(translation: "").v2Segments == nil)
        #expect(TranslationRow(translation: "null").v2Segments == nil)
        #expect(TranslationRow(translation: "not json").v2Segments == nil)
    }

    @Test("V2TranslationSegment.encode writes ids and round-trips through both decoders")
    func encodeRoundTrip() throws {
        let segments = [
            V2TranslationSegment(id: 0, start: 0, end: 4, text: "你好"),
            V2TranslationSegment(id: nil, start: 4.5, end: 9.25, text: "A \"quote\" / slash"),
        ]
        let json = V2TranslationSegment.encode(segments)
        #expect(json.contains(#""id":0"#))
        #expect(json.contains(#""start":0.0"#), "integral doubles keep Dart's .0 form")

        let decoded = try JSONDecoder().decode([V2TranslationSegment].self, from: Data(json.utf8))
        #expect(decoded == segments)

        let row = TranslationRow(translation: json, language: "zh")
        #expect(row.v2Segments == segments)
        #expect(row.segments?.first?.text == "你好")
    }
}
