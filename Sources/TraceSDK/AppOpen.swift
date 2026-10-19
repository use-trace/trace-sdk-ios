import Foundation

/// The link that opened the app, as an app open carries it (`Trace.handleOpen(_:)`).
///
/// **Only the campaign leaves the device.** `urlFull` is the link's scheme, host (and port, if it has one) and path with the campaign
/// parameters that are in it: the five `utm_` ones and the click ids `gclid`, `gbraid`, `wbraid`, `fbclid`,
/// `msclkid`, `ttclid` and `li_fat_id`. Every other parameter, the fragment and any user name or password are dropped
/// here, on the device, before anything is held or sent, because a link can carry a reset token or an email address.
/// The journey reference (`tref`) is sent on its own as `journeyRef`, and the five `utm_` parameters are also parsed
/// into their own fields. A plus in a value is a space, as the web reads a query. Parameter names match in any case,
/// and an empty value is no value.
struct OpenLink: Equatable, Sendable {

    static let campaignParameters: Set<String> = [
        "utm_source", "utm_medium", "utm_campaign", "utm_term", "utm_content",
        "gclid", "gbraid", "wbraid", "fbclid", "msclkid", "ttclid", "li_fat_id",
    ]

    var urlFull: String
    var utmSource: String?
    var utmMedium: String?
    var utmCampaign: String?
    var utmTerm: String?
    var utmContent: String?
    var journeyRef: String?

    /// For a link that cannot be read as components: nothing of its query is trusted, so what comes before the query
    /// at most, and never a user name or password in front of the host.
    static func withoutQueryFragmentOrUserinfo(_ link: String) -> String {
        let beforeQuery = String(link.prefix { $0 != "?" && $0 != "#" })
        guard let scheme = beforeQuery.range(of: "://") else { return beforeQuery }
        let rest = beforeQuery[scheme.upperBound...]
        let authority = rest[..<(rest.firstIndex(of: "/") ?? rest.endIndex)]
        guard let at = authority.lastIndex(of: "@") else { return beforeQuery }
        return String(beforeQuery[..<scheme.upperBound]) + String(rest[rest.index(after: at)...])
    }

    init(_ url: URL) {
        guard let parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            urlFull = Self.withoutQueryFragmentOrUserinfo(url.absoluteString)
            return
        }
        let items = parts.percentEncodedQueryItems ?? []
        func value(_ name: String) -> String? {
            let raw = items.first { $0.name.lowercased() == name }?.value ?? ""
            let text = raw.replacingOccurrences(of: "+", with: " ").removingPercentEncoding ?? raw
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }
        utmSource = value("utm_source")
        utmMedium = value("utm_medium")
        utmCampaign = value("utm_campaign")
        utmTerm = value("utm_term")
        utmContent = value("utm_content")
        journeyRef = items.first { $0.name.lowercased() == "tref" }?.value?.removingPercentEncoding.flatMap { $0.isEmpty ? nil : $0 }
        var kept = URLComponents()
        kept.scheme = parts.scheme
        kept.host = parts.host
        kept.port = parts.port
        kept.percentEncodedPath = parts.percentEncodedPath
        let campaign = items.filter { Self.campaignParameters.contains($0.name.lowercased()) }
        kept.percentEncodedQueryItems = campaign.isEmpty ? nil : campaign
        urlFull = kept.string ?? ""
    }
}

/// When a return to the foreground is a new open: after 30 minutes away, the website's session gap. A pure value, so
/// the rule is tested with instants it is given rather than with waiting.
struct ForegroundGap: Sendable {

    static let gap: Duration = .seconds(30 * 60)

    private var leftAt: ContinuousClock.Instant?

    mutating func left(at instant: ContinuousClock.Instant) {
        leftAt = instant
    }

    /// Whether this return is a new open. A return with no recorded departure is not: the app was launched in the
    /// background and its launch has already been counted. Each departure is used once.
    mutating func returned(at instant: ContinuousClock.Instant) -> Bool {
        defer { leftAt = nil }
        guard let leftAt else { return false }
        return leftAt.duration(to: instant) >= Self.gap
    }
}

#if canImport(UIKit)
import UIKit

/// Tells ``Trace`` when the app goes to the background and comes back, once for the process. Only the two moments:
/// what the rule makes of them is ``ForegroundGap``.
enum AppLifecycle {

    static func install() { _ = observing }

    private static let observing: Void = {
        let center = NotificationCenter.default
        center.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: nil) { _ in
            Trace.appBackgrounded()
        }
        center.addObserver(forName: UIApplication.willEnterForegroundNotification, object: nil, queue: nil) { _ in
            Trace.appForegrounded()
        }
    }()
}
#endif
