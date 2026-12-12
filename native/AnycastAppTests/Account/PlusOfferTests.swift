import Testing
@testable import Anycast

/// The shared Plus statement: every number comes from the quota constants or
/// the translation list, never from a literal in copy.
struct PlusOfferTests {

    @Test("Numbers come from the app's own constants")
    func numbers() {
        #expect(PlusOffer.freeTotal == AccountPageModel.freeTotal)
        #expect(PlusOffer.plusTotal == AccountPageModel.plusTotal)
        #expect(PlusOffer.languageCount == 11)
        #expect(PlusOffer.transcriptsLine == "100 AI transcripts a month")
        #expect(PlusOffer.shortLine == "AI transcripts · bilingual subtitles")
        #expect(PlusOffer.freePitch == "10 free AI transcripts")
    }

    @Test("Three listener-side benefits, none of which promise a price or a trial")
    func benefits() {
        let benefits = PlusOffer.benefits()
        #expect(benefits.map(\.icon) == [.transcripts, .subtitles, .account])
        #expect(benefits.map(\.title) == [
            "100 AI transcripts a month", "Bilingual subtitles", "Follows your account",
        ])
        for benefit in benefits {
            #expect(!benefit.title.contains("$"))
            #expect(!benefit.detail.lowercased().contains("trial"))
        }
        #expect(PlusOffer.benefits()[0].detail == "Free accounts get 10 in total")
    }

    @Test("Plate line: the offer, or the plain fact that the free pool is gone")
    func plateSubtitle() {
        #expect(PlusOffer.plateSubtitle(remaining: nil, signedIn: false) == "AI transcripts · bilingual subtitles")
        #expect(PlusOffer.plateSubtitle(remaining: 0, signedIn: false) == "AI transcripts · bilingual subtitles")
        #expect(PlusOffer.plateSubtitle(remaining: 3, signedIn: true) == "AI transcripts · bilingual subtitles")
        #expect(PlusOffer.plateSubtitle(remaining: 0, signedIn: true) == "You've used all 10 free transcripts")
    }

    @Test("Entry copy leads with capabilities; only the detailed breakdown repeats the monthly number")
    func entryCopyOmitsQuotaNumber() {
        let quota = "\(PlusOffer.plusTotal)"
        #expect(!PlusOffer.shortLine.contains(quota))
        #expect(!PlusOffer.plateSubtitle(remaining: nil, signedIn: false).contains(quota))
        #expect(!PlusOffer.plateSubtitle(remaining: 5, signedIn: true).contains(quota))
        #expect(!AccountPageModel.upgradePlateSubtitle.contains(quota))
        #expect(!AccountPageModel.upgradePlateSubtitle(tier: .free, remaining: 5).contains(quota))
        #expect(!PaywallModel.featureLine.contains(quota))
        #expect(!PaywallModel.welcomeToast.contains(quota))

        // The detailed "What's in Plus" breakdown still itemizes the pool.
        #expect(PlusOffer.benefits().contains {
            $0.title == "\(PlusOffer.plusTotal) AI transcripts a month"
        })
    }

    @Test("Paywall copy that depends on store outcomes")
    func paywallStates() {
        #expect(PaywallModel.loadingMessage == "Loading prices")
        #expect(PaywallModel.unavailableMessage == "Prices aren't available right now")
        #expect(PaywallModel.retryTitle == "Retry")
        #expect(PaywallModel.welcomeToast == "Plus is on")
        var model = PaywallModel(variant: .standard)
        #expect(model.availability == .loading)
        #expect(model.planRows.isEmpty)
        #expect(!model.ctaEnabled)
        model.setUnavailable()
        #expect(model.availability == .unavailable)
        #expect(!model.ctaEnabled)
        #expect(model.disclosure == nil)
    }
}
