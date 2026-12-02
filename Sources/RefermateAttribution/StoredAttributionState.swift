import Foundation

public enum RefermateCaptureMethod: String, Codable, Equatable, Sendable {
    case deepLink = "deep_link"
    case playReferrer = "play_referrer"
    case iosServerMatch = "ios_server_match"
    case iosPasteControl = "ios_paste_control"
}

public enum RefermateMatchConfidence: String, Codable, Equatable, Sendable {
    case deterministic
    case probabilistic
}

public struct StoredAttributionState: Equatable, Sendable {
    public var click: String?
    public var captureMethod: RefermateCaptureMethod?
    public var matchConfidence: RefermateMatchConfidence?
    public var installTimeMs: Int64?
    public var iosDeferredChecked: Bool
    public var iosProbabilisticChecked: Bool
    public var playChecked: Bool

    public init(
        click: String? = nil,
        captureMethod: RefermateCaptureMethod? = nil,
        matchConfidence: RefermateMatchConfidence? = nil,
        installTimeMs: Int64? = nil,
        iosDeferredChecked: Bool = false,
        iosProbabilisticChecked: Bool = false,
        playChecked: Bool = false
    ) {
        self.click = click
        self.captureMethod = captureMethod
        self.matchConfidence = matchConfidence
        self.installTimeMs = installTimeMs
        self.iosDeferredChecked = iosDeferredChecked
        self.iosProbabilisticChecked = iosProbabilisticChecked
        self.playChecked = playChecked
    }

    public static let empty = StoredAttributionState()

    /// Decodes persisted JSON or legacy bare-click strings, matching
    /// `@refermate/mobile-attribution@0.3.0` (`contract-vectors.json`).
    public static func decode(from raw: String?, allowTest: Bool = true) -> StoredAttributionState {
        guard let raw, !raw.isEmpty else { return .empty }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .empty }

        if let bare = RefermateClickParser.parseClickId(trimmed, allowTest: allowTest) {
            return StoredAttributionState(
                click: bare,
                captureMethod: .deepLink,
                matchConfidence: .deterministic,
                installTimeMs: nil,
                iosDeferredChecked: true,
                iosProbabilisticChecked: true,
                playChecked: false
            )
        }

        guard let data = trimmed.data(using: .utf8),
              let jsonObject = try? JSONSerialization.jsonObject(with: data, options: []),
              let dict = jsonObject as? [String: Any]
        else {
            return .empty
        }

        let click = RefermateClickParser.parseClickId(dict["click"] as? String, allowTest: allowTest)
        let playChecked = (dict["playChecked"] as? Bool) ?? false

        // Upgraders from 0.1.x lacked `iosDeferredChecked`; treat as already checked.
        let iosDeferredChecked: Bool
        if let explicitDeferred = dict["iosDeferredChecked"] as? Bool {
            iosDeferredChecked = explicitDeferred
        } else {
            iosDeferredChecked = true
        }

        // Upgraders from 0.1.x/0.2.x lacked `iosProbabilisticChecked`; treat as checked
        // so existing installed users never fire retroactive server-match probes.
        let iosProbabilisticChecked: Bool
        if let explicitProb = dict["iosProbabilisticChecked"] as? Bool {
            iosProbabilisticChecked = explicitProb
        } else {
            iosProbabilisticChecked = true
        }

        let captureMethod: RefermateCaptureMethod?
        if click != nil, let rawMethod = dict["captureMethod"] as? String {
            captureMethod = RefermateCaptureMethod(rawValue: rawMethod)
        } else {
            captureMethod = nil
        }

        let matchConfidence: RefermateMatchConfidence?
        if click != nil {
            if let rawConf = dict["matchConfidence"] as? String,
               let parsedConf = RefermateMatchConfidence(rawValue: rawConf)
            {
                matchConfidence = parsedConf
            } else if captureMethod == .iosServerMatch {
                matchConfidence = .probabilistic
            } else {
                matchConfidence = .deterministic
            }
        } else {
            matchConfidence = nil
        }

        let installTimeMs: Int64?
        if let number = dict["installTimeMs"] as? NSNumber,
           CFGetTypeID(number) != CFBooleanGetTypeID()
        {
            let value = number.doubleValue
            // Guard upper bound strictly below Double(Int64.max) so Int64(value) never traps.
            if value.isFinite && value > 0 && value < 9_223_372_036_854_774_784.0 {
                installTimeMs = Int64(value)
            } else {
                installTimeMs = nil
            }
        } else {
            installTimeMs = nil
        }

        return StoredAttributionState(
            click: click,
            captureMethod: captureMethod,
            matchConfidence: matchConfidence,
            installTimeMs: installTimeMs,
            iosDeferredChecked: iosDeferredChecked,
            iosProbabilisticChecked: iosProbabilisticChecked,
            playChecked: playChecked
        )
    }

    public func encode() -> String {
        var dict: [String: Any] = [
            "click": click ?? NSNull(),
            "iosDeferredChecked": iosDeferredChecked,
            "iosProbabilisticChecked": iosProbabilisticChecked,
            "playChecked": playChecked,
        ]
        if let click, !click.isEmpty {
            if let captureMethod {
                dict["captureMethod"] = captureMethod.rawValue
            }
            if let matchConfidence {
                dict["matchConfidence"] = matchConfidence.rawValue
            }
        }
        if let installTimeMs {
            dict["installTimeMs"] = installTimeMs
        }
        guard let data = try? JSONSerialization.data(withJSONObject: dict, options: [.sortedKeys]),
              let string = String(data: data, encoding: .utf8)
        else {
            return "{}"
        }
        return string
    }
}
