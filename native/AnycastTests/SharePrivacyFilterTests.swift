import Foundation
import Testing
@testable import AnycastKit

/// The privacy guard that decides whether a feed/enclosure pair may be sent
/// to `POST /api/v2/shares`. Public feeds with benign parameters stay
/// eligible; credentialed, local, non-public, and tokenized feeds fall back
/// to the generic `https://anycast.website` destination.
struct SharePrivacyFilterTests {

    @Test("Public http(s) feed and enclosure URLs with benign params are allowed")
    func publicURLsAllowed() {
        #expect(SharePrivacyFilter.allowsPublicShare(
            rssFeedURL: "https://example.com/feed.xml",
            enclosureURL: "https://cdn.example.com/episodes/1.mp3"
        ))
        #expect(SharePrivacyFilter.allowsPublicShare(
            rssFeedURL: "http://example.com/feed.xml",
            enclosureURL: "http://cdn.example.com/1.mp3"
        ))
        #expect(SharePrivacyFilter.allowsPublicShare(
            rssFeedURL: "https://Example.COM/feed.xml?utm_source=newsletter&format=rss",
            enclosureURL: "https://cdn.example.com/ep.mp3?utm_medium=app&format=mp3"
        ))
        #expect(SharePrivacyFilter.fallbackURL.absoluteString == "https://anycast.website")
    }

    @Test("Missing, malformed, non-http, and credentialed URLs are rejected")
    func missingMalformedAndCredentialedRejected() {
        #expect(!SharePrivacyFilter.allowsPublicShare(rssFeedURL: nil, enclosureURL: "https://example.com/a.mp3"))
        #expect(!SharePrivacyFilter.allowsPublicShare(rssFeedURL: "https://example.com/feed.xml", enclosureURL: nil))
        #expect(!SharePrivacyFilter.allowsPublicShare(rssFeedURL: "", enclosureURL: "https://example.com/a.mp3"))
        #expect(!SharePrivacyFilter.allowsPublicShare(rssFeedURL: "   ", enclosureURL: "https://example.com/a.mp3"))
        #expect(!SharePrivacyFilter.allowsPublicShare(
            rssFeedURL: "https://example.com/feed.xml",
            enclosureURL: "ftp://example.com/a.mp3"
        ))
        #expect(!SharePrivacyFilter.allowsPublicShare(
            rssFeedURL: "file:///Users/me/feed.xml",
            enclosureURL: "https://example.com/a.mp3"
        ))
        #expect(!SharePrivacyFilter.allowsPublicShare(
            rssFeedURL: "example.com/feed.xml",
            enclosureURL: "https://example.com/a.mp3"
        ))
        #expect(!SharePrivacyFilter.allowsPublicShare(
            rssFeedURL: "https://user:pass@example.com/feed.xml",
            enclosureURL: "https://example.com/a.mp3"
        ))
        #expect(!SharePrivacyFilter.allowsPublicShare(
            rssFeedURL: "https://user@example.com/feed.xml",
            enclosureURL: "https://example.com/a.mp3"
        ))
        #expect(!SharePrivacyFilter.allowsPublicShare(
            rssFeedURL: "https://example.com/feed.xml",
            enclosureURL: "https://:@cdn.example.com/a.mp3"
        ))
    }

    @Test("Local, private, link-local, and unspecified hosts are rejected")
    func nonPublicHostsRejected() {
        let nonPublicHosts = [
            "localhost",
            "LOCALHOST:8080",
            "feed.localhost",
            "feed.local",
            "api.internal",
            "intranet",
            "singlelabel:9000",
            "127.0.0.1",
            "127.10.20.30",
            "10.0.0.1",
            "10.255.255.255",
            "172.16.0.1",
            "172.31.255.255",
            "192.168.1.5",
            "169.254.1.1",
            "0.0.0.0",
            "100.64.0.1",
            "[::1]",
            "[::]",
            "[::127.0.0.1]",
            "[::10.0.0.1]",
            "[::172.16.0.1]",
            "[::192.168.1.1]",
            "[::169.254.1.1]",
            "[::ffff:127.0.0.1]",
            "[::ffff:192.168.1.1]",
            "[fe80::1]",
            "[fc00::1]",
            "[fd12:3456:789a::1]",
            "[ff02::1]",
        ]
        for host in nonPublicHosts {
            #expect(
                !SharePrivacyFilter.allowsPublicShare(
                    rssFeedURL: "https://\(host)/feed.xml",
                    enclosureURL: "https://cdn.example.com/a.mp3"
                ),
                "host \(host) must be rejected in the feed URL"
            )
            #expect(
                !SharePrivacyFilter.allowsPublicShare(
                    rssFeedURL: "https://example.com/feed.xml",
                    enclosureURL: "https://\(host)/a.mp3"
                ),
                "host \(host) must be rejected in the enclosure URL"
            )
        }
    }

    @Test("Public IP literals remain eligible")
    func publicIPLiteralsAllowed() {
        #expect(SharePrivacyFilter.allowsPublicShare(
            rssFeedURL: "https://93.184.216.34/feed.xml",
            enclosureURL: "https://[2606:4700:4700::1111]/a.mp3"
        ))
        #expect(SharePrivacyFilter.allowsPublicShare(
            rssFeedURL: "https://[::8.8.8.8]/feed.xml",
            enclosureURL: "https://[::ffff:93.184.216.34]/a.mp3"
        ))
    }

    @Test("Private-feed token/auth query parameters are rejected case-insensitively")
    func tokenParametersRejected() {
        let params = [
            "token", "access_token", "auth", "auth_token", "key", "api_key",
            "apikey", "sig", "signature", "secret", "pass", "password", "pwd",
            "credential", "session", "jwt", "private", "member", "subscriber",
            "feed_key", "feed_token",
        ]
        for param in params {
            #expect(
                !SharePrivacyFilter.allowsPublicShare(
                    rssFeedURL: "https://example.com/feed.xml?\(param)=abc123",
                    enclosureURL: "https://cdn.example.com/a.mp3"
                ),
                "feed query parameter \(param) must be rejected"
            )
            #expect(
                !SharePrivacyFilter.allowsPublicShare(
                    rssFeedURL: "https://example.com/feed.xml",
                    enclosureURL: "https://cdn.example.com/a.mp3?\(param.uppercased())=abc123"
                ),
                "enclosure query parameter \(param.uppercased()) must be rejected case-insensitively"
            )
        }
        #expect(!SharePrivacyFilter.isPublicShareableURL(
            "https://example.com/feed.xml?Access-Token=x&format=rss"
        ))
        #expect(!SharePrivacyFilter.isPublicShareableURL(
            "https://example.com/feed.xml?private_feed=1"
        ))
        let camelAndSeparatorNames = [
            "accessToken", "authToken", "apiKey", "feedToken", "feedKey",
            "access-token", "auth-token", "API_KEY", "FeedToken",
            "memberId", "subscriberId", "privateFeed", "access.token",
        ]
        for name in camelAndSeparatorNames {
            #expect(
                !SharePrivacyFilter.isPublicShareableURL(
                    "https://example.com/feed.xml?\(name)=secret"
                ),
                "camel/separator token name \(name) must be rejected"
            )
        }

        let mixedCasingNames = [
            "ToKeN", "AuTh", "SeCrEt", "ApI_kEy", "PaSsWoRd", "FeEd_ToKeN", "AcCeSs_ToKeN",
        ]
        for name in mixedCasingNames {
            #expect(
                !SharePrivacyFilter.allowsPublicShare(
                    rssFeedURL: "https://example.com/feed.xml?\(name)=secret",
                    enclosureURL: "https://cdn.example.com/a.mp3"
                ),
                "mixed-case feed parameter \(name) must be rejected"
            )
            #expect(
                !SharePrivacyFilter.allowsPublicShare(
                    rssFeedURL: "https://example.com/feed.xml",
                    enclosureURL: "https://cdn.example.com/a.mp3?\(name)=secret"
                ),
                "mixed-case enclosure parameter \(name) must be rejected"
            )
        }
    }

    @Test("Benign query parameters do not block public share creation")
    func benignQueryParametersAllowed() {
        let allowed = [
            "https://example.com/feed.xml?utm_source=app",
            "https://example.com/feed.xml?format=rss&lang=en",
            "https://example.com/feed.xml?page=2&category=news",
            "https://example.com/feed.xml?tokenizer=off",
            "https://example.com/feed.xml?compass=north",
            "https://example.com/feed.xml?accessTokenFormat=json",
            "https://example.com/feed.xml?keyboard=us",
        ]
        for url in allowed {
            #expect(
                SharePrivacyFilter.allowsPublicShare(
                    rssFeedURL: url,
                    enclosureURL: "https://cdn.example.com/a.mp3?format=mp3&utm_campaign=share"
                ),
                "\(url) should remain eligible"
            )
        }
    }

    @Test("Approved public share destinations include only Anycast share hosts")
    func approvedPublicShareDestinations() {
        #expect(SharePrivacyFilter.isApprovedPublicShareDestination(
            "https://anycast-share.com/abc123"
        ))
        #expect(SharePrivacyFilter.isApprovedPublicShareDestination(
            "https://anycast.website/player?rssfeedurl=x"
        ))
        #expect(SharePrivacyFilter.isApprovedPublicShareDestination(
            "https://www.anycast-share.com/abc123"
        ))
        #expect(!SharePrivacyFilter.isApprovedPublicShareDestination(
            "https://example.com/feed.xml"
        ))
        #expect(!SharePrivacyFilter.isApprovedPublicShareDestination(
            "https://evil.example.com/short"
        ))
        #expect(!SharePrivacyFilter.isApprovedPublicShareDestination(
            "https://private.example.com/feed.xml?token=secret"
        ))
        #expect(!SharePrivacyFilter.isApprovedPublicShareDestination(
            "https://notanycast-share.com/abc"
        ))
        #expect(!SharePrivacyFilter.isApprovedPublicShareDestination(
            "https://user:pass@anycast-share.com/abc"
        ))
        #expect(!SharePrivacyFilter.isApprovedPublicShareDestination(
            "ftp://anycast-share.com/abc"
        ))
    }

    @Test("Both URLs must pass the privacy filter")
    func bothURLsRequired() {
        #expect(!SharePrivacyFilter.allowsPublicShare(
            rssFeedURL: "https://example.com/feed.xml?token=secret",
            enclosureURL: "https://cdn.example.com/a.mp3"
        ))
        #expect(!SharePrivacyFilter.allowsPublicShare(
            rssFeedURL: "https://example.com/feed.xml",
            enclosureURL: "https://127.0.0.1/a.mp3"
        ))
        #expect(SharePrivacyFilter.allowsPublicShare(
            rssFeedURL: "https://example.com/feed.xml",
            enclosureURL: "https://cdn.example.com/a.mp3"
        ))
    }
}
