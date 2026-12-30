import Foundation

public struct ScrollException: OptionSet, Sendable, Equatable {
    public let rawValue: UInt8

    public init(rawValue: UInt8) {
        self.rawValue = rawValue
    }

    public static let smooth = Self(rawValue: 1 << 0)
    public static let reverse = Self(rawValue: 1 << 1)

    public static func normalizedBundleID(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let components = trimmed.split(separator: ".", omittingEmptySubsequences: false)
        guard !trimmed.isEmpty, components.allSatisfy({ component in
            !component.isEmpty && component.utf8.allSatisfy { byte in
                switch byte {
                case 45, 48...57, 65...90, 97...122: return true
                default: return false
                }
            }
        }) else { return nil }
        return trimmed.lowercased()
    }

    private static let configOptions: [(key: String, flag: Self)] = [
        ("smooth", .smooth), ("reverse", .reverse),
    ]

    init?(configValue: String) {
        self = []
        for item in configValue.split(separator: ",", omittingEmptySubsequences: false) {
            let key = item.trimmingCharacters(in: .whitespaces).lowercased()
            guard let option = Self.configOptions.first(where: { $0.key == key }) else { return nil }
            insert(option.flag)
        }
    }

    var configValue: String {
        Self.configOptions.filter { contains($0.flag) }.map(\.key).joined(separator: ",")
    }
}

public struct MouseScrollSettings: Equatable, Sendable {
    public var reverseVertical = false
    public var reverseHorizontal = false
    public var smooth = false
    public var exceptions: [String: ScrollException] = ["cc.ffitch.shottr": [.smooth, .reverse]]

    public var step: Double = 33.6 {
        didSet { step = step.isFinite ? min(max(step, 1), 100) : Self().step }
    }

    public var speed: Double = 2.70 {
        didSet { speed = speed.isFinite ? min(max(speed, 0.5), 5) : Self().speed }
    }

    public var duration: Double = 4.35 {
        didSet { duration = duration.isFinite ? min(max(duration, 0.1), 5) : Self().duration }
    }

    public init() {}
}
