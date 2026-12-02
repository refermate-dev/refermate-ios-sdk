import CryptoKit
import Foundation
#if canImport(DeviceCheck)
import DeviceCheck
#endif

public enum RefermateIosDeviceFamily: String, Codable, Equatable, Sendable {
    case iphone
    case ipad
}

public enum RefermateIosServerMatchOutcome: Equatable, Sendable {
    case matched(clickId: String, matchConfidence: RefermateMatchConfidence)
    case miss
    case ambiguous
    case disabled
    case unavailable
}

public protocol RefermateIosServerMatcher: Sendable {
    func match(deviceFamily: RefermateIosDeviceFamily) async -> RefermateIosServerMatchOutcome
}

public protocol RefermateAppAttestProvider: Sendable {
    var isSupported: Bool { get }
    func generateKey() async throws -> String
    func attestKey(keyId: String, clientDataHash: Data) async throws -> Data
}

public enum RefermateAppAttestError: Error, Sendable {
    case unsupported
}

#if canImport(DeviceCheck) && !os(macOS)
@available(iOS 14.0, *)
public struct SystemAppAttestProvider: RefermateAppAttestProvider {
    public init() {}

    public var isSupported: Bool {
        DCAppAttestService.shared.isSupported
    }

    public func generateKey() async throws -> String {
        guard isSupported else { throw RefermateAppAttestError.unsupported }
        return try await DCAppAttestService.shared.generateKey()
    }

    public func attestKey(keyId: String, clientDataHash: Data) async throws -> Data {
        guard isSupported else { throw RefermateAppAttestError.unsupported }
        return try await DCAppAttestService.shared.attestKey(keyId, clientDataHash: clientDataHash)
    }
}
#endif

public enum RefermateIosMatchChallenge {
    public static let defaultAppScope = "refermate-ios"

    /// Canonical pipe-delimited ASCII challenge string matching
    /// `apps/nextjs/src/lib/services/mobile-attribution/ios-deferred-match.ts`.
    public static func challengeString(
        appScope: String = defaultAppScope,
        deviceFamily: RefermateIosDeviceFamily,
        keyId: String,
        nonce: String
    ) -> String {
        "refermate-ios-match:v1|\(appScope)|\(deviceFamily.rawValue)|\(keyId)|\(nonce)"
    }

    public static func clientDataHash(
        appScope: String = defaultAppScope,
        deviceFamily: RefermateIosDeviceFamily,
        keyId: String,
        nonce: String
    ) -> Data {
        let string = challengeString(
            appScope: appScope,
            deviceFamily: deviceFamily,
            keyId: keyId,
            nonce: nonce
        )
        return Data(SHA256.hash(data: Data(string.utf8)))
    }
}

public struct RefermateHttpResponse: Sendable {
    public let statusCode: Int
    public let body: Data

    public init(statusCode: Int, body: Data) {
        self.statusCode = statusCode
        self.body = body
    }
}

public protocol RefermateHttpTransport: Sendable {
    func postJson(url: URL, body: Data, timeoutSeconds: TimeInterval) async throws -> RefermateHttpResponse
}

public struct URLSessionHttpTransport: RefermateHttpTransport {
    private let session: URLSession

    public init(session: URLSession = .shared) {
        self.session = session
    }

    public func postJson(url: URL, body: Data, timeoutSeconds: TimeInterval) async throws -> RefermateHttpResponse {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeoutSeconds)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.httpBody = body
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw URLError(.badServerResponse)
        }
        return RefermateHttpResponse(statusCode: http.statusCode, body: data)
    }
}

/// First-party HTTP server matcher calling `/api/mobile-attribution/match-nonce`
/// and `/api/mobile-attribution/match` with an isolated App Attest key slot,
/// persisted pending-envelope retry for dropped responses, and one-shot `401 rotate`.
public final class HttpIosServerMatcher: RefermateIosServerMatcher, @unchecked Sendable {
    private struct PendingEnvelope: Codable, Sendable {
        let keyId: String
        let nonce: String
        let attestation: String
        let deviceFamily: RefermateIosDeviceFamily
        let expiresAtMs: Int64
    }

    private let baseURL: URL
    private let appScope: String
    private let timeoutSeconds: TimeInterval
    private let transport: RefermateHttpTransport
    private let attestProvider: RefermateAppAttestProvider?
    private let keyStorage: RefermateAttributionStorage
    private let pendingStorage: RefermateAttributionStorage
    private let nowMs: @Sendable () -> Int64

