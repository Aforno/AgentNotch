import Foundation

/// A coding key for any field name, for payloads whose fields have per-vendor aliases.
struct AnyCodingKey: CodingKey {
    let stringValue: String
    var intValue: Int? { nil }

    init(_ stringValue: String) { self.stringValue = stringValue }
    init?(stringValue: String) { self.init(stringValue) }
    init?(intValue: Int) { nil }
}

extension KeyedDecodingContainer where Key == AnyCodingKey {
    /// The first of `keys` holding a `T`. Missing, null, and mistyped fields are
    /// skipped, so a bad alias never hides a good one.
    func first<T: Decodable>(_ type: T.Type, _ keys: String...) -> T? {
        for key in keys {
            if let value = try? decodeIfPresent(type, forKey: AnyCodingKey(key)) {
                return value
            }
        }
        return nil
    }
}

extension KeyedDecodingContainer {
    func decodeFlexibleStringIfPresent(forKey key: Key) -> String? {
        guard contains(key) else { return nil }
        if let value = try? decodeIfPresent(String.self, forKey: key) {
            return value
        }
        guard let value = try? decode(JSONValue.self, forKey: key) else { return nil }
        if let string = value.stringValue { return string }
        if let message = value.objectValue?["message"]?.stringValue { return message }
        return value.objectValue?["error"]?.stringValue
    }

    func decodeFlexibleDateIfPresent(forKeys keys: [Key]) -> Date? {
        for key in keys where contains(key) {
            if let value = try? decode(String.self, forKey: key) {
                if let date = try? Date(
                    value,
                    strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: true)
                ) {
                    return date
                }
                if let date = try? Date(value, strategy: Date.ISO8601FormatStyle()) {
                    return date
                }
            }
            if let value = try? decode(Double.self, forKey: key) {
                let seconds = value > 10_000_000_000 ? value / 1_000 : value
                return Date(timeIntervalSince1970: seconds)
            }
        }
        return nil
    }
}
