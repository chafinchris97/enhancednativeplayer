import Foundation

public enum EnhancedPlayerError: Error, LocalizedError, CustomStringConvertible, Sendable {
    case http(status: Int, url: URL)
    case rangeRequestsUnsupported(URL)
    case network(String)
    case ffmpeg(operation: String, code: Int32, message: String)
    case noVideoStream
    case unsupportedVideoCodec(String)
    case noKeyframeIndex
    case segmentOutOfRange(Int)
    case unknownAudioTrack(Int)
    case cancelled
    case serverFailedToStart
    case unsupportedSubtitleFormat(URL)
    case subtitleTooLarge(URL)

    public var errorDescription: String? {
        switch self {
        case .http(let status, let url): "HTTP \(status) from \(url.redactedForLog)"
        case .rangeRequestsUnsupported(let url): "\(url.redactedForLog) did not answer a range request with 206 Partial Content"
        case .network(let message): "Network error: \(message)"
        case .ffmpeg(let operation, let code, let message): "\(operation) failed (\(code)): \(message)"
        case .noVideoStream: "The file has no video stream"
        case .unsupportedVideoCodec(let name): "Video codec \(name) can't be played: AVPlayer doesn't decode it, and it isn't one the player decodes to 4:2:0 at 8 or 10 bits"
        case .noKeyframeIndex: "The file carries no keyframe index (Matroska Cues / MP4 stss), so segments cannot be planned without reading the whole file"
        case .segmentOutOfRange(let index): "Segment \(index) is outside the playlist"
        case .unknownAudioTrack(let index): "Audio track \(index) does not exist"
        case .cancelled: "Cancelled"
        case .serverFailedToStart: "The local HLS server did not start"
        case .unsupportedSubtitleFormat(let url): "\(url.lastPathComponent) is not an SRT, WebVTT or ASS file"
        case .subtitleTooLarge(let url): "\(url.lastPathComponent) is larger than \(ExternalSubtitleLoader.maxBytes >> 20) MB"
        }
    }

    public var description: String {
        errorDescription ?? "EnhancedPlayerError"
    }
}

extension Error {
    /// Safe description for public system logs, stripping URL query strings and credentials
    /// from `EnhancedPlayerError` and `URLError`.
    var logDescription: String {
        if let playerError = self as? EnhancedPlayerError {
            return playerError.description
        }
        if let urlError = self as? URLError {
            let target = urlError.failingURL.map { " (\($0.redactedForLog))" } ?? ""
            return "URLError \(urlError.code.rawValue)\(target): \(urlError.localizedDescription)"
        }
        if let failure = self as? RangeConnection.Failure {
            return failure.description
        }
        return localizedDescription
    }
}
