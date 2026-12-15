import Foundation

public struct CachedAudioFile: Equatable, Sendable {
    public let url: URL
    public let identity: String

    public init?(url: URL) {
        guard url.isFileURL,
              let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              attributes[.type] as? FileAttributeType == .typeRegular,
              let number = attributes[.systemFileNumber] as? NSNumber,
              let device = attributes[.systemNumber] as? NSNumber,
              let created = attributes[.creationDate] as? Date,
              let modified = attributes[.modificationDate] as? Date,
              let length = attributes[.size] as? NSNumber,
              length.int64Value > 0 else { return nil }
        self.url = url
        identity = [url.lastPathComponent, device.stringValue, number.stringValue,
                    String(created.timeIntervalSince1970), String(modified.timeIntervalSince1970), length.stringValue].joined(separator: "|")
    }

    public var isCurrent: Bool { Self(url: url) == self }
}
