import Foundation

/// Production trust configuration. GitHub's unsigned discovery response is
/// advisory only; a Sparkle session is permitted only for the selected stable
/// version and the canonical update asset after the runtime has been drained.
public enum SignedUpdatePolicy {
    public static let feedURL = "https://github.com/Peppio1/MacSync-Lite/releases/latest/download/appcast.xml"

    public static func assetURL(version: String) -> URL? {
        guard let parts = StableUpdateRelease.version(version),
              parts.map(String.init).joined(separator: ".") == version else { return nil }
        return URL(string: "https://github.com/Peppio1/MacSync-Lite/releases/download/v\(version)/MacSync-Lite-v\(version)-universal.zip")
    }

    public static func accepts(installed: String, requested: String, offered: String,
                               channel: String?, asset: URL?) -> Bool {
        guard let old = StableUpdateRelease.version(installed),
              let new = StableUpdateRelease.version(requested),
              old.lexicographicallyPrecedes(new), requested == offered,
              channel == nil || channel == "",
              let canonical = assetURL(version: requested), asset == canonical else { return false }
        return true
    }
}

