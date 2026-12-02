import Foundation
import XCTest
@testable import RefermateAttribution

final class RefermateAttributionTests: XCTestCase {

    // MARK: - Frozen Cross-Language Contract Vectors

    private struct ContractVectors: Decodable {
        struct ClickIdCase: Decodable {
            let input: String
            let allowTest: Bool
            let expected: String?
        }

        struct PlayReferrerCase: Decodable {
            let input: String
            let allowTest: Bool
            let expected: String?
        }

        struct UrlCase: Decodable {
            let input: String
            let allowTest: Bool
            let expected: String?
        }

        struct ClipboardCase: Decodable {
            let input: String
            let allowedHosts: [String]?
            let allowBareToken: Bool
            let allowTest: Bool
            let expected: String?
        }

        struct StateMigrationCase: Decodable {
            struct ExpectedState: Decodable {
                let click: String?
                let captureMethod: String?
                let matchConfidence: String?
                let iosDeferredChecked: Bool
                let iosProbabilisticChecked: Bool
                let playChecked: Bool
            }

            let name: String
            let raw: String?
            let expected: ExpectedState
        }

        struct ServerEventIdCase: Decodable {
            let event: String
            let clickId: String?
            let customerId: String?
            let test: Bool
            let expected: String
        }

        struct ServerMatchProtocol: Decodable {
            let appScope: String
            let deviceFamily: String
            let keyId: String
            let nonce: String
            let expectedChallengeString: String
            let expectedClientDataHashHex: String
        }

        let version: String
        let clickIdParsing: [ClickIdCase]
        let playInstallReferrer: [PlayReferrerCase]
        let urlExtraction: [UrlCase]
        let iosDeferredClipboardPayload: [ClipboardCase]
        let storedStateMigration: [StateMigrationCase]
        let serverEventIdDeterminism: [ServerEventIdCase]
        let serverMatchProtocol: ServerMatchProtocol
    }

    private func loadContractVectors() throws -> ContractVectors {
        guard let url = Bundle.module.url(forResource: "contract-vectors", withExtension: "json") else {
            XCTFail("Missing bundled Resources/contract-vectors.json")
            throw NSError(domain: "RefermateAttributionTests", code: 1)
        }
        let data = try Data(contentsOf: url)
        return try JSONDecoder().decode(ContractVectors.self, from: data)
    }

    func testContractVectorsClickIdParsing() throws {
        let vectors = try loadContractVectors()
        for c in vectors.clickIdParsing {
            XCTAssertEqual(
                RefermateClickParser.parseClickId(c.input, allowTest: c.allowTest),
                c.expected,
                "clickIdParsing failed for input: \(c.input.debugDescription)"
            )
        }
    }

    func testContractVectorsPlayInstallReferrer() throws {
        let vectors = try loadContractVectors()
        for c in vectors.playInstallReferrer {
            XCTAssertEqual(
                RefermateClickParser.parsePlayInstallReferrerClick(c.input, allowTest: c.allowTest),
                c.expected,
                "playInstallReferrer failed for input: \(c.input.debugDescription)"
            )
        }
    }

    func testContractVectorsUrlExtraction() throws {
        let vectors = try loadContractVectors()
        for c in vectors.urlExtraction {
            XCTAssertEqual(
                RefermateClickParser.extractClickFromUrl(c.input, allowTest: c.allowTest),
                c.expected,
                "urlExtraction failed for input: \(c.input.debugDescription)"
            )
        }
    }

    func testContractVectorsIosDeferredClipboardPayload() throws {
        let vectors = try loadContractVectors()
        for c in vectors.iosDeferredClipboardPayload {
            XCTAssertEqual(
                RefermateClickParser.parseIosDeferredClickPayload(
                    c.input,
                    allowedHosts: c.allowedHosts,
                    allowBareToken: c.allowBareToken,
                    allowTest: c.allowTest
                ),
                c.expected,
                "iosDeferredClipboardPayload failed for input: \(c.input.debugDescription)"
            )
        }
    }

