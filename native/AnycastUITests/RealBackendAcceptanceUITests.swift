import CryptoKit
import Foundation
import XCTest

/// Opt-in acceptance flows against the production Anycast backend on the
/// pinned iOS 27 simulator. Ordinary CI never sets REAL_BACKEND_E2E, so every
/// test here skips there. The runner script patches the xctestrun environment
/// and supplies E2E_RUN_ID; the app is launched with an isolated storage root
/// and signed out, so the production simulator container and accounts are not
/// touched.
@MainActor
final class RealBackendAcceptanceUITests: XCTestCase {

    private struct FlowError: Error, CustomStringConvertible {
        let description: String
        init(_ message: String) { description = message }
    }

    private final class HTTPBox: @unchecked Sendable {
        private let lock = NSLock()
        private var storage: (data: Data?, response: HTTPURLResponse?, error: Error?) = (nil, nil, nil)
        var value: (data: Data?, response: HTTPURLResponse?, error: Error?) {
            lock.lock(); defer { lock.unlock() }
            return storage
        }
        var data: Data? { value.data }
        var response: HTTPURLResponse? { value.response }
        var error: Error? { value.error }
        func set(data: Data?, response: HTTPURLResponse?, error: Error?) {
            lock.lock()
            storage = (data, response, error)
            lock.unlock()
        }
    }

    private struct ClockValue {
        let position: Double
        let duration: Double
    }

    private struct EpisodeFixture {
        let title: String
        let feedURL: String
        let enclosureURL: String
        let durationMs: Double
    }

    private static let backend = "https://api.anycast.website/api/v2/discovery"
    private static let restrictedFeed = "https://feed.firstory.me/rss/user/cm3o5681s06e801v3fxpj"
    private static let externalFeed = "https://feed.xyzfm.space/x734thm8c63f"
    private static let externalFeedTitle = "外部性"
    private static let externalFeedHost = "feed.xyzfm.space"
    private static let subscriptionFeed = "https://anchor.fm/s/10c39788c/podcast/rss"
    private static let restrictedMessage =
        "This podcast's host restricts external apps from loading its feed."
    private static let notAFeedMessage = "That address isn\u{2019}t a podcast feed."

    override func setUpWithError() throws {
        let env = ProcessInfo.processInfo.environment
        let enabled = env["REAL_BACKEND_E2E"] == "1" || env["TEST_RUNNER_REAL_BACKEND_E2E"] == "1"
        try XCTSkipUnless(
            enabled,
            "real-backend acceptance is opt-in: run native/scripts/real_backend_acceptance.sh"
        )
    }

    // MARK: - Flow harness