    public init(
        baseURL: URL,
        appScope: String = RefermateIosMatchChallenge.defaultAppScope,
        timeoutSeconds: TimeInterval = 8.0,
        transport: RefermateHttpTransport = URLSessionHttpTransport(),
        attestProvider: RefermateAppAttestProvider? = nil,
        keyStorage: RefermateAttributionStorage? = nil,
        pendingStorage: RefermateAttributionStorage? = nil,
        nowMs: @escaping @Sendable () -> Int64 = { Int64(Date().timeIntervalSince1970 * 1000) }
    ) {
        self.baseURL = baseURL
        self.appScope = appScope
        self.timeoutSeconds = timeoutSeconds
        self.transport = transport
        #if canImport(DeviceCheck) && !os(macOS)
        self.attestProvider = attestProvider ?? SystemAppAttestProvider()
        #else
        self.attestProvider = attestProvider
        #endif

        let slotTag = Self.slotSuffix(baseURL: baseURL, appScope: appScope)
        self.keyStorage = keyStorage ?? KeychainAttributionStorage(
            service: "com.refermate.attribution.attest",
            account: "native-attribution-\(slotTag)"
        )
        self.pendingStorage = pendingStorage ?? UserDefaultsInstallSentinelStorage(
            key: "refermate_ios_match_pending_\(slotTag)"
        )
        self.nowMs = nowMs
    }

    public static func slotSuffix(baseURL: URL, appScope: String) -> String {
        let origin = "\(baseURL.scheme?.lowercased() ?? "https")://\(baseURL.host?.lowercased() ?? ""):\(baseURL.port ?? (baseURL.scheme == "http" ? 80 : 443))"
        let digest = SHA256.hash(data: Data("\(origin)|\(appScope)".utf8))
        return digest.prefix(4).map { String(format: "%02x", $0) }.joined()
    }

    public func match(deviceFamily: RefermateIosDeviceFamily) async -> RefermateIosServerMatchOutcome {
        guard let attestProvider, attestProvider.isSupported else {
            return .unavailable
        }

        // First replay any persisted pending envelope from a dropped response so
        // Apple's one-time `attestKey` is never re-invoked on the same keyId.
        if let pending = loadValidPendingEnvelope(deviceFamily: deviceFamily) {
            let outcome = await postMatch(envelope: pending)
            switch outcome {
            case let .matched(clickId, confidence):
                pendingStorage.remove()
                keyStorage.remove()
                return .matched(clickId: clickId, matchConfidence: confidence)
            case .miss:
                pendingStorage.remove()
                keyStorage.remove()
                return .miss
            case .ambiguous:
                pendingStorage.remove()
                keyStorage.remove()
                return .ambiguous
            case .disabled:
                pendingStorage.remove()
                keyStorage.remove()
                return .disabled
            case .rotate:
                pendingStorage.remove()
                keyStorage.remove()
                return await attemptFreshMatch(deviceFamily: deviceFamily, attestProvider: attestProvider, allowRotate: false)
            case .unavailable:
                return .unavailable
            }
        }

        return await attemptFreshMatch(deviceFamily: deviceFamily, attestProvider: attestProvider, allowRotate: true)
    }

    private enum InternalMatchOutcome {
        case matched(clickId: String, matchConfidence: RefermateMatchConfidence)
        case miss
        case ambiguous
        case disabled
        case rotate
        case unavailable
    }

    private func attemptFreshMatch(
        deviceFamily: RefermateIosDeviceFamily,
        attestProvider: RefermateAppAttestProvider,
        allowRotate: Bool
    ) async -> RefermateIosServerMatchOutcome {
        do {
            let keyId = try await loadOrGenerateKeyId(attestProvider: attestProvider)
            let nonceOutcome = try await requestNonce(keyId: keyId)
            switch nonceOutcome {
            case .disabled:
                return .disabled
            case .unavailable:
                return .unavailable
            case let .issued(nonce, expiresInSeconds):
                let hash = RefermateIosMatchChallenge.clientDataHash(
                    appScope: appScope,
                    deviceFamily: deviceFamily,
                    keyId: keyId,
                    nonce: nonce
                )
                let attestationData: Data
                do {
                    attestationData = try await attestProvider.attestKey(keyId: keyId, clientDataHash: hash)
                } catch {
                    // Local App Attest failure (e.g. already-attested or invalid key
                    // surviving reinstall): retire key and rotate once cleanly.
                    keyStorage.remove()
                    if allowRotate {
                        return await attemptFreshMatch(
                            deviceFamily: deviceFamily,
                            attestProvider: attestProvider,
                            allowRotate: false
                        )
                    }
                    return .unavailable
                }
                let envelope = PendingEnvelope(
                    keyId: keyId,
                    nonce: nonce,
                    attestation: attestationData.base64EncodedString(),
                    deviceFamily: deviceFamily,
                    expiresAtMs: nowMs() + Int64(max(expiresInSeconds, 1)) * 1000
                )
                guard savePendingEnvelope(envelope) else {
                    return .unavailable
                }

                let postOutcome = await postMatch(envelope: envelope)
                switch postOutcome {
                case let .matched(clickId, confidence):
                    pendingStorage.remove()
                    keyStorage.remove()
                    return .matched(clickId: clickId, matchConfidence: confidence)
                case .miss:
                    pendingStorage.remove()
                    keyStorage.remove()
                    return .miss
                case .ambiguous:
                    pendingStorage.remove()
                    keyStorage.remove()
                    return .ambiguous
                case .disabled:
                    pendingStorage.remove()
                    keyStorage.remove()
                    return .disabled
                case .rotate:
                    pendingStorage.remove()
                    keyStorage.remove()
                    if allowRotate {
                        return await attemptFreshMatch(
                            deviceFamily: deviceFamily,
                            attestProvider: attestProvider,
                            allowRotate: false
                        )
                    }
                    return .unavailable
                case .unavailable:
                    return .unavailable
                }
            }
        } catch {
            return .unavailable
        }
    }

