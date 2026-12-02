import Foundation
#if canImport(UIKit) && !os(macOS)
import UIKit
#endif

public struct RefermateAttributionSnapshot: Equatable, Sendable {
    public let clickId: String?
    public let captureMethod: RefermateCaptureMethod?
    public let matchConfidence: RefermateMatchConfidence?
    public let iosDeferredChecked: Bool
    public let iosProbabilisticChecked: Bool
    public let playChecked: Bool

    public init(state: StoredAttributionState) {
        self.clickId = state.click
        self.captureMethod = state.captureMethod
        self.matchConfidence = state.matchConfidence
        self.iosDeferredChecked = state.iosDeferredChecked
        self.iosProbabilisticChecked = state.iosProbabilisticChecked
        self.playChecked = state.playChecked
    }
}

public struct RefermateSyncContext: Equatable, Sendable {
    public let clickId: String
    public let platform: String
    public let captureMethod: RefermateCaptureMethod?
    public let matchConfidence: RefermateMatchConfidence?
}

public enum RefermateSyncResult: Equatable, Sendable {
    case acknowledged
    case skipped
    case failed
}

public struct RefermateAttributionConfiguration: Sendable {
    public let allowTest: Bool
    public let allowedClipboardHosts: [String]?
    public let allowBareClipboardToken: Bool
    public let maxFreshInstallAgeMs: Int64
    public let bannerWaitMs: UInt64
    public let captureWaitMs: UInt64

    public init(
        allowTest: Bool = true,
        allowedClipboardHosts: [String]? = nil,
        allowBareClipboardToken: Bool = false,
        maxFreshInstallAgeMs: Int64 = 24 * 60 * 60 * 1000,
        bannerWaitMs: UInt64 = 700,
        captureWaitMs: UInt64 = 5_000
    ) {
        self.allowTest = allowTest
        self.allowedClipboardHosts = allowedClipboardHosts
        self.allowBareClipboardToken = allowBareClipboardToken
        self.maxFreshInstallAgeMs = maxFreshInstallAgeMs
        self.bannerWaitMs = bannerWaitMs
        self.captureWaitMs = captureWaitMs
    }
}

