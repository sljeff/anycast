import Foundation

/// Debug-only launch seams for the opt-in acceptance runner.
/// Offline acceptance is app-level fault simulation: `HTTPClient` REST and
/// stream requests, `EpisodeCacheStore` downloads and `AVPlayerEngine` remote
/// or progressive loads are rejected, while cached local audio still plays.
/// It never changes system network settings and does not intercept unrelated
/// direct `URLSession` users such as image loaders.
/// Every value is inert unless the runner explicitly sets `ANYCAST_E2E_ROOT`,
/// so normal debug builds, CI, and release builds behave exactly as before.
public enum E2ELaunch {

    /// Sanitized test-root name from `ANYCAST_E2E_ROOT`; nil outside an
    /// explicitly isolated acceptance run.
    public static var rootName: String? {
        #if DEBUG
        guard let raw = ProcessInfo.processInfo.environment["ANYCAST_E2E_ROOT"]?
            .trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty
        else { return nil }
        let allowed = raw.map { character -> Character in
            character.isLetter || character.isNumber || character == "-" || character == "_"
                ? character : "_"
        }
        let name = String(allowed)
        return name.isEmpty ? nil : name
        #else
        return nil
        #endif
    }

    public static var isIsolated: Bool { rootName != nil }

    /// The isolated runner must explicitly request a signed-out launch. The
    /// flag is consumed by startup/auth before any account work can run.
    public static var requiresSignedOut: Bool {
        #if DEBUG
        return isIsolated && ProcessInfo.processInfo.environment["ANYCAST_E2E_SIGNED_OUT"] == "1"
        #else
        return false
        #endif
    }

    /// Container-relative isolated root path (never the production paths).
    public static var relativeRootPath: String? {
        guard let rootName else { return nil }
        return "Documents/e2e-runs/\(rootName)"
    }

    /// Run id echoed by the app from the UI test launch environment, falling
    /// back to the isolated root name when only that is provided.
    public static var reportedRunID: String? {
        #if DEBUG
        guard let rootName else { return nil }
        guard let raw = ProcessInfo.processInfo.environment["E2E_RUN_ID"]?
            .trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty
        else { return rootName }
        let allowed = raw.map { character -> Character in
            character.isLetter || character.isNumber || character == "-" || character == "_"
                ? character : "_"
        }
        let name = String(allowed)
        return name.isEmpty ? rootName : name
        #else
        return nil
        #endif
    }

    /// Probe string exposed in the DEBUG accessibility tree so the UI test
    /// verifies run id, isolated root and signed-out UID before Follow/play.
    public static func isolationProbeValue(uid: String?) -> String? {
        #if DEBUG
        guard let rootName, let relativeRootPath, let runID = reportedRunID else { return nil }
        return "run=\(runID);root=\(relativeRootPath);uid=\(uid == nil ? "nil" : "present")"
            + ";signedOut=\(requiresSignedOut ? 1 : 0);offline=\(isOffline ? 1 : 0)"
        #else
        return nil
        #endif
    }

    /// App-side proof written under the isolated root: run id, absolute root
    /// and whether the active auth UID is nil. No raw UID or URL is stored.
    public static func writeIsolationRecord(uid: String?) {
        #if DEBUG
        guard let rootName, let root = rootDirectory, let relativeRootPath else { return }
        let record: [String: Any] = [
            "run_id": reportedRunID ?? rootName,
            "root_name": rootName,
            "root": root.path,
            "relative_root": relativeRootPath,
            "documents": root.appendingPathComponent("Documents", isDirectory: true).path,
            "uid_nil": uid == nil,
            "signed_out": requiresSignedOut,
            "offline": isOffline,
        ]
        guard let data = try? JSONSerialization.data(
            withJSONObject: record, options: [.prettyPrinted, .sortedKeys]
        ) else { return }
        try? data.write(
            to: root.appendingPathComponent("isolation.json", isDirectory: false),
            options: .atomic
        )
        #endif
    }

    /// Local network-failure simulation used only by the offline acceptance
    /// flow. It never changes simulator or host network settings.
    public static var isOffline: Bool {
        #if DEBUG
        return isIsolated && ProcessInfo.processInfo.environment["ANYCAST_E2E_OFFLINE"] == "1"
        #else
        return false
        #endif
    }

    /// Root created under the app's own Documents directory: the production
    /// container files are never touched by isolated runs.
    public static var rootDirectory: URL? {
        guard let rootName else { return nil }
        guard let documents = FileManager.default.urls(
            for: .documentDirectory, in: .userDomainMask
        ).first else { return nil }
        let root = documents
            .appendingPathComponent("e2e-runs", isDirectory: true)
            .appendingPathComponent(rootName, isDirectory: true)
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    /// Append-only per-run request trace used as D1-accounting evidence.
    public static var traceFileURL: URL? {
        rootDirectory?.appendingPathComponent("network.log", isDirectory: false)
    }

    /// Raw request URL is deliberately never persisted by the trace.
    public static var traceUsesRedactedRoutes: Bool { true }

    /// Isolated cache base (matches `ApplicationPaths` for isolated runs).
    public static var cacheDirectory: URL? {
        rootDirectory?.appendingPathComponent("Library/Caches", isDirectory: true)
    }

    /// Separate defaults suite for recent searches in isolated runs.
    public static func defaults() -> UserDefaults {
        guard let rootName, let suite = UserDefaults(suiteName: "anycast.e2e.\(rootName)") else {
            return .standard
        }
        return suite
    }
}