    private func utcNow() -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        return formatter.string(from: Date())
    }

    private func flow(_ name: String, _ body: () throws -> Void) {
        let started = utcNow()
        print("E2E_FLOW_START|\(name)|\(started)")
        var status = "passed"
        var detail = ""
        do {
            try body()
        } catch {
            status = "failed"
            detail = "\(error)".replacingOccurrences(of: "\n", with: " ")
            XCTFail("[\(name)] \(error)")
        }
        let ended = utcNow()
        print("E2E_FLOW_END|\(name)|\(ended)|\(status)|\(detail)")
    }

    private func check(_ condition: Bool, _ message: String) throws {
        guard condition else { throw FlowError(message) }
    }

    private func requireValue<T>(_ value: T?, _ message: String) throws -> T {
        guard let value else { throw FlowError("missing \(message)") }
        return value
    }

    private func waitFor(
        _ timeout: TimeInterval, _ message: String, _ condition: @MainActor () -> Bool
    ) throws {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return }
            usleep(150_000)
        }
        throw FlowError("timeout \(String(format: "%.1f", timeout))s: \(message)")
    }

    private func note(_ message: String) {
        print("E2E_NOTE|\(message)")
    }

    private func shot(_ name: String) {
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    private func runID() -> String {
        ProcessInfo.processInfo.environment["E2E_RUN_ID"] ?? "missing-run-id"
    }

    private func isolatedRoot(_ flowName: String) -> String {
        "\(runID())-\(flowName)"
    }

    private func opaqueDigest(_ raw: String, length: Int = 8) -> String {
        let hash = SHA256.hash(data: Data(raw.utf8))
        let hex = hash.map { String(format: "%02x", $0) }.joined()
        return String(hex.prefix(length))
    }

    private func assertIsolation(
        _ app: XCUIApplication, flowName: String, offline: Bool = false
    ) throws {
        let expected = "run=\(runID());root=Documents/e2e-runs/\(isolatedRoot(flowName));"
            + "uid=nil;signedOut=1;offline=\(offline ? 1 : 0)"
        let probe = app.descendants(matching: .any)
            .matching(identifier: "e2e-isolation-probe").firstMatch
        try waitFor(12, "isolation probe \(expected)") {
            guard probe.exists, let value = probe.value as? String else { return false }
            return value == expected
        }
    }

    private func makeApp(flowName: String, offline: Bool = false) -> XCUIApplication {
        let app = XCUIApplication()
        var env = app.launchEnvironment
        env["ANYCAST_E2E_ROOT"] = isolatedRoot(flowName)
        env["E2E_RUN_ID"] = runID()
        env["ANYCAST_E2E_SIGNED_OUT"] = "1"
        if offline {
            env["ANYCAST_E2E_OFFLINE"] = "1"
        } else {
            env.removeValue(forKey: "ANYCAST_E2E_OFFLINE")
        }
        app.launchEnvironment = env
        return app
    }

    private func setOffline(_ app: XCUIApplication, _ offline: Bool) {
        var env = app.launchEnvironment
        if offline {
            env["ANYCAST_E2E_OFFLINE"] = "1"
        } else {
            env.removeValue(forKey: "ANYCAST_E2E_OFFLINE")
        }
        app.launchEnvironment = env
    }

    // MARK: - Backend helpers (real API, expected data only)

    private func apiGET(
        _ path: String, query: [String: String], timeout: TimeInterval = 30
    ) throws -> [String: Any] {
        var components = URLComponents(string: "\(Self.backend)/\(path)")!
        components.queryItems = query.keys.sorted().map {
            URLQueryItem(name: $0, value: query[$0])
        }
        guard let url = components.url else { throw FlowError("invalid helper URL") }
        let route = "api.anycast.website/api/v2/discovery/\(path) [\(opaqueDigest(url.absoluteString, length: 12))]"
        print("E2E_HELPER_NET_START|GET|\(route)|\(utcNow())")
        var request = URLRequest(url: url)
        request.timeoutInterval = timeout
        request.setValue("curl/8.7.1", forHTTPHeaderField: "User-Agent")
        let semaphore = DispatchSemaphore(value: 0)
        let box = HTTPBox()
        URLSession.shared.dataTask(with: request) { data, response, error in
            box.set(data: data, response: response as? HTTPURLResponse, error: error)
            semaphore.signal()
        }.resume()
        guard semaphore.wait(timeout: .now() + timeout + 5) == .success else {
            throw FlowError("helper timeout \(route)")
        }
        guard box.error == nil, let http = box.response, let data = box.data else {
            let nsError = box.error.map { $0 as NSError }
            let domain = nsError.map { error in
                String(error.domain.filter { character in
                    character.isASCII && (character.isLetter || character.isNumber
                        || character == "." || character == "_" || character == "-")
                })
            } ?? "missing-response"
            let code = nsError?.code ?? -1
            throw FlowError("helper transport error \(route) domain=\(domain) code=\(code)")
        }
        print("E2E_HELPER_NET_END|GET|\(route)|status=\(http.statusCode)|\(utcNow())")
        guard (200..<300).contains(http.statusCode),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else {
            throw FlowError("helper HTTP \(http.statusCode) \(route)")
        }
        return object
    }

    private struct PreviewProbe {
        let status: String
        let feedId: String?
        let channelTitle: String?
        let newestEpisodeTitle: String?
    }

    /// Anonymous production preview used only as the expected-data oracle for
    /// UI assertions. Never sends Authorization.
    private func apiPublicPreview(_ feedURL: String) throws -> PreviewProbe {
        guard let url = URL(string: "https://api.anycast.website/api/v2/feeds/preview") else {
            throw FlowError("invalid preview endpoint")
        }
        let route = "api.anycast.website/api/v2/feeds/preview [\(opaqueDigest(feedURL, length: 12))]"
        print("E2E_HELPER_NET_START|POST|\(route)|\(utcNow())")
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 30
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("curl/8.7.1", forHTTPHeaderField: "User-Agent")
        request.httpBody = try JSONSerialization.data(withJSONObject: ["urls": [feedURL]])
        let semaphore = DispatchSemaphore(value: 0)
        let box = HTTPBox()
        URLSession.shared.dataTask(with: request) { data, response, error in
            box.set(data: data, response: response as? HTTPURLResponse, error: error)
            semaphore.signal()
        }.resume()
        guard semaphore.wait(timeout: .now() + 35) == .success else {
            throw FlowError("helper timeout \(route)")
        }
        guard box.error == nil, let http = box.response, let data = box.data else {
            let nsError = box.error.map { $0 as NSError }
            let domain = nsError.map { error in
                String(error.domain.filter { character in
                    character.isASCII && (character.isLetter || character.isNumber
                        || character == "." || character == "_" || character == "-")
                })
            } ?? "missing-response"
            let code = nsError?.code ?? -1
            throw FlowError("helper transport error \(route) domain=\(domain) code=\(code)")
        }
        print("E2E_HELPER_NET_END|POST|\(route)|status=\(http.statusCode)|\(utcNow())")
        guard (200..<300).contains(http.statusCode),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let feeds = object["feeds"] as? [[String: Any]]
        else {
            throw FlowError("helper HTTP \(http.statusCode) \(route)")
        }
        let matches = feeds.filter { ($0["url"] as? String) == feedURL }
        guard matches.count == 1,
              let status = matches[0]["status"] as? String
        else {
            throw FlowError("helper preview expected exactly one matching feed entry, got \(matches.count) \(route)")
        }
        let answer = matches[0]
        let channel = answer["channel"] as? [String: Any]
        let newest = answer["newest_episode"] as? [String: Any]
        return PreviewProbe(
            status: status,
            feedId: answer["feed_id"] as? String,
            channelTitle: channel?["title"] as? String,
            newestEpisodeTitle: newest?["title"] as? String
        )
    }

    private func apiChartTop(categoryID: Int) throws -> String {
        let object = try apiGET("charts", query: [
            "category_id": String(categoryID), "country": "US",
        ])
        guard let channels = object["channels"] as? [[String: Any]],
              let first = channels.first,
              let title = first["title"] as? String, !title.isEmpty
        else { throw FlowError("chart category \(categoryID) returned no rows") }
        return title
    }

    private func apiSearchPages(
        kind: String, query: String, pageCount: Int = 2
    ) throws -> (ids: [String], titles: [String]) {
        let path = kind == "channels" ? "search/podcasts" : "search/episodes"
        let key = kind == "channels" ? "channels" : "episodes"
        let idKey = kind == "channels" ? "feed_url" : "enclosure_url"
        var cursor: String?
        var ids: [String] = []
        var titles: [String] = []
        for _ in 0..<pageCount {
            var params = ["q": query, "country": "US"]
            if let cursor { params["cursor"] = cursor }
            let object = try apiGET(path, query: params)
            guard let rows = object[key] as? [[String: Any]] else {
                throw FlowError("\(path) missing \(key)")
            }
            for row in rows {
                if let id = row[idKey] as? String, !id.isEmpty { ids.append(id) }
                if let title = row["title"] as? String { titles.append(title) }
            }
            cursor = object["next_cursor"] as? String
            if cursor == nil { break }
        }
        return (ids, titles)
    }

    private func shortNewsEpisodes(count: Int) throws -> [EpisodeFixture] {
        let object = try apiGET("search/episodes", query: ["q": "news", "country": "US"])
        let rows = (object["episodes"] as? [[String: Any]]) ?? []
        var fixtures: [EpisodeFixture] = []
        for row in rows {
            guard let title = row["title"] as? String, !title.isEmpty,
                  let enclosure = row["enclosure_url"] as? String, !enclosure.isEmpty,
                  let channel = row["channel"] as? [String: Any],
                  let feed = channel["feed_url"] as? String, !feed.isEmpty,
                  let duration = (row["duration_ms"] as? NSNumber)?.doubleValue,
                  duration >= 60_000, duration <= 240_000
            else { continue }
            fixtures.append(EpisodeFixture(
                title: title, feedURL: feed, enclosureURL: enclosure, durationMs: duration
            ))
        }
        // Prefer two episodes from the same show so the consecutive deep links
        // share one feed and the second link can reuse the channel model.
        if count > 1 {
            for anchor in fixtures {
                let same = fixtures.filter { $0.feedURL == anchor.feedURL }
                if same.count >= count { return Array(same.prefix(count)) }
            }
        }
        guard fixtures.count >= count else {
            throw FlowError("search returned \(fixtures.count) short news episodes, need \(count)")
        }
        return Array(fixtures.prefix(count))
    }

    // MARK: - UI helpers

    private func searchField(in app: XCUIApplication) -> XCUIElement {
        let system = app.searchFields["search-page-field"]
        if system.exists { return system }
        return app.textFields["search-page-field"]
    }

    private func openSearchTab(_ app: XCUIApplication) throws {
        let field = searchField(in: app)
        if !field.exists || !field.isHittable {
            try tapTab(app, "tab-search")
        }
        try waitFor(10, "search field") { searchField(in: app).exists }
    }

    private func allowPasteIfNeeded(_ app: XCUIApplication) {
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        let candidates = [
            springboard.buttons["Allow Paste"],
            springboard.alerts.buttons["Allow Paste"],
            app.buttons["Allow Paste"],
            app.alerts.buttons["Allow Paste"],
        ]
        for candidate in candidates {
            if candidate.waitForExistence(timeout: 0.8) {
                candidate.tap()
                return
            }
        }
    }

    private func pasteIntoField(
        _ app: XCUIApplication, field: XCUIElement, text: String
    ) throws {
        let previousClipboard = UIPasteboard.general.string
        defer { UIPasteboard.general.string = previousClipboard }
        UIPasteboard.general.string = text
        field.tap()
        usleep(250_000)
        field.press(forDuration: 1.0)
        let pasteQuery = app.descendants(matching: .any)
            .matching(NSPredicate(format: "label == 'Paste' OR label == 'Paste and Search'"))
        let paste = pasteQuery.firstMatch
        if paste.waitForExistence(timeout: 2.5) {
            paste.tap()
            usleep(250_000)
            allowPasteIfNeeded(app)
            return
        }
        // Dismiss any edit menu and fall back to direct typing (ASCII safe).
        field.tap()
        usleep(150_000)
        field.typeText(text)
    }

    private func submitField(_ app: XCUIApplication, field: XCUIElement) throws {
        if app.keyboards.firstMatch.exists {
            for label in ["search", "Search", "Return", "return"] {
                let key = app.keyboards.buttons[label]
                // A hardware keyboard can leave an offscreen software key in the accessibility tree.
                if key.exists && key.isHittable && app.frame.contains(key.frame) {
                    key.tap()
                    return
                }
            }
        }
        field.typeText("\n")
    }

    private func submitSearch(
        _ app: XCUIApplication, text: String, paste: Bool
    ) throws {
        let field = searchField(in: app)
        field.tap()
        usleep(200_000)
        if paste {
            try pasteIntoField(app, field: field, text: text)
        } else {
            field.typeText(text)
        }
        usleep(200_000)
        try submitField(app, field: field)
    }

    private func closeSearch(_ app: XCUIApplication) throws {
        let close = app.buttons["Close"]
        if close.waitForExistence(timeout: 2) {
            close.tap()
            usleep(500_000)
        }
        let field = searchField(in: app)
        if field.exists, let value = field.value as? String, !value.isEmpty,
           value != SearchFieldPlaceholder.value {
            field.tap()
            let clear = app.buttons["Clear text"].firstMatch
            if clear.waitForExistence(timeout: 1) { clear.tap(); usleep(200_000) }
        }
        try waitFor(6, "full tab bar after search") { app.buttons["tab-0"].exists }
    }

    private enum SearchFieldPlaceholder {
        static let value = "Shows, episodes, and more"
    }

    private func visibleIdentifiers(
        _ app: XCUIApplication, prefix: String
    ) -> [String] {
        visibleIdentityFrames(app, prefix: prefix).map(\.id)
    }

    private func visibleIdentityFrames(
        _ app: XCUIApplication, prefix: String
    ) -> [(id: String, minY: CGFloat)] {
        let screen = app.frame
        let query = app.descendants(matching: .any)
            .matching(NSPredicate(format: "identifier BEGINSWITH %@", prefix))
        var out: [(id: String, minY: CGFloat)] = []
        for element in query.allElementsBoundByIndex {
            let frame = element.frame
            guard frame.width > 1, frame.height > 1,
                  frame.maxX > screen.minX, frame.minX < screen.maxX,
                  frame.maxY > screen.minY, frame.minY < screen.maxY
            else { continue }
            out.append((element.identifier, frame.minY))
        }
        return out
    }

    private func firstVisibleLabel(
        _ app: XCUIApplication, prefix: String
    ) -> String? {
        let screen = app.frame
        let query = app.descendants(matching: .any)
            .matching(NSPredicate(format: "identifier BEGINSWITH %@", prefix))
        for element in query.allElementsBoundByIndex {
            let frame = element.frame
            guard frame.width > 1, frame.height > 1,
                  frame.maxY > screen.minY, frame.minY < screen.maxY,
                  frame.maxX > screen.minX, frame.minX < screen.maxX
            else { continue }
            return element.label
        }
        return nil
    }

    private func cardElement(
        _ app: XCUIApplication, identifier: String
    ) -> XCUIElement? {
        let query = app.descendants(matching: .any).matching(identifier: identifier)
        for element in query.allElementsBoundByIndex where element.exists {
            let frame = element.frame
            let screen = app.frame
            if frame.width > 1, frame.height > 1,
               frame.maxY > screen.minY, frame.minY < screen.maxY {
                return element
            }
        }
        return nil
    }

    private func dragListUp(_ app: XCUIApplication) {
        let lower = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.68))
        let upper = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.27))
        lower.press(forDuration: 0.05, thenDragTo: upper)
    }

    private func dragListDown(_ app: XCUIApplication) {
        let upper = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.32))
        let lower = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.72))
        upper.press(forDuration: 0.05, thenDragTo: lower)
    }

    private func dismissSheet(
        _ app: XCUIApplication, marker: String? = nil
    ) throws {
        let markerButton = marker.map { app.buttons[$0] }
        if let markerButton, !markerButton.exists { return }
        for attempt in 0..<4 {
            if let markerButton, !markerButton.exists { return }
            let grabber = app.buttons["Sheet Grabber"].firstMatch
            if grabber.exists {
                let bottom = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.92))
                grabber.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
                    .press(forDuration: 0.05, thenDragTo: bottom)
            } else if attempt == 0 {
                app.swipeDown()
            } else {
                let top = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.04))
                let bottom = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.85))
                top.press(forDuration: 0.05, thenDragTo: bottom)
            }
            usleep(700_000)
            if let markerButton, !markerButton.exists { return }
            if marker == nil {
                // No reliable marker: one drag + settle is the best we can do.
                if attempt >= 1 { return }
            }
        }
        if let markerButton, markerButton.exists {
            throw FlowError("sheet did not dismiss (marker \(marker ?? ""))")
        }
    }

    private func parseClock(_ raw: String) -> Double? {
        let parts = raw.split(separator: ":").compactMap { Double($0) }
        guard !parts.isEmpty else { return nil }
        return parts.reduce(0) { $0 * 60 + $1 }
    }

    private func progressValue(_ app: XCUIApplication) -> ClockValue? {
        let element = app.descendants(matching: .any)
            .matching(identifier: "player-progress").firstMatch
        guard element.exists, let raw = element.value as? String else { return nil }
        let parts = raw.components(separatedBy: " of ")
        guard parts.count == 2,
              let position = parseClock(parts[0]),
              let duration = parseClock(parts[1])
        else { return nil }
        return ClockValue(position: position, duration: duration)
    }

    private func formEncode(_ value: String) -> String {
        let allowed = CharacterSet(charactersIn:
            "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_.~")
        return value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
    }

    private func playerLink(
        scheme: String, episode: EpisodeFixture, startSeconds: Int
    ) -> URL {
        let feed = formEncode(episode.feedURL)
        let enclosure = formEncode(episode.enclosureURL)
        let query = "rssfeedurl=\(feed)&enclosureurl=\(enclosure)&t=\(startSeconds)"
        return URL(string: "\(scheme)://player?\(query)")!
    }

    private func websitePlayerLink(
        episode: EpisodeFixture, startSeconds: Int
    ) -> URL {
        let feed = formEncode(episode.feedURL)
        let enclosure = formEncode(episode.enclosureURL)
        let query = "rssfeedurl=\(feed)&enclosureurl=\(enclosure)&t=\(startSeconds)"
        return URL(string: "https://anycast.website/player?\(query)")!
    }

    private func launch(_ app: XCUIApplication) throws {
        app.launch()
        try waitFor(25, "pill tab bar installs") { app.buttons["tab-0"].exists }
    }

    private func tapTab(_ app: XCUIApplication, _ identifier: String) throws {
        if identifier == "tab-search" {
            let field = searchField(in: app)
            if field.exists && field.isHittable { return }
            let tab = app.buttons[identifier]
            try waitFor(8, "tab-search button") { tab.exists }
            tab.tap()
            try waitFor(10, "search field after Search tab") {
                let current = self.searchField(in: app)
                return current.exists
            }
            return
        }
        let tab = app.buttons[identifier]
        if !tab.exists {
            let pill = app.tabBars.buttons
                .matching(NSPredicate(format: "selected == true")).firstMatch
            if pill.exists { pill.tap() }
        }
        try waitFor(8, "\(identifier) tab") { tab.exists }
        if !tab.isSelected { tab.tap() }
        try waitFor(5, "\(identifier) selected") { tab.exists && tab.isSelected }
    }

    private func ensurePodcastTab(_ app: XCUIApplication) throws {
        try tapTab(app, "tab-0")
    }

    // MARK: - 1. Cold start, home refresh, Discover chart switching + cold reload

    func testColdStartHomeChartsSwitchAndReload() {
        flow("cold_start_home_charts") {
            let artsTop = try apiChartTop(categoryID: 1301)
            let businessTop = try apiChartTop(categoryID: 1321)
            note("expected arts=\(artsTop) business=\(businessTop)")

            let app = makeApp(flowName: "cold-start-charts")
            try launch(app)
            try assertIsolation(app, flowName: "cold-start-charts")
            try tapTab(app, "tab-0")
            try check(app.staticTexts["header-title"].label == "Podcast",
                      "cold start did not land on Podcast home (got \(app.staticTexts["header-title"].label))")
            // Tab-0 re-tap at the top triggers the home refresh path.
            app.buttons["tab-0"].tap()
            usleep(1_200_000)
            try check(app.buttons["tab-0"].exists, "home disappeared after refresh")
            shot("cold-start-home")

            try tapTab(app, "tab-2")
            try waitFor(25, "Discover Arts chart top \(artsTop)") {
                self.firstVisibleLabel(app, prefix: "discover-card-") == artsTop
            }
            shot("cold-start-discover-arts")

            let businessChip = app.descendants(matching: .any)
                .matching(identifier: "chip-1-Business").firstMatch
            try waitFor(8, "Business category chip") { businessChip.exists }
            businessChip.tap()
            try waitFor(25, "Discover Business chart top \(businessTop)") {
                self.firstVisibleLabel(app, prefix: "discover-card-") == businessTop
            }
            shot("cold-start-discover-business")

            let artsChip = app.descendants(matching: .any)
                .matching(identifier: "chip-0-Arts").firstMatch
            try waitFor(8, "Arts category chip") { artsChip.exists }
            artsChip.tap()
            try waitFor(25, "Discover Arts chart restored") {
                self.firstVisibleLabel(app, prefix: "discover-card-") == artsTop
            }

            // Cold relaunch: the chart must fetch/refresh again from the live
            // backend and still show the current Arts top row.
            app.terminate()
            let relaunchStarted = Date()
            try launch(app)
            try assertIsolation(app, flowName: "cold-start-charts")
            try tapTab(app, "tab-2")
            try waitFor(30, "Discover chart after cold relaunch") {
                self.firstVisibleLabel(app, prefix: "discover-card-") == artsTop
            }
            let elapsed = Date().timeIntervalSince(relaunchStarted)
            note("cold_relaunch_chart_ms=\(Int(elapsed * 1000))")
            shot("cold-relaunch-discover-arts")
        }
    }

    // MARK: - 2. Chinese + English search pagination and dedupe

    func testSearchPaginationDedupeChineseAndEnglish() {
        flow("search_pagination_dedupe") {
            let combos: [(query: String, segment: String, paste: Bool)] = [
                ("news", "channels", false),
                ("news", "episodes", false),
                ("新闻", "channels", true),
                ("新闻", "episodes", true),
            ]
            let app = makeApp(flowName: "search-pagination")
            try launch(app)
            try assertIsolation(app, flowName: "search-pagination")
            for combo in combos {
                let allPages = try apiSearchPages(kind: combo.segment, query: combo.query, pageCount: 5)
                let expected = (ids: Array(allPages.ids.prefix(60)), titles: Array(allPages.titles.prefix(60)))
                let prefix = combo.segment == "channels" ? "search-channel-" : "search-episode-"
                let expectedSet = Set(expected.ids.map { prefix + opaqueDigest($0) })
                let knownSet = Set(allPages.ids.map { prefix + opaqueDigest($0) })
                let page1Set = Set(expected.ids.prefix(20))
                var sentinelRawID: String?
                var sentinelTitle = ""
                for (index, id) in expected.ids.enumerated() where !page1Set.contains(id) {
                    sentinelRawID = id
                    if index < expected.titles.count { sentinelTitle = expected.titles[index] }
                    break
                }
                guard let sentinelRawID, !sentinelRawID.isEmpty else {
                    throw FlowError("API page 2 missing for \(combo.query) \(combo.segment)")
                }
                let sentinelID = prefix + opaqueDigest(sentinelRawID)
                note("combo=\(combo.query)/\(combo.segment)/page2=\(sentinelTitle) totalExpected=\(expected.ids.count)")

                try openSearchTab(app)
                try submitSearch(app, text: combo.query, paste: combo.paste)
                try waitFor(15, "search results tabs for \(combo.query)") {
                    app.buttons["chip-0-Channels"].exists
                }
                if combo.segment == "episodes" {
                    let episodesChip = app.descendants(matching: .any)
                        .matching(identifier: "chip-1-Episodes").firstMatch
                    try waitFor(6, "Episodes chip") { episodesChip.exists }
                    episodesChip.tap()
                }
                try waitFor(20, "first \(combo.segment) result for \(combo.query)") {
                    !self.visibleIdentifiers(app, prefix: prefix).isEmpty
                }
                var collected = Set<String>()
                var duplicateSeen = false
                var swipes = 0
                var previousFrame = Set<String>()
                var retired = Set<String>()
                var lastMinY: [String: CGFloat] = [:]
                @MainActor func snapshot() {
                    let items = visibleIdentityFrames(app, prefix: prefix)
                    var inFrame = Set<String>()
                    for item in items {
                        let id = item.id
                        if !inFrame.insert(id).inserted { duplicateSeen = true }
                        if let priorY = lastMinY[id] {
                            // A row moving up stays above its previous top; a
                            // duplicate further down jumps back down.
                            if item.minY > priorY + 12 { duplicateSeen = true }
                            if !previousFrame.contains(id) { duplicateSeen = true }
                        } else if retired.contains(id) {
                            duplicateSeen = true
                        }
                        lastMinY[id] = item.minY
                        collected.insert(id)
                    }
                    for id in previousFrame where !inFrame.contains(id) {
                        retired.insert(id)
                    }
                    previousFrame = inFrame
                }
                snapshot()
                while !collected.isSuperset(of: expectedSet), swipes < 40 {
                    dragListUp(app)
                    usleep(350_000)
                    snapshot()
                    swipes += 1
                }
                try check(collected.contains(sentinelID),
                          "page-2 sentinel \(sentinelTitle) (\(sentinelID)) never appeared in UI after \(swipes) scrolls; saw \(collected.count) rows")
                try check(!duplicateSeen, "duplicate result identity seen across scroll frames in \(combo.query)/\(combo.segment)")
                let unexpected = collected.subtracting(knownSet)
                try check(unexpected.isEmpty,
                          "UI showed identities not in live backend pages: \(unexpected.prefix(3))")
                let missing = expectedSet.subtracting(collected)
                let coverage = missing.isEmpty ? "full" : "partial"
                note("collected=\(combo.query)/\(combo.segment) rows=\(collected.count) expected=\(expectedSet.count) missing=\(missing.count) swipes=\(swipes) coverage=\(coverage)")
                shot("search-\(combo.query == "新闻" ? "zh" : "en")-\(combo.segment)-page2")
                try closeSearch(app)
            }
        }
    }

    // MARK: - 3. External host restricted RSS

    func testExternalRestrictedRSS() {
        flow("restricted_rss") {
            let before = try apiPublicPreview(Self.restrictedFeed)
            note("restricted_preview_before=\(before.status)")
            let app = makeApp(flowName: "restricted-rss")
            try launch(app)
            try assertIsolation(app, flowName: "restricted-rss")
            try openSearchTab(app)
            try submitSearch(app, text: Self.restrictedFeed, paste: true)
            let message = app.staticTexts["search-feed-message"]
            let row = app.descendants(matching: .any)
                .matching(identifier: "search-feed-row").firstMatch
            let restrictedText = app.descendants(matching: .any).matching(
                NSPredicate(format: "label CONTAINS[c] %@", "restricts external apps")
            ).firstMatch
            var uiState: String?
            try waitFor(25, "feed-address result for restricted preview status \(before.status)") {
                if row.exists && row.isHittable && row.label.contains("feed.firstory.me")
                    && !message.exists {
                    uiState = "loaded"
                    return true
                }
                if message.exists && message.label == Self.restrictedMessage {
                    uiState = "blocked"
                    return true
                }
                if message.exists && message.label == Self.notAFeedMessage {
                    uiState = "not_a_feed"
                    return true
                }
                return false
            }
            let after = try apiPublicPreview(Self.restrictedFeed)
            note("restricted_preview_status_before=\(before.status) after=\(after.status) ui=\(uiState ?? "unknown")")
            try check(before.status != "ok" && after.status != "ok",
                      "restricted host preview unexpectedly returned ok (before=\(before.status) after=\(after.status))")
            let nonBlockedStatuses: Set<String> = ["pending", "unreachable", "not_a_feed", "limited"]
            switch uiState {
            case "blocked":
                try check(before.status == "blocked" && after.status == "blocked",
                          "restricted copy shown while anonymous preview status before=\(before.status) after=\(after.status)")
                try check(!row.exists, "blocked preview unexpectedly rendered a loaded row")
                shot("restricted-search-feed-blocked")
            case "not_a_feed":
                try check(nonBlockedStatuses.contains(before.status)
                          && nonBlockedStatuses.contains(after.status),
                          "not-a-feed copy shown while anonymous preview status before=\(before.status) after=\(after.status)")
                try check(!row.exists, "non-ok preview unexpectedly rendered a loaded row")
                try check(!restrictedText.exists,
                          "pending/unreachable preview was rendered as host-restricted copy")
                shot("restricted-search-feed-\(after.status)")
            case "loaded":
                throw FlowError("restricted host unexpectedly previewed as ok; scenario must be updated")
            default:
                throw FlowError("unknown restricted feed UI state")
            }

            let encoded = formEncode(Self.restrictedFeed)
            let channelLink = URL(string: "anycast://channel?rssfeedurl=\(encoded)")!
            app.open(channelLink)
            if uiState == "blocked" {
                try waitFor(25, "restricted copy on Channel sheet") {
                    restrictedText.exists
                }
                try waitFor(10, "Channel retry affordance") {
                    app.buttons["channel-retry"].exists
                }
                shot("restricted-channel")
            } else {
                try waitFor(25, "Channel non-blocked failure state") {
                    app.buttons["channel-retry"].exists
                }
                try waitFor(10, "Channel non-blocked failure copy") {
                    app.descendants(matching: .any).matching(
                        NSPredicate(format: "label CONTAINS[c] %@", "may no longer work")
                    ).firstMatch.exists
                }
                try check(!restrictedText.exists,
                          "pending/unreachable Channel rendered host-restricted copy")
                shot("restricted-channel-not-blocked")
            }
        }
    }

    // MARK: - 3b. Anonymous external show: real title, episode, follow + home sync

    func testExternalShowAnonymousTitleEpisodeAndSync() {
        flow("external_show_anonymous_sync") {
            let preview = try apiPublicPreview(Self.externalFeed)
            try check(preview.status == "ok",
                      "external show anonymous preview status=\(preview.status)")
            let title = try requireValue(preview.channelTitle, "external show channel title")
            try check(title == Self.externalFeedTitle,
                      "unexpected external show title \(title)")
            let episodeTitle = try requireValue(preview.newestEpisodeTitle, "external show newest episode title")
            try check(!episodeTitle.isEmpty, "external show newest episode title is empty")
            let feedId = try requireValue(preview.feedId, "external show feed id")
            let episodesRoute = "https://api.anycast.website/api/v2/feeds/\(feedId)/episodes"
            let episodesDigest = opaqueDigest(episodesRoute, length: 12)
            note("external_show_title=\(title) newest_episode=\(episodeTitle) episodes_route_digest=\(episodesDigest)")
            let expectedRowLabel = "\(title), \(Self.externalFeedHost)"

            let app = makeApp(flowName: "external-show")
            try launch(app)
            try assertIsolation(app, flowName: "external-show")
            try openSearchTab(app)
            try submitSearch(app, text: Self.externalFeed, paste: true)

            let row = app.descendants(matching: .any)
                .matching(identifier: "search-feed-row").firstMatch
            try waitFor(30, "anonymous external show row \(expectedRowLabel)") {
                row.exists && row.label == expectedRowLabel
            }
            let message = app.staticTexts["search-feed-message"]
            try check(!message.exists || message.label.isEmpty,
                      "external show search row showed error: \(message.exists ? message.label : "")")
            shot("external-show-search")

            row.tap()
            try waitFor(25, "external show Channel sheet") {
                app.buttons["channel-follow"].exists
            }
            try waitFor(20, "external show title in Channel") {
                app.staticTexts[title].firstMatch.exists
            }
            let episode = app.descendants(matching: .any).matching(
                NSPredicate(format: "identifier == 'episode-card-title' AND label == %@", episodeTitle)
            ).firstMatch
            try waitFor(30, "external show real episode \(episodeTitle) in Channel") {
                episode.exists
            }
            shot("external-show-channel")

            let follow = app.buttons["channel-follow"]
            try waitFor(6, "external show Follow control") {
                follow.exists && follow.label == "Follow"
            }
            let followAt = utcNow()
            note("external_show_follow_at=\(followAt)")
            follow.tap()
            try waitFor(12, "external show followed anonymously") {
                follow.exists && follow.label == "Following"
            }
            shot("external-show-followed")

            try dismissSheet(app, marker: "channel-follow")
            try closeSearch(app)
            try ensurePodcastTab(app)
            let cover = app.buttons["shows-shelf-cover-0"]
            try waitFor(15, "external show on home shelf after anonymous follow") {
                cover.exists && cover.label == title
            }
            shot("external-show-home")
        }
    }

    // MARK: - 4. Temporary subscription persists; unfollow only that show

    func testTemporarySubscriptionPersistAndUnfollow() {
        flow("temporary_subscription") {
            let app = makeApp(flowName: "temp-subscription")
            try launch(app)
            try assertIsolation(app, flowName: "temp-subscription")
            try openSearchTab(app)
            try submitSearch(app, text: Self.subscriptionFeed, paste: true)
            let row = app.descendants(matching: .any)
                .matching(identifier: "search-feed-row").firstMatch
            try waitFor(30, "feed address row for subscriptionFeed digest=\(opaqueDigest(Self.subscriptionFeed))") {
                row.exists && row.label.contains("anchor.fm")
            }
            let rowLabel = row.label
            let showTitle: String
            if let range = rowLabel.range(of: ", anchor.fm", options: .backwards) {
                showTitle = String(rowLabel[..<range.lowerBound])
            } else {
                showTitle = rowLabel
            }
            note("test_subscription_feed_digest=\(opaqueDigest(Self.subscriptionFeed)) title=\(showTitle)")
            let follow = app.buttons["search-feed-follow"]
            try waitFor(8, "follow button") { follow.exists && follow.label == "Follow" }
            follow.tap()
            try waitFor(10, "follow state changed to Following") { follow.label == "Following" }
            shot("subscription-followed")

            try closeSearch(app)
            try ensurePodcastTab(app)
            let cover = app.buttons["shows-shelf-cover-0"]
            try waitFor(10, "subscription on shelf before relaunch") {
                cover.exists && cover.label == showTitle
            }

            app.terminate()
            try launch(app)
            try assertIsolation(app, flowName: "temp-subscription")
            try tapTab(app, "tab-0")
            try waitFor(12, "subscription persisted on shelf after relaunch") {
                cover.exists && cover.label == showTitle
            }
            shot("subscription-persisted-after-relaunch")

            cover.tap()
            let channelFollow = app.buttons["channel-follow"]
            try waitFor(15, "Channel sheet subscription button") { channelFollow.exists }
            try waitFor(12, "Channel shows Following after relaunch") {
                channelFollow.label == "Following"
            }
            channelFollow.tap()
            let unsubscribe = app.buttons["Unsubscribe"]
            try waitFor(6, "Unsubscribe confirmation") { unsubscribe.exists }
            unsubscribe.tap()
            try waitFor(10, "Channel returns to Follow state") {
                channelFollow.exists && channelFollow.label == "Follow"
            }
            shot("subscription-unfollowed")
            try dismissSheet(app, marker: "channel-follow")
            try waitFor(8, "shelf no longer shows the test subscription") {
                !cover.exists || cover.label != showTitle
            }
            note("unfollowed_only_test_subscription title=\(showTitle)")
        }
    }

    // MARK: - 5. Real playback progress/pause/seek/resume + offline cached replay

    func testPlaybackProgressPauseSeekResumeAndOfflineCache() {
        flow("playback_and_offline_cache") {
            let episode = try shortNewsEpisodes(count: 1)[0]
            note("episode=\(episode.title) enclosure_digest=\(opaqueDigest(episode.enclosureURL))")
            note("offline_simulation_scope=app_http_stream_cache_avplayer_not_system_network")

            let app = makeApp(flowName: "playback-offline")
            try launch(app)
            try assertIsolation(app, flowName: "playback-offline")
            try openSearchTab(app)
            try submitSearch(app, text: "news", paste: false)
            try waitFor(15, "search result tabs") { app.buttons["chip-0-Channels"].exists }
            let episodesChip = app.descendants(matching: .any)
                .matching(identifier: "chip-1-Episodes").firstMatch
            try waitFor(6, "Episodes chip") { episodesChip.exists }
            episodesChip.tap()

            let titlePrefix = String(episode.title.prefix(24))
            var cardTitle: XCUIElement?
            try waitFor(25, "short episode card \(episode.title)") {
                let titles = app.descendants(matching: .any)
                    .matching(identifier: "episode-card-title")
                    .allElementsBoundByIndex
                cardTitle = titles.first { $0.exists && $0.label.hasPrefix(titlePrefix) }
                return cardTitle != nil
            }
            guard let cardTitle else { throw FlowError("episode card not found") }
            cardTitle.tap()
            let play = app.buttons["Play"].firstMatch
            try waitFor(6, "episode action group Play") { play.exists }
            play.tap()

            let miniTitle = app.staticTexts["mini-player-title"]
            try waitFor(20, "mini player after Play") { miniTitle.exists }
            miniTitle.tap()
            try waitFor(15, "full player sheet") { app.buttons["player-page-tab-1"].exists }
            try waitFor(25, "player progress ready") {
                guard let value = self.progressValue(app), value.duration > 30 else { return false }
                return value.position > 0.2
            }
            let first = try requireValue(progressValue(app), "initial progress")
            usleep(2_500_000)
            let second = try requireValue(progressValue(app), "advancing progress")
            try check(second.position > first.position + 1.0,
                      "playback position did not advance while playing (\(first.position) -> \(second.position))")
            note("playing_progress=\(first.position)->\(second.position) duration=\(second.duration)")
            shot("playback-progress")

            let playPause = app.buttons["player-play-pause"]
            try check(playPause.exists, "player play/pause control missing")
            playPause.tap()
            usleep(700_000)
            let paused1 = try requireValue(progressValue(app), "paused progress 1")
            usleep(2_000_000)
            let paused2 = try requireValue(progressValue(app), "paused progress 2")
            try check(abs(paused2.position - paused1.position) <= 0.9,
                      "playback kept advancing while paused (\(paused1.position) -> \(paused2.position))")
            note("paused_progress=\(paused1.position)->\(paused2.position)")

            let forward = app.buttons["player-forward-30"]
            try check(forward.exists, "player forward-30 control missing")
            forward.tap()
            try waitFor(5, "jump +30s while paused") {
                guard let value = self.progressValue(app) else { return false }
                return value.position >= paused2.position + 27
            }
            let jumped = try requireValue(progressValue(app), "progress after +30s")
            usleep(1_200_000)
            let stillPaused = try requireValue(progressValue(app), "progress after paused jump")
            try check(abs(stillPaused.position - jumped.position) <= 0.9,
                      "seek while paused unexpectedly advanced (\(jumped.position) -> \(stillPaused.position))")
            note("jumped_while_paused=\(paused2.position)->\(jumped.position)")

            playPause.tap()
            try waitFor(8, "resume advances progress") {
                guard let value = self.progressValue(app) else { return false }
                return value.position >= jumped.position + 1.0
            }
            let resumed = try requireValue(progressValue(app), "resumed progress")
            note("resumed_progress=\(jumped.position)->\(resumed.position)")
            shot("playback-resumed")

            // Pause once more so the position is persisted before relaunch.
            playPause.tap()
            usleep(900_000)
            let saved = try requireValue(progressValue(app), "saved progress before offline relaunch")
            note("saved_progress=\(saved.position)")
            try dismissSheet(app, marker: "player-page-tab-1")
            try closeSearch(app)

            // The play-driven download should finish; fall back to the manual
            // download control if needed.
            try tapTab(app, "tab-1")
            try waitFor(10, "playlist list") { app.collectionViews["playlist-episodes-list"].exists }
            let playlistCoverID = "playlist-episode-\(opaqueDigest(episode.enclosureURL))"
            try waitFor(15, "episode in Playlist") {
                self.cardElement(app, identifier: playlistCoverID) != nil
            }
            let downloaded = app.descendants(matching: .any)
                .matching(identifier: "episode-downloaded").firstMatch
            if !downloaded.waitForExistence(timeout: 15) {
                let download = app.descendants(matching: .any)
                    .matching(identifier: "episode-download").firstMatch
                if download.exists { download.tap() }
                try waitFor(25, "manual download reaches Downloaded") { downloaded.exists }
            }
            shot("playlist-downloaded-online")

            app.terminate()
            setOffline(app, true)
            try launch(app)
            try assertIsolation(app, flowName: "playback-offline", offline: true)
            try tapTab(app, "tab-1")
            try waitFor(12, "cached episode persists on Playlist offline") {
                self.cardElement(app, identifier: playlistCoverID) != nil
            }
            try waitFor(8, "disk-cached Downloaded marker offline") { downloaded.exists }
            shot("playlist-downloaded-offline")

            let offlineTitleQuery = app.descendants(matching: .any)
                .matching(identifier: "episode-card-title")
            try waitFor(8, "offline episode card") {
                offlineTitleQuery.allElementsBoundByIndex.contains {
                    $0.exists && $0.label.hasPrefix(titlePrefix)
                }
            }
            let offlineCard = offlineTitleQuery.allElementsBoundByIndex.first {
                $0.exists && $0.label.hasPrefix(titlePrefix)
            }!
            offlineCard.tap()
            let offlinePlay = app.buttons["Play"].firstMatch
            try waitFor(6, "offline Play action") { offlinePlay.exists }
            offlinePlay.tap()
            try waitFor(20, "offline mini player") { miniTitle.exists }
            miniTitle.tap()
            try waitFor(15, "offline player sheet") { app.buttons["player-page-tab-1"].exists }
            try waitFor(25, "cached audio starts offline") {
                guard let value = self.progressValue(app), value.duration > 30 else { return false }
                return value.position > 0.2
            }
            let offlineStart = try requireValue(progressValue(app), "offline start progress")
            try check(offlineStart.position >= max(3, saved.position - 12),
                      "cached replay did not restore saved progress (saved \(saved.position), resumed \(offlineStart.position))")
            usleep(2_500_000)
            let offlineAdvanced = try requireValue(progressValue(app), "offline advancing progress")
            try check(offlineAdvanced.position > offlineStart.position + 1.0,
                      "cached playback did not advance offline (\(offlineStart.position) -> \(offlineAdvanced.position))")
            try check(!app.buttons["Retry playback"].exists,
                      "offline cached playback surfaced Retry")
            note("offline_cached_playback=\(offlineStart.position)->\(offlineAdvanced.position) saved=\(saved.position)")
            shot("offline-cached-playback")

            app.terminate()
            setOffline(app, false)
            try launch(app)
            try assertIsolation(app, flowName: "playback-offline", offline: false)
            try tapTab(app, "tab-1")
            try waitFor(12, "episode persists after returning online") {
                self.cardElement(app, identifier: playlistCoverID) != nil
            }
            try waitFor(8, "download marker after returning online") { downloaded.exists }
            note("online_relaunch_cache_recovered=true")
        }
    }

    // MARK: - 6. Share link paste + consecutive deep links with timestamps

    func testShareLinkPasteAndConsecutiveDeepLinkTimestamps() {
        flow("share_links_and_timestamps") {
            let episodes = try shortNewsEpisodes(count: 2)
            let first = episodes[0]
            let second = episodes[1]
            let firstStart = 10
            let secondStart = 35
            note("link1=\(first.title) t=\(firstStart) link2=\(second.title) t=\(secondStart)")

            let app = makeApp(flowName: "share-links")
            try launch(app)
            try assertIsolation(app, flowName: "share-links")
            try openSearchTab(app)
            let websiteLink = websitePlayerLink(episode: first, startSeconds: firstStart)
            try submitSearch(app, text: websiteLink.absoluteString, paste: true)
            let feedRow = app.descendants(matching: .any)
                .matching(identifier: "search-feed-row").firstMatch
            try waitFor(35, "pasted share link resolves to feed row") {
                feedRow.exists && feedRow.label.contains("feeds.fastcast.ai")
            }
            let message = app.staticTexts["search-feed-message"]
            let messageText = message.exists ? message.label : ""
            try check(messageText.isEmpty,
                      "pasted share link showed an error: \(messageText)")
            shot("share-link-pasted-in-search")

            feedRow.tap()
            try waitFor(20, "pasted share link opens Channel") {
                app.buttons["channel-follow"].exists
            }
            try dismissSheet(app, marker: "channel-follow")

            let link1 = playerLink(scheme: "anycast", episode: first, startSeconds: firstStart)
            app.open(link1)
            let playerTitle = app.staticTexts["player-title"]
            try waitFor(30, "first deep link opens player") {
                app.buttons["player-page-tab-1"].exists && playerTitle.exists
            }
            try waitFor(20, "first deep link shows its episode title") {
                playerTitle.exists && playerTitle.label == first.title
            }
            try waitFor(30, "first deep link seeks near \(firstStart)s") {
                guard let value = self.progressValue(app), value.duration > 30 else { return false }
                return value.position >= Double(firstStart) - 2
                    && value.position <= Double(firstStart) + 20
            }
            let pos1 = try requireValue(progressValue(app), "first link progress")
            note("deep_link_1 title=\(playerTitle.label) pos=\(pos1.position) target=\(firstStart)")
            shot("deep-link-1-timestamp")

            let link2 = playerLink(scheme: "anycast", episode: second, startSeconds: secondStart)
            app.open(link2)
            try waitFor(30, "consecutive deep link replaces episode") {
                playerTitle.exists && playerTitle.label == second.title
                    && app.buttons["player-page-tab-1"].exists
            }
            try waitFor(30, "second deep link seeks near \(secondStart)s") {
                guard let value = self.progressValue(app), value.duration > 30 else { return false }
                return value.position >= Double(secondStart) - 2
                    && value.position <= Double(secondStart) + 20
            }
            let pos2 = try requireValue(progressValue(app), "second link progress")
            try check(first.title != second.title, "expected two distinct episodes")
            note("deep_link_2 title=\(playerTitle.label) pos=\(pos2.position) target=\(secondStart)")
            shot("deep-link-2-timestamp")
        }
    }
}
