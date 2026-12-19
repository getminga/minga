import SwiftUI
import MingaProtocol

/// One message for a frontend-owned extension runtime (`gui_extension_runtime`, 0xA3). The shared Rust core delivers each one once, in its frame's wire order, as an effect of the frame it published; the registry hands it to the extension's decoder.
public struct FrontendExtensionRuntimeMessage: Sendable, Equatable {
    public let extensionID: String
    public let channel: String
    public let payload: Data

    public init(extensionID: String, channel: String, payload: Data) {
        self.extensionID = extensionID
        self.channel = channel
        self.payload = payload
    }
}

public struct FrontendExtensionViewContext {
    public enum Action: Equatable, Sendable {
        case invoke(extensionID: String, action: String, payload: Data)
    }

    public let theme: ThemeColors
    public let sendAction: ViewActionHandler<Action>?
    public let namespace: Namespace.ID

    public init(theme: ThemeColors, sendAction: ViewActionHandler<Action>?, namespace: Namespace.ID) {
        self.theme = theme
        self.sendAction = sendAction
        self.namespace = namespace
    }
}

@Observable
public final class FrontendExtensionRuntimeRegistry {
    public typealias Decoder = (FrontendExtensionRuntimeMessage) -> Void
    public typealias ViewBuilder = (FrontendExtensionViewContext) -> AnyView

    @ObservationIgnored private var decoders: [String: Decoder] = [:]
    @ObservationIgnored private var viewBuilders: [String: ViewBuilder] = [:]
    public private(set) var activeExtensionIDs: [String] = []

    public init() {}

    public func register(extensionID: String, decoder: @escaping Decoder, view: @escaping ViewBuilder) {
        decoders[extensionID] = decoder
        viewBuilders[extensionID] = view
        if !activeExtensionIDs.contains(extensionID) {
            activeExtensionIDs.append(extensionID)
        }
    }

    public func dispatch(_ message: FrontendExtensionRuntimeMessage) {
        decoders[message.extensionID]?(message)
    }

    public func view(for extensionID: String, context: FrontendExtensionViewContext) -> AnyView? {
        viewBuilders[extensionID]?(context)
    }
}