    private enum NonceOutcome {
        case issued(nonce: String, expiresInSeconds: Int)
        case disabled
        case unavailable
    }

    private func requestNonce(keyId: String) async throws -> NonceOutcome {
        let url = baseURL.appendingPathComponent("api/mobile-attribution/match-nonce")
        let payload = try JSONSerialization.data(withJSONObject: ["keyId": keyId])
        let response = try await transport.postJson(url: url, body: payload, timeoutSeconds: timeoutSeconds)
        guard response.statusCode == 200,
              let json = try? JSONSerialization.jsonObject(with: response.body) as? [String: Any]
        else {
            return .unavailable
        }
        if (json["disabled"] as? Bool) == true {
            return .disabled
        }
        guard let nonce = json["nonce"] as? String, !nonce.isEmpty else {
            return .unavailable
        }
        let expiresIn = (json["expiresInSeconds"] as? Int) ?? 120
        return .issued(nonce: nonce, expiresInSeconds: expiresIn)
    }

    private func postMatch(envelope: PendingEnvelope) async -> InternalMatchOutcome {
        let url = baseURL.appendingPathComponent("api/mobile-attribution/match")
        let payloadDict: [String: Any] = [
            "keyId": envelope.keyId,
            "nonce": envelope.nonce,
            "attestation": envelope.attestation,
            "deviceFamily": envelope.deviceFamily.rawValue,
        ]
        guard let payload = try? JSONSerialization.data(withJSONObject: payloadDict) else {
            return .unavailable
        }
        do {
            let response = try await transport.postJson(url: url, body: payload, timeoutSeconds: timeoutSeconds)
            let json = (try? JSONSerialization.jsonObject(with: response.body)) as? [String: Any]
            if response.statusCode == 401 {
                if (json?["action"] as? String) == "rotate" {
                    return .rotate
                }
                return .unavailable
            }
            guard response.statusCode == 200, let json else {
                return .unavailable
            }
            if (json["disabled"] as? Bool) == true {
                return .disabled
            }
            guard let status = json["status"] as? String else {
                return .unavailable
            }
            switch status {
            case "matched":
                guard let rawClick = json["clickId"] as? String,
                      let clickId = RefermateClickParser.parseClickId(rawClick, allowTest: false)
                else {
                    return .miss
                }
                let confidence = (json["matchConfidence"] as? String)
                    .flatMap(RefermateMatchConfidence.init(rawValue:)) ?? .probabilistic
                return .matched(clickId: clickId, matchConfidence: confidence)
            case "ambiguous":
                return .ambiguous
            case "miss":
                return .miss
            default:
                return .unavailable
            }
        } catch {
            return .unavailable
        }
    }

    private func loadOrGenerateKeyId(attestProvider: RefermateAppAttestProvider) async throws -> String {
        if case let .found(existing) = keyStorage.read(), !existing.isEmpty {
            return existing
        }
        let generated = try await attestProvider.generateKey()
        keyStorage.write(generated)
        return generated
    }

    private func loadValidPendingEnvelope(deviceFamily: RefermateIosDeviceFamily) -> PendingEnvelope? {
        guard case let .found(raw) = pendingStorage.read(),
              let data = raw.data(using: .utf8),
              let decoded = try? JSONDecoder().decode(PendingEnvelope.self, from: data)
        else {
            return nil
        }
        if decoded.deviceFamily != deviceFamily || decoded.expiresAtMs <= nowMs() {
            pendingStorage.remove()
            // Retire the already-attested key alongside the expired envelope so
            // the next attempt generates a fresh key rather than failing attestKey.
            keyStorage.remove()
            return nil
        }
        return decoded
    }

    @discardableResult
    private func savePendingEnvelope(_ envelope: PendingEnvelope) -> Bool {
        guard let data = try? JSONEncoder().encode(envelope),
              let raw = String(data: data, encoding: .utf8)
        else {
            return false
        }
        return pendingStorage.write(raw)
    }
}
