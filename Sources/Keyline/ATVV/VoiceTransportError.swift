import Foundation

/// Negotiation errors in the Keyline voice transport.
enum VoiceTransportError: LocalizedError {
    case capabilitiesRequired
    case unsupportedCodecs
    case invalidFrameSize

    var errorDescription: String? {
        switch self {
        case .capabilitiesRequired: "The remote has not reported its audio capabilities."
        case .unsupportedCodecs: "The remote does not offer a supported audio codec."
        case .invalidFrameSize: "The remote reported an invalid audio frame size."
        }
    }
}
