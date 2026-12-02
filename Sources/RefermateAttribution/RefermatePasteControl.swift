#if canImport(UIKit) && canImport(SwiftUI) && !os(macOS)
import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// Retained `@MainActor` paste target for `UIPasteControl`. Extracts strings on
/// the `NSItemProvider` `@Sendable` callback before hopping back to `@MainActor`.
@MainActor
public final class RefermatePasteTarget: NSObject, UIPasteConfigurationSupporting {
    public var pasteConfiguration: UIPasteConfiguration?
    var onPastedText: @MainActor (String?) -> Void

    public init(onPastedText: @escaping @MainActor (String?) -> Void) {
        self.onPastedText = onPastedText
        super.init()
        self.pasteConfiguration = UIPasteConfiguration(acceptableTypeIdentifiers: [
            UTType.url.identifier,
            UTType.utf8PlainText.identifier,
            UTType.plainText.identifier,
        ])
    }

    public func canPaste(_ itemProviders: [NSItemProvider]) -> Bool {
        !itemProviders.isEmpty
    }

    public func paste(itemProviders: [NSItemProvider]) {
        guard let provider = itemProviders.first else {
            onPastedText(nil)
            return
        }
        let typeId: String
        if provider.hasItemConformingToTypeIdentifier(UTType.url.identifier) {
            typeId = UTType.url.identifier
        } else if provider.hasItemConformingToTypeIdentifier(UTType.utf8PlainText.identifier) {
            typeId = UTType.utf8PlainText.identifier
        } else if provider.hasItemConformingToTypeIdentifier(UTType.plainText.identifier) {
            typeId = UTType.plainText.identifier
        } else {
            onPastedText(nil)
            return
        }

        provider.loadItem(forTypeIdentifier: typeId, options: nil) { [weak self] item, _ in
            let extracted: String?
            if let url = item as? URL {
                extracted = url.absoluteString
            } else if let str = item as? String {
                extracted = str
            } else if let data = item as? Data {
                extracted =
                    URL(dataRepresentation: data, relativeTo: nil)?.absoluteString ??
                    String(data: data, encoding: .utf8)
            } else {
                extracted = nil
            }
            Task { @MainActor [weak self] in
                self?.onPastedText(extracted)
            }
        }
    }
}

/// SwiftUI wrapper around native iOS 16+ `UIPasteControl` (zero iOS paste permission banner).
@available(iOS 16.0, *)
@MainActor
public struct RefermatePasteControlView: UIViewRepresentable {
    public let displayMode: UIPasteControl.DisplayMode
    public let cornerStyle: UIButton.Configuration.CornerStyle
    public let baseBackgroundColor: UIColor?
    public let baseForegroundColor: UIColor?
    public let onPastedText: @MainActor (String?) -> Void

    public init(
        displayMode: UIPasteControl.DisplayMode = .iconAndLabel,
        cornerStyle: UIButton.Configuration.CornerStyle = .capsule,
        baseBackgroundColor: UIColor? = nil,
        baseForegroundColor: UIColor? = nil,
        onPastedText: @escaping @MainActor (String?) -> Void
    ) {
        self.displayMode = displayMode
        self.cornerStyle = cornerStyle
        self.baseBackgroundColor = baseBackgroundColor
        self.baseForegroundColor = baseForegroundColor
        self.onPastedText = onPastedText
    }

    public final class Coordinator {
        let target: RefermatePasteTarget

        @MainActor
        init(onPastedText: @escaping @MainActor (String?) -> Void) {
            self.target = RefermatePasteTarget(onPastedText: onPastedText)
        }
    }

    public func makeCoordinator() -> Coordinator {
        Coordinator(onPastedText: onPastedText)
    }

    public func makeUIView(context: Context) -> UIPasteControl {
        let config = UIPasteControl.Configuration()
        config.displayMode = displayMode
        config.cornerStyle = cornerStyle
        config.baseBackgroundColor = baseBackgroundColor
        config.baseForegroundColor = baseForegroundColor
        let control = UIPasteControl(configuration: config)
        control.target = context.coordinator.target
        return control
    }

    public func updateUIView(_ uiView: UIPasteControl, context: Context) {
        context.coordinator.target.onPastedText = onPastedText
        uiView.target = context.coordinator.target
    }
}

@available(iOS 16.0, *)
@MainActor
public final class RefermateDeferredInviteBannerModel: ObservableObject {
    @Published public private(set) var isVisible = false
    @Published public private(set) var appliedClickId: String?

    private let client: RefermateAttributionClient

    public init(client: RefermateAttributionClient) {
        self.client = client
    }

    public func refreshEligibility() async {
        let eligible = await client.shouldOfferIosDeferredPaste()
        if !eligible {
            isVisible = false
            return
        }
        isVisible = true
    }

    public func handlePastedText(_ rawText: String?) async {
        let clickId = await client.captureIosDeferredClipboardPayload(rawText)
        if let clickId {
            appliedClickId = clickId
        }
        isVisible = false
    }

    public func dismiss() async {
        await client.markIosDeferredChecked()
        isVisible = false
    }
}

@available(iOS 16.0, *)
@MainActor
public struct RefermateDeferredInviteBanner: View {
    @ObservedObject private var model: RefermateDeferredInviteBannerModel
    private let title: String
    private let subtitle: String

    public init(
        model: RefermateDeferredInviteBannerModel,
        title: String = "Have an invite link?",
        subtitle: String = "Tap Paste to apply your invite before continuing."
    ) {
        self.model = model
        self.title = title
        self.subtitle = subtitle
    }

    public var body: some View {
        if model.isVisible {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(.subheadline.weight(.semibold))
                    Text(subtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 8)
                RefermatePasteControlView { text in
                    Task {
                        await model.handlePastedText(text)
                    }
                }
                .fixedSize()
                Button {
                    Task {
                        await model.dismiss()
                    }
                } label: {
                    Image(systemName: "xmark")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Dismiss invite banner")
            }
            .padding(12)
            .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        }
    }
}
#endif
