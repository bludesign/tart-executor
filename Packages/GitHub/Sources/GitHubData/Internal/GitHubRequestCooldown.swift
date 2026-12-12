import Foundation

/// Shared by every request made by one scanner. The scanner actor serializes updates,
/// including responses that arrive after another repository has been throttled.
struct GitHubRequestCooldown {
    private let now: @Sendable () -> Date
    private var resumeAt: Date?
    private var secondaryDelay: TimeInterval = 0

    init(now: @escaping @Sendable () -> Date = { .now }) {
        self.now = now
    }

    var warning: String? {
        guard let resumeAt, resumeAt > now() else { return nil }
        return "GitHub rate limit reached. Requests paused until \(resumeAt.ISO8601Format())."
    }

    /// Return a warning only for a response that consumes the last request or signals a limit.
    /// A successful request already in flight must never clear a newer restriction.
    mutating func record(_ response: HTTPURLResponse, body: Data, limit: GitHubActionsScanner.RateLimit) -> String? {
        let date = now()
        let status = response.statusCode
        let successful = (200..<300).contains(status) || status == 304
        let retryAfter = response.value(forHTTPHeaderField: "Retry-After")
        let primary = limit.remaining == 0 && (successful || status == 403 || status == 429)
        let secondary = status == 429 || (status == 403 && (
            retryAfter != nil || String(data: body, encoding: .utf8)?.localizedCaseInsensitiveContains("rate limit") == true
        ))
        let paused = resumeAt.map { $0 > date } ?? false
        guard primary || secondary else {
            if successful, !paused { secondaryDelay = 0 }
            return nil
        }

        // A reset timestamp with remaining quota describes a future window, not a reason
        // to stop. When both limits apply, honor the later deadline.
        let reset = primary ? limit.resetAt : nil
        let retry = retryAfter.flatMap { Self.retryDate($0, after: date) }
        var deadline = max(reset ?? .distantPast, retry ?? .distantPast)
        if !primary {
            // Count concurrent denials as one attempt. Subsequent polls back off up to
            // fifteen minutes, always honoring a longer interval supplied by GitHub.
            let minimum = retry?.timeIntervalSince(date) ?? 60
            if !paused {
                secondaryDelay = max(minimum, min(900, secondaryDelay * 2))
                deadline = date.addingTimeInterval(secondaryDelay)
            } else {
                deadline = date.addingTimeInterval(minimum)
            }
        }
        if deadline <= date { deadline = date.addingTimeInterval(60) }
        resumeAt = max(resumeAt ?? .distantPast, deadline)
        return warning
    }

    private static func retryDate(_ value: String, after date: Date) -> Date? {
        let value = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if value.utf8.allSatisfy({ (48...57).contains($0) }), let seconds = UInt32(value), seconds > 0 {
            return date.addingTimeInterval(TimeInterval(seconds))
        }
        guard let parsed = try? Date.HTTPFormatStyle().parse(value), parsed > date else { return nil }
        return parsed
    }
}
