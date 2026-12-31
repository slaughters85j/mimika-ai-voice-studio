//
//  LocalLLMClient+Errors.swift
//  mimika-ai-voice-studio
//
//  Turns connection failures into short text that is safe to show in the UI.

import Foundation

extension LocalLLMClient {

    // MARK: - Friendly errors

    /// Compact, user-facing connection failure — no raw JSON, NSError dumps, or URL dumps.
    ///
    /// URLSession often surfaces `NSError` (NSURLErrorDomain) that does not always bridge cleanly to `URLError` via `as?`; always check the NSError domain too.
    nonisolated static func friendlyConnectionError(_ error: Error) -> String {
        if let client = error as? ClientError {
            switch client {
            case .invalidURL:
                return "invalid URL"
            case .httpError(let status, _):
                if status < 0 { return "unreachable" }
                if status == 404 { return "endpoint not found" }
                return "server error"
            case .decodeFailed:
                return "unexpected response"
            case .modelMetadataUnavailable:
                return "model not available"
            case .visionUnavailable:
                return "vision unavailable"
            case .imagePayloadTooLarge:
                return "image too large"
            case .cancelled:
                return "cancelled"
            }
        }

        let ns = error as NSError
        let urlCode: URLError.Code? = {
            if let urlError = error as? URLError { return urlError.code }
            if ns.domain == NSURLErrorDomain { return URLError.Code(rawValue: ns.code) }
            // Nested transport failure (common with URLSession wrappers).
            if let underlying = ns.userInfo[NSUnderlyingErrorKey] as? NSError,
               underlying.domain == NSURLErrorDomain {
                return URLError.Code(rawValue: underlying.code)
            }
            return nil
        }()

        if let code = urlCode {
            switch code {
            case .timedOut:
                return "timed out"
            case .notConnectedToInternet, .networkConnectionLost:
                return "offline"
            case .cannotConnectToHost, .cannotFindHost, .dnsLookupFailed:
                return "unreachable"
            case .cancelled:
                return "cancelled"
            default:
                return "unreachable"
            }
        }

        // Last resort: never show "Error Domain=…" / UserInfo dumps in the UI.
        return sanitizedConnectionReason(String(describing: error))
    }

    /// Allowed short reasons the UI may show verbatim.
    private static let knownConnectionReasons: Set<String> = [
        "no model loaded",
        "no models loaded",
        "no connection",
        "unreachable",
        "offline",
        "timed out",
        "cancelled",
        "invalid URL",
        "endpoint not found",
        "server error",
        "unexpected response",
        "model not available",
        "vision unavailable",
        "image too large",
    ]

    /// Collapse raw NSError / JSON dumps into a short reason for display. Anything that looks like a system dump becomes a plain phrase.
    nonisolated static func sanitizedConnectionReason(_ reason: String) -> String {
        let trimmed = reason.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return "no connection" }
        if knownConnectionReasons.contains(trimmed) { return trimmed }

        let lower = trimmed.lowercased()
        // Heuristics for dumps: NSError text, JSON, CFStream keys, long blobs.
        let looksLikeDump =
            trimmed.contains("Error Domain")
            || trimmed.contains("UserInfo")
            || trimmed.contains("NSURLError")
            || trimmed.contains("NSError")
            || trimmed.contains("NSUnderlying")
            || trimmed.contains("kCFStream")
            || trimmed.contains("CFNetwork")
            || trimmed.contains("{")
            || trimmed.contains("=")
            || trimmed.contains("Code=")
            || trimmed.count > 40

        if looksLikeDump {
            if lower.contains("timed out") || lower.contains("timeout") { return "timed out" }
            if lower.contains("offline") || lower.contains("not connected to the internet") {
                return "offline"
            }
            if lower.contains("could not connect")
                || lower.contains("connection refused")
                || lower.contains("cannot connect")
                || lower.contains("couldn't connect")
                || lower.contains("couldn’t connect") {
                return "unreachable"
            }
            return "unreachable"
        }
        // Unknown but short/safe free-text (e.g. custom notices).
        return trimmed
    }
}
