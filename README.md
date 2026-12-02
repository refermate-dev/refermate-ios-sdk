# Refermate iOS Attribution SDK (Swift Package Manager)

Zero-dependency Swift 5.9+ / Swift 6 strict-concurrency SDK for native iOS apps (iOS 16+).

## Features

- **Tier 1 (Deterministic):** Universal Links and custom-scheme deep links (`captureUrl(_:)`).
- **Tier 2 (Optional First-Party Server Match):** Short-window attested `/api/mobile-attribution/match` with isolated App Attest key slot, persisted pending-envelope retry, and `401 rotate` handling (`HttpIosServerMatcher`).
- **Tier 3 (Deferred `UIPasteControl` Fallback):** Zero-prompt iOS 16+ SwiftUI/UIKit `RefermatePasteControlView` and `RefermateDeferredInviteBanner`.
- **Privacy Manifest Included:** Bundles `PrivacyInfo.xcprivacy` (`NSPrivacyTracking: false`, UserDefaults `CA92.1`, File Timestamp `C617.1`).
- **Concurrency & Keychain Safe:** `actor RefermateAttributionClient` with reentrancy protection, reinstall reconciliation, and revision-safe `syncClickId(_:)`.

## Installation (Swift Package Manager)

### Xcode

1. Open **File → Add Package Dependencies…**
2. Enter:
   ```text
   https://github.com/refermate-dev/refermate-ios-sdk
   ```
3. Choose **Up to Next Minor Version** from `0.3.0` and add `RefermateAttribution` to your app target.

### `Package.swift`

```swift
dependencies: [
    .package(url: "https://github.com/refermate-dev/refermate-ios-sdk.git", from: "0.3.0")
]
```

## Quick Start

```swift
import RefermateAttribution

let refermate = RefermateAttributionClient(
    configuration: RefermateAttributionConfiguration(
        allowedClipboardHosts: ["yourbrand.com"]
    )
)

// 1. In App / SceneDelegate / SwiftUI `.onOpenURL`:
Task {
    await refermate.captureUrl(incomingURL)
}

// 2. Sync to your backend and forward `matchConfidence` to Refermate's `/events` API:
Task {
    _ = await refermate.syncClickId { context in
        try await YourAPI.confirmInstall(
            clickId: context.clickId,
            platform: context.platform,
            matchConfidence: context.matchConfidence?.rawValue ?? "deterministic"
        )
    }
}
```

## Verification

```bash
swift test
```
