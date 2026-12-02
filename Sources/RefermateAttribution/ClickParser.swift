import CryptoKit
import Foundation

public enum RefermateAttributionConstants {
    public static let clickParamName = "rm_click"
    internal static var resourceBundle: Bundle { Bundle.module }
}

public enum RefermateClickParser {
    private static let whitespaceAndBomCharacterSet: CharacterSet = {
        var set = CharacterSet.whitespacesAndNewlines
        set.insert(charactersIn: "\u{FEFF}\u{00A0}")
        return set
    }()

    /// Validates a Refermate click identifier (16 lowercase hex chars, or
    /// `rmv_<32 base64url chars>` when `allowTest` is true).
    public static func parseClickId(_ value: String?, allowTest: Bool = true) -> String? {
        guard let raw = value else { return nil }
        let trimmed = raw.trimmingCharacters(in: whitespaceAndBomCharacterSet)
        guard !trimmed.isEmpty else { return nil }
        if isLiveClickId(trimmed) {
            return trimmed
        }
        if allowTest && isTestClickId(trimmed) {
            return trimmed
        }
        return nil
    }

    public static func isLiveClickId(_ value: String) -> Bool {
        let scalars = value.unicodeScalars
        guard scalars.count == 16 else { return false }
        for scalar in scalars {
            let v = scalar.value
            let isDigit = v >= 0x30 && v <= 0x39
            let isLowerHex = v >= 0x61 && v <= 0x66
            if !isDigit && !isLowerHex {
                return false
            }
        }
        return true
    }

    public static func isTestClickId(_ value: String) -> Bool {
        guard value.hasPrefix("rmv_") else { return false }
        let suffix = value.dropFirst(4)
        guard suffix.unicodeScalars.count == 32 else { return false }
        for scalar in suffix.unicodeScalars {
            let v = scalar.value
            let isUpper = v >= 0x41 && v <= 0x5A
            let isLower = v >= 0x61 && v <= 0x7A
            let isDigit = v >= 0x30 && v <= 0x39
            let isDashOrUnderscore = v == 0x2D || v == 0x5F
            if !isUpper && !isLower && !isDigit && !isDashOrUnderscore {
                return false
            }
        }
        return true
    }

    /// Extracts and validates `?rm_click=...` from a Universal Link, custom-scheme
    /// deep link, or relative path. Ignores hash fragments (`#...`) and rejects
    /// invalid percent-encoding sequences.
    public static func extractClickFromUrl(_ link: String?, allowTest: Bool = true) -> String? {
        guard let raw = link else { return nil }
        let trimmed = raw.trimmingCharacters(in: whitespaceAndBomCharacterSet)
        guard !trimmed.isEmpty else { return nil }
        let beforeHash: Substring
        if let hashIndex = trimmed.firstIndex(of: "#") {
            beforeHash = trimmed[..<hashIndex]
        } else {
            beforeHash = trimmed[...]
        }
        guard let queryIndex = beforeHash.firstIndex(of: "?") else { return nil }
        let query = String(beforeHash[beforeHash.index(after: queryIndex)...])
        let value = extractQueryParam(query: query, paramName: RefermateAttributionConstants.clickParamName)
        return parseClickId(value, allowTest: allowTest)
    }

    /// Extracts `rm_click` from a Play Install Referrer query string (included for
    /// cross-language contract vector parity). Only unwraps a wholly URL-encoded
    /// string when no top-level `=` exists.
    public static func parsePlayInstallReferrerClick(_ referrer: String?, allowTest: Bool = true) -> String? {
        guard let raw = referrer else { return nil }
        let trimmed = raw.trimmingCharacters(in: whitespaceAndBomCharacterSet)
        guard !trimmed.isEmpty else { return nil }
        if let direct = parseClickId(
            extractQueryParam(query: trimmed, paramName: RefermateAttributionConstants.clickParamName),
            allowTest: allowTest
        ) {
            return direct
        }
        if trimmed.contains("=") || !trimmed.contains("%") {
            return nil
        }
        guard let decoded = safeDecodeQueryComponent(trimmed) else { return nil }
        return parseClickId(
            extractQueryParam(query: decoded, paramName: RefermateAttributionConstants.clickParamName),
            allowTest: allowTest
        )
    }

    /// Parses text pasted via iOS `UIPasteControl`.
    /// Requires an `http(s)` URL with a valid DNS host and no embedded userinfo
    /// (unless `allowBareToken` is explicitly true), and enforces fail-closed
    /// `allowedHosts` matching when provided.
    public static func parseIosDeferredClickPayload(
        _ raw: String?,
        allowedHosts: [String]? = nil,
        allowBareToken: Bool = false,
        allowTest: Bool = true
    ) -> String? {
        guard let input = raw else { return nil }
        let trimmed = input.trimmingCharacters(in: whitespaceAndBomCharacterSet)
        guard !trimmed.isEmpty else { return nil }

        if allowBareToken, let bare = parseClickId(trimmed, allowTest: allowTest) {
            return bare
        }

        guard let parsedHost = parseHttpUrlHostStrict(trimmed) else {
            return nil
        }

        if let allowedHosts {
            let normalizedAllowed = allowedHosts.map(normalizeHost).filter { !$0.isEmpty }
            guard !normalizedAllowed.isEmpty else { return nil }
            guard hostMatchesAllowed(host: parsedHost, allowedHosts: normalizedAllowed) else {
                return nil
            }
        }

        return extractClickFromUrl(trimmed, allowTest: allowTest)
    }

