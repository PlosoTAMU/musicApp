import AVFoundation

/// Song lengths for list rows, read once per file from its header and kept
/// in memory (and in UserDefaults, so a cold launch shows them at once).
@MainActor
final class DurationCache: ObservableObject {
    static let shared = DurationCache()
    @Published private(set) var seconds: [UUID: Double] = [:]
    private var pending = Set<UUID>()
    private static let key = "pulsor.durations.v1"

    private init() {
        if let d = UserDefaults.standard.dictionary(forKey: Self.key) as? [String: Double] {
            for (k, v) in d { if let id = UUID(uuidString: k) { seconds[id] = v } }
        }
    }

    func load(_ id: UUID, url: URL) {
        guard seconds[id] == nil, !pending.contains(id) else { return }
        pending.insert(id)
        Task {
            let t = try? await AVURLAsset(url: url).load(.duration)
            pending.remove(id)
            guard let t, t.isNumeric, t.seconds > 0 else { return }
            seconds[id] = t.seconds
            UserDefaults.standard.set(Dictionary(uniqueKeysWithValues: seconds.map { ($0.key.uuidString, $0.value) }),
                                      forKey: Self.key)
        }
    }

    /// "3:07", or for an hour and more "1:02:07".
    static func format(_ s: Double) -> String {
        let n = Int(s.rounded())
        return n >= 3600 ? String(format: "%d:%02d:%02d", n / 3600, n / 60 % 60, n % 60)
                         : String(format: "%d:%02d", n / 60, n % 60)
    }
}
