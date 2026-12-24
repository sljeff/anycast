import Foundation
import Testing
import AnycastKit

struct OpaqueIdentityTests {
    @Test("Digest is stable, lowercase hex and length-bounded")
    func digestStable() {
        let first = OpaqueIdentity.digest("https://example.test/feed.xml")
        let second = OpaqueIdentity.digest("https://example.test/feed.xml")
        #expect(first == second)
        #expect(first.count == 8)
        #expect(first.allSatisfy { $0.isHexDigit && !$0.isUppercase })
        #expect(OpaqueIdentity.digest("https://example.test/other.xml") != first)
        #expect(OpaqueIdentity.digest("x", length: 12).count == 12)
    }

    @Test("Redacted route names only exact static API routes on exact hosts")
    func redactedRouteWhitelist() {
        let url = URL(string: "https://api.anycast.website/api/v2/discovery/search/podcasts?q=secret&cursor=abc")!
        let route = OpaqueIdentity.redactedRoute(url)
        #expect(route.hasPrefix("api.anycast.website/api/v2/discovery/search/podcasts ["))
        #expect(route.contains(OpaqueIdentity.digest(url.absoluteString, length: 12)))
        #expect(!route.contains("secret"))
        #expect(!route.contains("cursor"))
        #expect(!route.contains("?"))

        let categories = URL(string: "https://anycast.website/api/categories?country=US")!
        #expect(OpaqueIdentity.redactedRoute(categories)
            .hasPrefix("anycast.website/api/categories ["))
    }

    @Test("Dynamic paths and lookalike hosts keep only the digest")
    func redactedRouteHidesDynamicAndLookalikes() {
        let dynamic = URL(string: "https://api.anycast.website/api/v2/feeds/secret-feed-id/episodes?token=abc")!
        let dynamicRoute = OpaqueIdentity.redactedRoute(dynamic)
        #expect(dynamicRoute == "redacted [\(OpaqueIdentity.digest(dynamic.absoluteString, length: 12))]")
        #expect(!dynamicRoute.contains("api.anycast.website"))
        #expect(!dynamicRoute.contains("secret-feed-id"))
        #expect(!dynamicRoute.contains("token"))

        let dynamicShare = URL(string: "https://api.anycast.website/api/v2/shares/secret-key")!
        #expect(OpaqueIdentity.redactedRoute(dynamicShare)
            == "redacted [\(OpaqueIdentity.digest(dynamicShare.absoluteString, length: 12))]")

        for host in [
            "evil-anycast.website",
            "api.anycast.website.evil.test",
            "notanycast.website",
            "anycast.website.evil.test",
        ] {
            let url = URL(string: "https://\(host)/api/v2/discovery/categories?x=1")!
            let route = OpaqueIdentity.redactedRoute(url)
            #expect(route == "redacted [\(OpaqueIdentity.digest(url.absoluteString, length: 12))]")
            #expect(!route.contains(host))
            #expect(!route.contains("/api/"))
        }
    }
}