/// Concurrency-safe actor owning attribution capture, Keychain + install-sentinel
/// reconciliation, Tier 1 -> Tier 2 -> Tier 3 precedence, and revision-safe syncing.
public actor RefermateAttributionClient {
    private let config: RefermateAttributionConfiguration
    private let storage: RefermateAttributionStorage
    private let installSentinelStorage: RefermateAttributionStorage?
    private let installTimeProvider: RefermateInstallTimeProvider?
    private let serverMatcher: RefermateIosServerMatcher?
    private let deviceFamilyProvider: @Sendable () async -> RefermateIosDeviceFamily
    private let nowMs: @Sendable () -> Int64
    private let onExternalResolved: (@Sendable (RefermateAttributionSnapshot) -> Void)?

    private var hasReconciledInstall = false
    private var cachedObservedInstallMs: Int64?
    private var captureRevision: UInt64 = 0
    private var pendingServerMatchTask: Task<RefermateIosServerMatchOutcome, Never>?
    private var nextWaiterId: UInt64 = 0
    private var serverMatchWaiters: [UInt64: CheckedContinuation<Void, Never>] = [:]

    public init(
        configuration: RefermateAttributionConfiguration = .init(),
        storage: RefermateAttributionStorage = KeychainAttributionStorage(),
        installSentinelStorage: RefermateAttributionStorage? = UserDefaultsInstallSentinelStorage(),
        installTimeProvider: RefermateInstallTimeProvider? = DocumentDirectoryInstallTimeProvider(),
        serverMatcher: RefermateIosServerMatcher? = nil,
        deviceFamilyProvider: (@Sendable () async -> RefermateIosDeviceFamily)? = nil,
        nowMs: @escaping @Sendable () -> Int64 = { Int64(Date().timeIntervalSince1970 * 1000) },
        onExternalResolved: (@Sendable (RefermateAttributionSnapshot) -> Void)? = nil
    ) {
        self.config = configuration
        self.storage = storage
        self.installSentinelStorage = installSentinelStorage
        self.installTimeProvider = installTimeProvider
        self.serverMatcher = serverMatcher
        self.deviceFamilyProvider = deviceFamilyProvider ?? {
            await Self.defaultDeviceFamilyProvider()
        }
        self.nowMs = nowMs
        self.onExternalResolved = onExternalResolved
    }

    private static func defaultDeviceFamilyProvider() async -> RefermateIosDeviceFamily {
        #if canImport(UIKit) && !os(macOS)
        return await MainActor.run {
            UIDevice.current.userInterfaceIdiom == .pad ? .ipad : .iphone
        }
        #else
        return .iphone
        #endif
    }

    // MARK: - Tier 1: Deterministic Universal Links / Custom Schemes

    @discardableResult
    public func captureUrl(_ url: URL) -> String? {
        captureUrl(url.absoluteString)
    }

    @discardableResult
    public func captureUrl(_ rawUrl: String) -> String? {
        guard let clickId = RefermateClickParser.extractClickFromUrl(rawUrl, allowTest: config.allowTest) else {
            return nil
        }
        guard let current = readReconciledState() else { return nil }
        let updated = StoredAttributionState(
            click: clickId,
            captureMethod: .deepLink,
            matchConfidence: .deterministic,
            installTimeMs: current.installTimeMs,
            iosDeferredChecked: true,
            iosProbabilisticChecked: true,
            playChecked: current.playChecked
        )
        guard writeState(updated) else { return nil }
        captureRevision &+= 1
        onExternalResolved?(RefermateAttributionSnapshot(state: updated))
        return clickId
    }

    // MARK: - Tier 2: Short-Window First-Party Server Match (Probabilistic)

    @discardableResult
    public func captureIosServerMatch() async -> RefermateIosServerMatchOutcome {
        if let existing = pendingServerMatchTask {
            return await existing.value
        }
        guard let serverMatcher else {
            return .unavailable
        }
        guard let initialState = readReconciledState() else {
            return .unavailable
        }
        if initialState.click != nil || initialState.iosProbabilisticChecked {
            return .miss
        }
        guard hasPositiveFreshInstallEvidence(state: initialState) else {
            markProbabilisticChecked(current: initialState)
            return .miss
        }

        // Register task BEFORE first suspension point so concurrent callers coalesce.
        let task = Task<RefermateIosServerMatchOutcome, Never> {
            let family = await self.deviceFamilyProvider()
            return await serverMatcher.match(deviceFamily: family)
        }
        pendingServerMatchTask = task
        let outcome = await task.value

        // Re-read state AFTER suspension so a concurrent Tier 1 Universal Link
        // or Tier 3 Paste capture is never clobbered by Swift actor reentrancy!
        defer {
            pendingServerMatchTask = nil
            resumeAllServerMatchWaiters()
        }
        guard let latestState = readReconciledState() else {
            return outcome
        }

        switch outcome {
        case let .matched(clickId, confidence):
            // Never downgrade an existing deterministic click!
            if latestState.click != nil && latestState.matchConfidence == .deterministic {
                return outcome
            }
            let updated = StoredAttributionState(
                click: clickId,
                captureMethod: .iosServerMatch,
                matchConfidence: confidence,
                installTimeMs: latestState.installTimeMs,
                iosDeferredChecked: true,
                iosProbabilisticChecked: true,
                playChecked: latestState.playChecked
            )
            if writeState(updated) {
                captureRevision &+= 1
                onExternalResolved?(RefermateAttributionSnapshot(state: updated))
            }
            return outcome

        case .miss, .ambiguous, .disabled:
            markProbabilisticChecked(current: latestState)
            return outcome

        case .unavailable:
            // Transient network/attestation error: leave `iosProbabilisticChecked = false`
            // so next launch (within freshness window) or Paste fallback can still succeed.
            return .unavailable
        }
    }

    // MARK: - Tier 3: Native UIPasteControl Deferred Fallback (Deterministic)

    @discardableResult
    public func captureIosDeferredClipboardPayload(_ rawText: String?) -> String? {
        guard let current = readReconciledState() else { return nil }
        let clickId = RefermateClickParser.parseIosDeferredClickPayload(
            rawText,
            allowedHosts: config.allowedClipboardHosts,
            allowBareToken: config.allowBareClipboardToken,
            allowTest: config.allowTest
        )
        if let clickId {
            // Deterministic Paste upgrades over nil OR an earlier probabilistic match.
            let updated = StoredAttributionState(
                click: clickId,
                captureMethod: .iosPasteControl,
                matchConfidence: .deterministic,
                installTimeMs: current.installTimeMs,
                iosDeferredChecked: true,
                iosProbabilisticChecked: true,
                playChecked: current.playChecked
            )
            guard writeState(updated) else { return nil }
            captureRevision &+= 1
            onExternalResolved?(RefermateAttributionSnapshot(state: updated))
            return clickId
        }
        // User explicitly tapped Paste and clipboard did not contain a valid link:
        // mark deferred paste checked while preserving any existing click and installTimeMs.
        let updated = StoredAttributionState(
            click: current.click,
            captureMethod: current.captureMethod,
            matchConfidence: current.matchConfidence,
            installTimeMs: current.installTimeMs,
            iosDeferredChecked: true,
            iosProbabilisticChecked: current.iosProbabilisticChecked,
            playChecked: current.playChecked
        )
        writeState(updated)
        return nil
    }

    public func markIosDeferredChecked() {
        guard let current = readReconciledState() else { return }
        guard !current.iosDeferredChecked else { return }
        let updated = StoredAttributionState(
            click: current.click,
            captureMethod: current.captureMethod,
            matchConfidence: current.matchConfidence,
            installTimeMs: current.installTimeMs,
            iosDeferredChecked: true,
            iosProbabilisticChecked: current.iosProbabilisticChecked,
            playChecked: current.playChecked
        )
        writeState(updated)
    }

    /// Waits at most `bannerWaitMs` (default 700ms) for an in-flight Tier 2
    /// server match before reporting whether the UIPasteControl fallback banner
    /// should be shown.
    public func shouldOfferIosDeferredPaste() async -> Bool {
        await waitForPendingServerMatch(timeoutMs: config.bannerWaitMs)
        guard let state = readReconciledState() else { return false }
        if state.click != nil || state.iosDeferredChecked {
            return false
        }
        return hasPositiveFreshInstallEvidence(state: state)
    }

    // MARK: - Reading & Revision-Safe Syncing

    public func getAttributionState() async -> RefermateAttributionSnapshot {
        await waitForPendingServerMatch(timeoutMs: config.captureWaitMs)
        return RefermateAttributionSnapshot(state: readReconciledState() ?? .empty)
    }

    public func getClickId() async -> String? {
        await getAttributionState().clickId
    }

    /// Syncs the stored click ID to the brand's backend. Clears the stored click
    /// ONLY if `captureRevision` has not advanced while `handler` was in flight
    /// (preventing a stale probabilistic ack from wiping a newer deterministic click).
    public func syncClickId(
        _ handler: @Sendable (RefermateSyncContext) async throws -> Bool
    ) async -> RefermateSyncResult {
        await waitForPendingServerMatch(timeoutMs: config.captureWaitMs)
        guard let state = readReconciledState(), let clickId = state.click else {
            return .skipped
        }
        let revisionAtStart = captureRevision
        let context = RefermateSyncContext(
            clickId: clickId,
            platform: "ios",
            captureMethod: state.captureMethod,
            matchConfidence: state.matchConfidence
        )
        let accepted: Bool
        do {
            accepted = try await handler(context)
        } catch {
            return .failed
        }
        guard accepted else { return .failed }

        // Only clear if no newer capture occurred while the network sync was in flight.
        if captureRevision == revisionAtStart, let latest = readReconciledState(), latest.click == clickId {
            let cleared = StoredAttributionState(
                click: nil,
                captureMethod: nil,
                matchConfidence: nil,
                installTimeMs: latest.installTimeMs,
                iosDeferredChecked: latest.iosDeferredChecked,
                iosProbabilisticChecked: latest.iosProbabilisticChecked,
                playChecked: latest.playChecked
            )
            writeState(cleared)
        }
        return .acknowledged
    }

    // MARK: - Internal state & reconciliation

    private func resumeWaiter(id: UInt64) {
        if let continuation = serverMatchWaiters.removeValue(forKey: id) {
            continuation.resume()
        }
    }

    private func resumeAllServerMatchWaiters() {
        let continuations = serverMatchWaiters.values
        serverMatchWaiters.removeAll()
        for continuation in continuations {
            continuation.resume()
        }
    }

    /// True deadline-bounded wait: resumes immediately when either the in-flight
    /// server match finishes committing its state OR `timeoutMs` elapses (without
    /// blocking on the independent network `Task`).
    private func waitForPendingServerMatch(timeoutMs: UInt64) async {
        guard pendingServerMatchTask != nil else { return }
        if timeoutMs == 0 { return }
        nextWaiterId &+= 1
        let waiterId = nextWaiterId
        let timeoutTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: timeoutMs * 1_000_000)
            await self?.resumeWaiter(id: waiterId)
        }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            if pendingServerMatchTask == nil {
                continuation.resume()
            } else {
                serverMatchWaiters[waiterId] = continuation
            }
        }
        timeoutTask.cancel()
    }

    private func markProbabilisticChecked(current: StoredAttributionState) {
        guard !current.iosProbabilisticChecked else { return }
        let updated = StoredAttributionState(
            click: current.click,
            captureMethod: current.captureMethod,
            matchConfidence: current.matchConfidence,
            installTimeMs: current.installTimeMs,
            iosDeferredChecked: current.iosDeferredChecked,
            iosProbabilisticChecked: true,
            playChecked: current.playChecked
        )
        writeState(updated)
    }

    private func hasPositiveFreshInstallEvidence(state: StoredAttributionState) -> Bool {
        let candidateMs = state.installTimeMs ?? installTimeProvider?.currentInstallTimeMs()
        guard let installMs = candidateMs, installMs > 0 else { return false }
        let currentNow = nowMs()
        let ageMs = currentNow - installMs
        // Reject negative/future timestamps and expired installs.
        if ageMs < 0 { return false }
        return ageMs <= config.maxFreshInstallAgeMs
    }

    private func readReconciledState() -> StoredAttributionState? {
        let primaryRead = storage.read()
        let rawState: String?
        switch primaryRead {
        case let .found(value):
            rawState = value
        case .notFound:
            rawState = nil
        case .unavailable:
            // Keychain locked/unavailable: never overwrite or assume empty!
            return nil
        }

        var state = StoredAttributionState.decode(from: rawState, allowTest: config.allowTest)

        if !hasReconciledInstall {
            let observedInstallMs = installTimeProvider?.currentInstallTimeMs()
            cachedObservedInstallMs = observedInstallMs
            var needsSentinelWrite = false
            let sentinelMissing: Bool
            if let installSentinelStorage {
                switch installSentinelStorage.read() {
                case .notFound:
                    sentinelMissing = (rawState != nil)
                    needsSentinelWrite = true
                case .found:
                    sentinelMissing = false
                case .unavailable:
                    return nil
                }
            } else {
                sentinelMissing = false
            }

            let installTimestampChanged: Bool
            let installTimestampMatches: Bool
            if let observedInstallMs, let storedMs = state.installTimeMs {
                installTimestampChanged = abs(observedInstallMs - storedMs) > 1_000
                installTimestampMatches = !installTimestampChanged
            } else {
                installTimestampChanged = false
                installTimestampMatches = false
            }

            // Protect in-place upgraders introducing the sentinel: if install timestamp
            // proves the same install or is older than the fresh-install window, do not wipe.
            let observedIsOlderUpgrader: Bool
            if state.installTimeMs == nil, let observedInstallMs {
                observedIsOlderUpgrader = (nowMs() - observedInstallMs) > config.maxFreshInstallAgeMs
            } else {
                observedIsOlderUpgrader = false
            }
            let sentinelReinstalled = sentinelMissing && !installTimestampMatches && !observedIsOlderUpgrader

            if sentinelReinstalled || installTimestampChanged {
                let resetState = StoredAttributionState(
                    click: nil,
                    captureMethod: nil,
                    matchConfidence: nil,
                    installTimeMs: observedInstallMs ?? nowMs(),
                    iosDeferredChecked: false,
                    iosProbabilisticChecked: false,
                    playChecked: false
                )
                // Persist reset BEFORE writing the install sentinel or setting
                // `hasReconciledInstall` so a failed reset retries on next read.
                guard writeState(resetState) else { return nil }
                if needsSentinelWrite {
                    guard installSentinelStorage?.write("1") == true else { return nil }
                }
                state = resetState
                hasReconciledInstall = true
            } else {
                if state.installTimeMs == nil, let observedInstallMs {
                    state.installTimeMs = observedInstallMs
                    if rawState != nil {
                        guard writeState(state) else { return nil }
                    }
                }
                if needsSentinelWrite {
                    guard installSentinelStorage?.write("1") == true else { return nil }
                }
                hasReconciledInstall = true
            }
        } else if state.installTimeMs == nil, let observed = cachedObservedInstallMs {
            state.installTimeMs = observed
        }

        return state
    }

    @discardableResult
    private func writeState(_ state: StoredAttributionState) -> Bool {
        storage.write(state.encode())
    }
}
