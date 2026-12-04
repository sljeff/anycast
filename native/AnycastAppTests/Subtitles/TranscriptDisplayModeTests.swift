import Foundation
import Testing
@testable import Anycast

struct TranscriptDisplayModeTests {

    private func makeDefaults() -> UserDefaults {
        let name = "TranscriptDisplayModeTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        return defaults
    }

    @Test("Defaults to bilingual when nothing is stored")
    func defaultsToBilingual() {
        #expect(TranscriptDisplayMode.current(in: makeDefaults()) == .bilingual)
    }

    @Test("Every mode survives a save and read")
    func roundTrip() {
        let defaults = makeDefaults()
        for mode in TranscriptDisplayMode.allCases {
            mode.save(in: defaults)
            #expect(TranscriptDisplayMode.current(in: defaults) == mode)
        }
    }

    @Test("An unknown stored value falls back to bilingual")
    func invalidValue() {
        let defaults = makeDefaults()
        defaults.set("sideways", forKey: TranscriptDisplayMode.defaultsKey)
        #expect(TranscriptDisplayMode.current(in: defaults) == .bilingual)
    }

    @Test("Modes shape a line as expected")
    func applyToLine() {
        let line = LyricLine(startMilliseconds: 500, text: "Hello", translation: "你好")
        #expect(TranscriptDisplayMode.original.apply(to: line)
            == LyricLine(startMilliseconds: 500, text: "Hello", translation: nil))
        #expect(TranscriptDisplayMode.bilingual.apply(to: line) == line)
        #expect(TranscriptDisplayMode.translation.apply(to: line)
            == LyricLine(startMilliseconds: 500, text: "你好", translation: nil))
    }

    @Test("Translation on top defaults to false and round-trips")
    func translationOnTopPersistence() {
        let defaults = makeDefaults()
        #expect(TranscriptDisplayMode.translationOnTop(in: defaults) == false)
        TranscriptDisplayMode.saveTranslationOnTop(true, in: defaults)
        #expect(TranscriptDisplayMode.translationOnTop(in: defaults))
        TranscriptDisplayMode.saveTranslationOnTop(false, in: defaults)
        #expect(TranscriptDisplayMode.translationOnTop(in: defaults) == false)
    }

    @Test("Translation on top swaps roles in bilingual mode")
    func translationOnTopSwaps() {
        let line = LyricLine(startMilliseconds: 500, text: "Hello", translation: "你好")
        #expect(TranscriptDisplayMode.bilingual.apply(to: line, translationOnTop: true)
            == LyricLine(startMilliseconds: 500, text: "你好", translation: "Hello"))
    }

    @Test("Translation on top leaves a line without a translation unchanged")
    func translationOnTopNoTranslation() {
        let line = LyricLine(startMilliseconds: 0, text: "Hello", translation: nil)
        #expect(TranscriptDisplayMode.bilingual.apply(to: line, translationOnTop: true) == line)
    }

    @Test("Translation on top is ignored in original and translation modes")
    func translationOnTopIgnored() {
        let line = LyricLine(startMilliseconds: 500, text: "Hello", translation: "你好")
        for mode in [TranscriptDisplayMode.original, .translation] {
            #expect(mode.apply(to: line, translationOnTop: true) == mode.apply(to: line))
        }
    }

    @Test("Translation mode keeps the original when a line has no translation")
    func translationFallback() {
        let line = LyricLine(startMilliseconds: 0, text: "Hello", translation: nil)
        #expect(TranscriptDisplayMode.translation.apply(to: line) == line)
    }
}