    func testContractVectorsStoredStateMigration() throws {
        let vectors = try loadContractVectors()
        for c in vectors.storedStateMigration {
            let decoded = StoredAttributionState.decode(from: c.raw)
            XCTAssertEqual(decoded.click, c.expected.click, "[\(c.name)] click")
            XCTAssertEqual(decoded.captureMethod?.rawValue, c.expected.captureMethod, "[\(c.name)] captureMethod")
            XCTAssertEqual(decoded.matchConfidence?.rawValue, c.expected.matchConfidence, "[\(c.name)] matchConfidence")
            XCTAssertEqual(decoded.iosDeferredChecked, c.expected.iosDeferredChecked, "[\(c.name)] iosDeferredChecked")
            XCTAssertEqual(decoded.iosProbabilisticChecked, c.expected.iosProbabilisticChecked, "[\(c.name)] iosProbabilisticChecked")
            XCTAssertEqual(decoded.playChecked, c.expected.playChecked, "[\(c.name)] playChecked")
        }
    }

    func testContractVectorsServerEventIdDeterminism() throws {
        let vectors = try loadContractVectors()
        for c in vectors.serverEventIdDeterminism {
            XCTAssertEqual(
                RefermateClickParser.partnerAppEventId(
                    event: c.event,
                    clickId: c.clickId,
                    customerId: c.customerId,
                    test: c.test
                ),
                c.expected
            )
        }
    }

    func testContractVectorsServerMatchProtocol() throws {
        let vectors = try loadContractVectors()
        let p = vectors.serverMatchProtocol
        let family = try XCTUnwrap(RefermateIosDeviceFamily(rawValue: p.deviceFamily))
        let challenge = RefermateIosMatchChallenge.challengeString(
            appScope: p.appScope,
            deviceFamily: family,
            keyId: p.keyId,
            nonce: p.nonce
        )
        XCTAssertEqual(challenge, p.expectedChallengeString)
        let digest = RefermateIosMatchChallenge.clientDataHash(
            appScope: p.appScope,
            deviceFamily: family,
            keyId: p.keyId,
            nonce: p.nonce
        )
        let hex = digest.map { String(format: "%02x", $0) }.joined()
        XCTAssertEqual(hex, p.expectedClientDataHashHex)
    }

    // MARK: - Privacy Manifest Presence