    /// Computes the deterministic Partner App event ID matching `@refermate/mobile-attribution/server`.
    public static func partnerAppEventId(
        event: String,
        clickId: String? = nil,
        customerId: String? = nil,
        test: Bool = false
    ) -> String? {
        let scope = test ? "test" : "live"
        if let clickId, !clickId.isEmpty {
            return "\(event):\(scope):click:\(clickId)"
        }
        if let customerId, !customerId.isEmpty {
            let digest = SHA256.hash(data: Data(customerId.utf8))
            let hex = digest.map { String(format: "%02x", $0) }.joined()
            return "\(event):\(scope):customer:sha256:\(String(hex.prefix(32)))"
        }
        return nil
    }

    // MARK: - Internal helpers

    static func extractQueryParam(query: String, paramName: String) -> String? {
        let body = query.hasPrefix("?") ? String(query.dropFirst()) : query
        guard !body.isEmpty else { return nil }
        for part in body.split(separator: "&", omittingEmptySubsequences: true) {
            let rawKey: String
            let rawValue: String
            if let eqIndex = part.firstIndex(of: "=") {
                rawKey = String(part[..<eqIndex])
                rawValue = String(part[part.index(after: eqIndex)...])
            } else {
                rawKey = String(part)
                rawValue = ""
            }
            guard let key = safeDecodeQueryComponent(rawKey), key == paramName else {
                continue
            }
            return safeDecodeQueryComponent(rawValue)
        }
        return nil
    }

    /// Strict percent-decoding matching JavaScript's `decodeURIComponent(v.replace(/\+/g, " "))`.
    /// Rejects truncated/malformed `%XX` escapes and invalid UTF-8 byte sequences.
    static func safeDecodeQueryComponent(_ value: String) -> String? {
        let plusReplaced = value.replacingOccurrences(of: "+", with: " ")
        var bytes: [UInt8] = []
        bytes.reserveCapacity(plusReplaced.utf8.count)
        let utf8 = Array(plusReplaced.utf8)
        var i = 0
        while i < utf8.count {
            let byte = utf8[i]
            if byte == 0x25 { // '%'
                guard i + 2 < utf8.count,
                      let high = hexValue(utf8[i + 1]),
                      let low = hexValue(utf8[i + 2])
                else {
                    return nil
                }
                bytes.append((high << 4) | low)
                i += 3
            } else {
                bytes.append(byte)
                i += 1
            }
        }
        return String(bytes: bytes, encoding: .utf8)
    }

    private static func hexValue(_ byte: UInt8) -> UInt8? {
        if byte >= 0x30 && byte <= 0x39 { return byte - 0x30 }
        if byte >= 0x41 && byte <= 0x46 { return byte - 0x41 + 10 }
        if byte >= 0x61 && byte <= 0x66 { return byte - 0x61 + 10 }
        return nil
    }

    private static func parseHttpUrlHostStrict(_ raw: String) -> String? {
        let lower = raw.lowercased()
        let remainder: Substring
        if lower.hasPrefix("https://") {
            remainder = raw.dropFirst(8)
        } else if lower.hasPrefix("http://") {
            remainder = raw.dropFirst(7)
        } else {
            return nil
        }

        let authorityEnd = remainder.firstIndex { ch in
            ch == "/" || ch == "?" || ch == "#" || ch == "\\"
        } ?? remainder.endIndex
        let authority = String(remainder[..<authorityEnd])
        guard !authority.isEmpty else { return nil }
        if authority.contains("@") { return nil }

        for scalar in authority.unicodeScalars {
            let v = scalar.value
            if v <= 0x1F || v == 0x7F || CharacterSet.whitespacesAndNewlines.contains(scalar) {
                return nil
            }
        }

        var hostPart = authority
        if let colonIndex = authority.lastIndex(of: ":") {
            let portPart = String(authority[authority.index(after: colonIndex)...])
            guard !portPart.isEmpty, portPart.count <= 5,
                  portPart.unicodeScalars.allSatisfy({ $0.value >= 0x30 && $0.value <= 0x39 }),
                  let portNumber = Int(portPart), portNumber <= 65535
            else {
                return nil
            }
            hostPart = String(authority[..<colonIndex])
        }

        let normalized = normalizeHost(hostPart)
        guard !normalized.isEmpty, isValidDnsHostname(normalized) else { return nil }
        return normalized
    }

    private static func normalizeHost(_ host: String) -> String {
        var result = host.trimmingCharacters(in: whitespaceAndBomCharacterSet).lowercased()
        while result.hasSuffix(".") {
            result.removeLast()
        }
        return result
    }

    private static func isValidDnsHostname(_ host: String) -> Bool {
        let labels = host.split(separator: ".", omittingEmptySubsequences: false)
        guard !labels.isEmpty else { return false }
        for label in labels {
            guard !label.isEmpty else { return false }
            guard let first = label.unicodeScalars.first,
                  let last = label.unicodeScalars.last,
                  isAsciiAlphaNum(first.value),
                  isAsciiAlphaNum(last.value)
            else {
                return false
            }
            for scalar in label.unicodeScalars {
                let v = scalar.value
                if !isAsciiAlphaNum(v) && v != 0x2D {
                    return false
                }
            }
        }
        return true
    }

    private static func isAsciiAlphaNum(_ v: UInt32) -> Bool {
        (v >= 0x30 && v <= 0x39) || (v >= 0x61 && v <= 0x7A)
    }

    private static func hostMatchesAllowed(host: String, allowedHosts: [String]) -> Bool {
        let normalizedHost = normalizeHost(host)
        guard !normalizedHost.isEmpty else { return false }
        for allowed in allowedHosts {
            let normalizedAllowed = normalizeHost(allowed)
            guard !normalizedAllowed.isEmpty else { continue }
            if normalizedHost == normalizedAllowed || normalizedHost.hasSuffix(".\(normalizedAllowed)") {
                return true
            }
        }
        return false
    }
}
