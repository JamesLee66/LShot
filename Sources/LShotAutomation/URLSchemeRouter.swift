import Foundation
import CoreGraphics

/// Parsed automation command routed from `lshot://...` URLs.
public struct AutomationCommand: Equatable, Sendable {
    public enum PostAction: String, Equatable, Sendable {
        case `default`
        case copy
        case save
        case annotate
        case pin
    }

    public enum Route: String, Equatable, CaseIterable, Sendable {
        case allInOne = "all-in-one"
        case captureArea = "capture-area"
        case capturePreviousArea = "capture-previous-area"
        case captureWindow = "capture-window"
        case captureFullscreen = "capture-fullscreen"
        case selfTimer = "self-timer"
        case scrollingCapture = "scrolling-capture"
        case recordScreen = "record-screen"
        case recordGIF = "record-gif"
        case captureText = "capture-text"
        case captureTranslate = "capture-translate"
        case pin = "pin"
        case openAnnotate = "open-annotate"
        case openStudio = "open-studio"
        case openHistory = "open-history"
        case toggleDesktopIcons = "toggle-desktop-icons"
        case hideDesktopIcons = "hide-desktop-icons"
        case showDesktopIcons = "show-desktop-icons"
        case restoreRecentlyClosed = "restore-recently-closed"
        case openSettings = "open-settings"
    }

    public var route: Route
    public var postAction: PostAction
    public var filepath: String?
    public var explicitRect: CGRect?
    public var displayIndex: Int?
    public var delaySeconds: Int?
    public var keepLineBreaks: Bool?

    public init(
        route: Route,
        postAction: PostAction = .default,
        filepath: String? = nil,
        explicitRect: CGRect? = nil,
        displayIndex: Int? = nil,
        delaySeconds: Int? = nil,
        keepLineBreaks: Bool? = nil
    ) {
        self.route = route
        self.postAction = postAction
        self.filepath = filepath
        self.explicitRect = explicitRect
        self.displayIndex = displayIndex
        self.delaySeconds = delaySeconds
        self.keepLineBreaks = keepLineBreaks
    }
}

public enum URLSchemeRouter {
    public static let supportedSchemes: Set<String> = ["lshot"]

    public static func parse(_ url: URL) -> AutomationCommand? {
        guard let scheme = url.scheme?.lowercased(),
              supportedSchemes.contains(scheme) else {
            return nil
        }

        let rawHost = (url.host ?? "").trimmingCharacters(in: CharacterSet(charactersIn: "/")).lowercased()
        let rawPath = url.path.trimmingCharacters(in: CharacterSet(charactersIn: "/")).lowercased()
        let routeToken = !rawHost.isEmpty ? rawHost : rawPath

        guard let route = AutomationCommand.Route(rawValue: routeToken) else {
            return nil
        }

        let comps = URLComponents(url: url, resolvingAgainstBaseURL: false)
        var params: [String: String] = [:]
        for item in comps?.queryItems ?? [] {
            if let val = item.value {
                params[item.name.lowercased()] = val
            }
        }

        let postAction = params["action"].flatMap { AutomationCommand.PostAction(rawValue: $0.lowercased()) } ?? .default
        let filepath = params["filepath"]

        var rect: CGRect? = nil
        if let xs = params["x"], let ys = params["y"], let ws = params["width"], let hs = params["height"],
           let x = Double(xs), let y = Double(ys), let w = Double(ws), let h = Double(hs), w > 0, h > 0 {
            rect = CGRect(x: x, y: y, width: w, height: h)
        }

        let display = params["display"].flatMap(Int.init)
        let delay = params["delay"].flatMap(Int.init)
        let lineBreaks: Bool?
        if let lb = params["linebreaks"]?.lowercased() {
            lineBreaks = (lb == "true" || lb == "1" || lb == "yes")
        } else {
            lineBreaks = nil
        }

        return AutomationCommand(
            route: route,
            postAction: postAction,
            filepath: filepath,
            explicitRect: rect,
            displayIndex: display,
            delaySeconds: delay,
            keepLineBreaks: lineBreaks
        )
    }
}