    func testPrivacyManifestBundledWithRequiredApiReasons() throws {
        guard let manifestUrl = RefermateAttributionConstants.resourceBundle.url(
            forResource: "PrivacyInfo",
            withExtension: "xcprivacy"
        ) else {
            XCTFail("PrivacyInfo.xcprivacy not found in RefermateAttribution resource bundle")
            return
        }
        let data = try Data(contentsOf: manifestUrl)
        let plist = try XCTUnwrap(PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
        XCTAssertEqual(plist["NSPrivacyTracking"] as? Bool, false)
        let apis = try XCTUnwrap(plist["NSPrivacyAccessedAPITypes"] as? [[String: Any]])
        let reasonsByType = Dictionary(uniqueKeysWithValues: apis.compactMap { entry -> (String, [String])? in
            guard let type = entry["NSPrivacyAccessedAPIType"] as? String,
                  let reasons = entry["NSPrivacyAccessedAPITypeReasons"] as? [String]
            else { return nil }
            return (type, reasons)
        })
        XCTAssertEqual(reasonsByType["NSPrivacyAccessedAPICategoryUserDefaults"], ["CA92.1"])
        XCTAssertEqual(reasonsByType["NSPrivacyAccessedAPICategoryFileTimestamp"], ["C617.1"])
    }

    // MARK: - Actor Reentrancy, Precedence, Reinstall & Revision-Safe Sync

    private struct FixedInstallTimeProvider: RefermateInstallTimeProvider {
        let ms: Int64?
        func currentInstallTimeMs() -> Int64? { ms }
    }

    private final class StubServerMatcher: RefermateIosServerMatcher, @unchecked Sendable {
        let delayNs: UInt64
        let outcome: RefermateIosServerMatchOutcome
        private let lock = NSLock()
        private(set) var callCount = 0

        init(delayNs: UInt64 = 0, outcome: RefermateIosServerMatchOutcome) {
            self.delayNs = delayNs
            self.outcome = outcome
        }

        func match(deviceFamily: RefermateIosDeviceFamily) async -> RefermateIosServerMatchOutcome {
            lock.withLock { callCount += 1 }
            if delayNs > 0 {
                try? await Task.sleep(nanoseconds: delayNs)
            }
            return outcome
        }
    }

    func testDeterministicUniversalLinkWinsOverInFlightProbabilisticServerMatch() async {
        let now: Int64 = 1_750_000_000_000
        let storage = InMemoryAttributionStorage()
        let sentinel = InMemoryAttributionStorage()
        let matcher = StubServerMatcher(
            delayNs: 80_000_000,
            outcome: .matched(clickId: "aaaaaaaaaaaaaaaa", matchConfidence: .probabilistic)
        )
        let client = RefermateAttributionClient(
            storage: storage,
            installSentinelStorage: sentinel,
            installTimeProvider: FixedInstallTimeProvider(ms: now - 60_000),
            serverMatcher: matcher,
            deviceFamilyProvider: { .iphone },
            nowMs: { now }
        )

        let matchTask = Task {
            await client.captureIosServerMatch()
        }
        try? await Task.sleep(nanoseconds: 15_000_000)
        // Universal Link arrives while Tier 2 server match is still in flight!
        let captured = await client.captureUrl("https://refermate.com/mobile-app?rm_click=bbbbbbbbbbbbbbbb")
        XCTAssertEqual(captured, "bbbbbbbbbbbbbbbb")

        _ = await matchTask.value

        let snapshot = await client.getAttributionState()
        XCTAssertEqual(snapshot.clickId, "bbbbbbbbbbbbbbbb")
        XCTAssertEqual(snapshot.captureMethod, .deepLink)
        XCTAssertEqual(snapshot.matchConfidence, .deterministic)
    }

    func testReinstallResetsBothDeferredAndProbabilisticFlags() async {
        let now: Int64 = 1_750_000_000_000
        let survivingKeychain = InMemoryAttributionStorage(
            initial: StoredAttributionState(
                click: "0123456789abcdef",
                captureMethod: .iosServerMatch,
                matchConfidence: .probabilistic,
                installTimeMs: now - 500_000,
                iosDeferredChecked: true,
                iosProbabilisticChecked: true,
                playChecked: false
            ).encode()
        )
        // Empty sentinel simulates UserDefaults wiped on uninstall.
        let wipedSentinel = InMemoryAttributionStorage()
        let client = RefermateAttributionClient(
            storage: survivingKeychain,
            installSentinelStorage: wipedSentinel,
            installTimeProvider: FixedInstallTimeProvider(ms: now - 5_000),
            nowMs: { now }
        )

        let snapshot = await client.getAttributionState()
        XCTAssertNil(snapshot.clickId)
        XCTAssertFalse(snapshot.iosDeferredChecked)
        XCTAssertFalse(snapshot.iosProbabilisticChecked)
        let shouldOffer = await client.shouldOfferIosDeferredPaste()
        XCTAssertTrue(shouldOffer)
    }

    func testRevisionSafeSyncDoesNotClearNewerDeterministicClick() async {
        let now: Int64 = 1_750_000_000_000
        let storage = InMemoryAttributionStorage(
            initial: StoredAttributionState(
                click: "0123456789abcdef",
                captureMethod: .iosServerMatch,
                matchConfidence: .probabilistic,
                installTimeMs: now - 10_000,
                iosDeferredChecked: true,
                iosProbabilisticChecked: true,
                playChecked: false
            ).encode()
        )
        let sentinel = InMemoryAttributionStorage(initial: "1")
        let client = RefermateAttributionClient(
            storage: storage,
            installSentinelStorage: sentinel,
            installTimeProvider: FixedInstallTimeProvider(ms: now - 10_000),
            nowMs: { now }
        )

        let syncResult = await client.syncClickId { context in
            XCTAssertEqual(context.clickId, "0123456789abcdef")
            XCTAssertEqual(context.matchConfidence, .probabilistic)
            // While sync is in flight, a deterministic Paste upgrades the same click!
            _ = await client.captureIosDeferredClipboardPayload(
                "https://refermate.com/mobile-app?rm_click=0123456789abcdef"
            )
            return true
        }
        XCTAssertEqual(syncResult, .acknowledged)

        let snapshot = await client.getAttributionState()
        XCTAssertEqual(snapshot.clickId, "0123456789abcdef")
        XCTAssertEqual(snapshot.matchConfidence, .deterministic)
        XCTAssertEqual(snapshot.captureMethod, .iosPasteControl)
    }

    func testUnavailableKeychainDoesNotOverwriteState() async {
        let now: Int64 = 1_750_000_000_000
        let lockedKeychain = InMemoryAttributionStorage(initial: "0123456789abcdef")
        lockedKeychain.unavailable = true
        let client = RefermateAttributionClient(
            storage: lockedKeychain,
            installSentinelStorage: InMemoryAttributionStorage(initial: "1"),
            installTimeProvider: FixedInstallTimeProvider(ms: now - 5_000),
            nowMs: { now }
        )

        let offer = await client.shouldOfferIosDeferredPaste()
        XCTAssertFalse(offer)

        // Unlock keychain: original state is untouched!
        lockedKeychain.unavailable = false
        let click = await client.getClickId()
        XCTAssertEqual(click, "0123456789abcdef")
    }

    // MARK: - HTTP ServerMatcher Protocol, Retry & 401 Rotate

    private final class MockAttestProvider: RefermateAppAttestProvider, @unchecked Sendable {
        let isSupported = true
        private let lock = NSLock()
        private var keySeq = 0
        private(set) var attestCalls = 0

        func generateKey() async throws -> String {
            lock.withLock {
                keySeq += 1
                return "key-\(keySeq)"
            }
        }

        func attestKey(keyId: String, clientDataHash: Data) async throws -> Data {
            lock.withLock {
                attestCalls += 1
            }
            return Data("attest-\(keyId)-\(clientDataHash.count)".utf8)
        }
    }

    private final class ScriptedTransport: RefermateHttpTransport, @unchecked Sendable {
        private let lock = NSLock()
        private var queue: [Result<RefermateHttpResponse, Error>]
        private(set) var requests: [URL] = []

        init(_ responses: [Result<RefermateHttpResponse, Error>]) {
            self.queue = responses
        }

        func postJson(url: URL, body: Data, timeoutSeconds: TimeInterval) async throws -> RefermateHttpResponse {
            let next = lock.withLock {
                requests.append(url)
                return queue.removeFirst()
            }
            return try next.get()
        }
    }

    func testHttpServerMatcherReplaysPendingEnvelopeWithoutReAttesting() async {
        let attest = MockAttestProvider()
        let keyStore = InMemoryAttributionStorage()
        let pendingStore = InMemoryAttributionStorage()
        let transport = ScriptedTransport([
            // Call 1: nonce succeeds, /match drops network
            .success(RefermateHttpResponse(statusCode: 200, body: Data("{\"nonce\":\"nonce-abc\",\"expiresInSeconds\":120}".utf8))),
            .failure(URLError(.networkConnectionLost)),
            // Call 2: replays persisted pending envelope directly to /match
            .success(RefermateHttpResponse(statusCode: 200, body: Data("{\"status\":\"matched\",\"clickId\":\"0123456789abcdef\",\"matchConfidence\":\"probabilistic\"}".utf8))),
        ])

        let matcher = HttpIosServerMatcher(
            baseURL: URL(string: "https://refermate.com")!,
            transport: transport,
            attestProvider: attest,
            keyStorage: keyStore,
            pendingStorage: pendingStore,
            nowMs: { 1_750_000_000_000 }
        )

        let first = await matcher.match(deviceFamily: .iphone)
        XCTAssertEqual(first, .unavailable)
        XCTAssertEqual(attest.attestCalls, 1)

        let second = await matcher.match(deviceFamily: .iphone)
        XCTAssertEqual(second, .matched(clickId: "0123456789abcdef", matchConfidence: .probabilistic))
        // Crucially, Apple's one-time `attestKey` was NOT called a second time!
        XCTAssertEqual(attest.attestCalls, 1)
    }

    func testHttpServerMatcherRotatesOnceOn401AndHandlesKillSwitch() async {
        let attest = MockAttestProvider()
        let keyStore = InMemoryAttributionStorage(initial: "stale-key")
        let pendingStore = InMemoryAttributionStorage()
        let transport = ScriptedTransport([
            .success(RefermateHttpResponse(statusCode: 200, body: Data("{\"nonce\":\"nonce-1\",\"expiresInSeconds\":120}".utf8))),
            .success(RefermateHttpResponse(statusCode: 401, body: Data("{\"action\":\"rotate\",\"error\":\"invalid_attestation\"}".utf8))),
            // Rotated fresh attempt hits kill switch:
            .success(RefermateHttpResponse(statusCode: 200, body: Data("{\"disabled\":true}".utf8))),
        ])

        let matcher = HttpIosServerMatcher(
            baseURL: URL(string: "https://refermate.com")!,
            transport: transport,
            attestProvider: attest,
            keyStorage: keyStore,
            pendingStorage: pendingStore,
            nowMs: { 1_750_000_000_000 }
        )

        let outcome = await matcher.match(deviceFamily: .ipad)
        XCTAssertEqual(outcome, .disabled)
        XCTAssertEqual(attest.attestCalls, 1)
        if case let .found(rotatedKey) = keyStore.read() {
            XCTAssertEqual(rotatedKey, "key-1")
        } else {
            XCTFail("Expected rotated key in storage")
        }
    }
}
