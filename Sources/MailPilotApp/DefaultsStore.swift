import Foundation

enum DefaultsStore {
    static func bool(_ key: String, default fallback: Bool = false) -> Bool {
        UserDefaults.standard.object(forKey: key) != nil
            ? UserDefaults.standard.bool(forKey: key)
            : fallback
    }

    static func codable<T: Decodable>(_ type: T.Type, forKey key: String, default fallback: T) -> T {
        guard let data = UserDefaults.standard.data(forKey: key),
              let decoded = try? JSONDecoder().decode(type, from: data) else { return fallback }
        return decoded
    }

    static func setCodable<T: Encodable>(_ value: T, forKey key: String) {
        if let data = try? JSONEncoder().encode(value) {
            UserDefaults.standard.set(data, forKey: key)
        }
    }
}
