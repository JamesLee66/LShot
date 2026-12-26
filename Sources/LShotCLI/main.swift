import Foundation
import CoreGraphics

/// Pure-Foundation zero-overhead `lshot` CLI driving LShot via `lshot://` URL Scheme routes
/// (automation launchers / macOS Shortcuts / shell scripts) without initializing AppKit/HIServices in headless shells.
enum LShotCLIMain {
    static let validRoutes: Set<String> = [
        "all-in-one",
        "capture-area",
        "capture-previous-area",
        "capture-window",
        "capture-fullscreen",
        "self-timer",
        "scrolling-capture",
        "record-screen",
        "record-gif",
        "capture-text",
        "capture-translate",
        "pin",
        "open-annotate",
        "open-studio",
        "open-history",
        "toggle-desktop-icons",
        "hide-desktop-icons",
        "show-desktop-icons",
        "restore-recently-closed",
        "open-settings"
    ]

    static func printUsage() {
        let help = """
        LShot CLI — 100% Local Native macOS Screen Capture & Studio Utility

        USAGE:
          lshot <command> [options]

        COMMANDS:
          all-in-one                Open All-in-One interactive capture overlay
          capture-area              Capture selected screen area
          capture-previous-area     Re-capture previous screen area
          capture-window            Capture dual-layer isolated window
          capture-fullscreen        Capture full screen (--display 1)
          self-timer                Start countdown capture (--delay 5)
          scrolling-capture         Start vertical/horizontal scrolling capture
          record-screen             Open multi-track screen recording HUD
          record-gif                Open high-res GIF recording HUD
          capture-text              Run offline Vision OCR (--linebreaks true|false)
          capture-translate         Capture region and translate text in place
          pin                       Pin image from clipboard or --filepath <path>
          open-annotate             Open Annotate editor for clipboard or --filepath <path>
          open-studio               Open Studio Mode video editor for latest or --filepath <path>
          open-history              Open Capture History browser
          toggle-desktop-icons      Toggle non-invasive desktop icon & widget mask
          hide-desktop-icons        Hide desktop icons & widgets
          show-desktop-icons        Show desktop icons & widgets
          restore-recently-closed   Restore last dismissed Quick Access card
          open-settings             Open LShot Settings window

        OPTIONS:
          --action <copy|save|annotate|pin>          Override post-capture workflow
          --filepath <path>                          Target image, .lshot, or .lshotrec path
          --x <n> --y <n> --width <n> --height <n>   Explicit region coordinates
          --display <index>                          1-based display index
          --delay <seconds>                          Countdown delay before executing
          --linebreaks <true|false>                  Keep raw line breaks during OCR
          --dry-run                                  Print resolved lshot:// URL without opening
          -h, --help                                 Show this help message
        """
        print(help)
    }

    static func buildURL(arguments: [String]) -> (url: URL, dryRun: Bool)? {
        guard let first = arguments.first else { return nil }
        if first == "-h" || first == "--help" || first == "help" {
            printUsage()
            exit(0)
        }

        let normalizedCmd = (first == "history") ? "open-history"
            : (first == "settings") ? "open-settings"
            : (first == "ocr") ? "capture-text"
            : (first == "translate") ? "capture-translate"
            : first

        guard validRoutes.contains(normalizedCmd) else {
            fputs("Unknown command: '\(first)'. Run 'lshot --help' for usage.\n", stderr)
            return nil
        }

        var comps = URLComponents()
        comps.scheme = "lshot"
        comps.host = normalizedCmd

        var queryItems: [URLQueryItem] = []
        var dryRun = false
        var idx = 1
        while idx < arguments.count {
            let arg = arguments[idx]
            if arg == "--dry-run" {
                dryRun = true
                idx += 1
                continue
            }
            if arg.hasPrefix("--") {
                let key = String(arg.dropFirst(2))
                if idx + 1 < arguments.count {
                    queryItems.append(URLQueryItem(name: key, value: arguments[idx + 1]))
                    idx += 2
                    continue
                }
            }
            idx += 1
        }
        if !queryItems.isEmpty {
            comps.queryItems = queryItems
        }
        guard let url = comps.url else { return nil }
        return (url, dryRun)
    }
}

let args = Array(CommandLine.arguments.dropFirst())
if args.first == "--probe-screen-capture-access" {
    exit(CGPreflightScreenCaptureAccess() ? 0 : 3)
}
if args.isEmpty {
    LShotCLIMain.printUsage()
    exit(0)
}

guard let parsed = LShotCLIMain.buildURL(arguments: args) else {
    exit(1)
}

if parsed.dryRun {
    print(parsed.url.absoluteString)
    exit(0)
}

let proc = Process()
proc.executableURL = URL(fileURLWithPath: "/usr/bin/open")
proc.arguments = [parsed.url.absoluteString]
do {
    try proc.run()
    proc.waitUntilExit()
    exit(proc.terminationStatus)
} catch {
    fputs("Failed to dispatch \(parsed.url.absoluteString): \(error.localizedDescription)\n", stderr)
    exit(2)
}
