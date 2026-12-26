import Foundation
import CryptoKit
import Darwin

/// SemVer 2.0.0 parser & comparator supporting optional `v`/`V` prefix, 2- or 3-segment versions, and pre-release tags.
public struct SemanticVersion: Comparable, Equatable, Hashable, CustomStringConvertible, Sendable {
    public enum PrereleasePart: Comparable, Equatable, Hashable, Sendable {
        case numeric(Int)
        case textual(String)

        public static func < (lhs: PrereleasePart, rhs: PrereleasePart) -> Bool {
            switch (lhs, rhs) {
            case let (.numeric(a), .numeric(b)):
                return a < b
            case (.numeric, .textual):
                // Per SemVer 2.0.0 §11.4.1: numeric identifiers always have lower precedence than non-numeric.
                return true
            case (.textual, .numeric):
                return false
            case let (.textual(a), .textual(b)):
                return a < b
            }
        }
    }

    public let major: Int
    public let minor: Int
    public let patch: Int
    public let prerelease: [PrereleasePart]

    public init(major: Int, minor: Int, patch: Int = 0, prerelease: [PrereleasePart] = []) {
        self.major = major
        self.minor = minor
        self.patch = patch
        self.prerelease = prerelease
    }

    public init?(parsing raw: String) {
        var trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("v") || trimmed.hasPrefix("V") {
            trimmed.removeFirst()
        }
        guard !trimmed.isEmpty else { return nil }

        // Strip build metadata (+...)
        if let plusIdx = trimmed.firstIndex(of: "+") {
            trimmed = String(trimmed[..<plusIdx])
        }

        var prereleaseParts: [PrereleasePart] = []
        let corePart: String
        if let dashIdx = trimmed.firstIndex(of: "-") {
            corePart = String(trimmed[..<dashIdx])
            let preString = String(trimmed[trimmed.index(after: dashIdx)...])
            guard !preString.isEmpty else { return nil }
            for token in preString.split(separator: ".", omittingEmptySubsequences: false) {
                guard !token.isEmpty else { return nil }
                if let n = Int(token) {
                    prereleaseParts.append(.numeric(n))
                } else {
                    prereleaseParts.append(.textual(String(token)))
                }
            }
        } else {
            corePart = trimmed
        }

        let segments = corePart.split(separator: ".", omittingEmptySubsequences: false)
        guard (2...3).contains(segments.count),
              let maj = Int(segments[0]), maj >= 0,
              let min = Int(segments[1]), min >= 0 else {
            return nil
        }
        let pat: Int
        if segments.count == 3 {
            guard let p = Int(segments[2]), p >= 0 else { return nil }
            pat = p
        } else {
            pat = 0
        }

        self.major = maj
        self.minor = min
        self.patch = pat
        self.prerelease = prereleaseParts
    }

    public var normalizedString: String {
        let base = "\(major).\(minor).\(patch)"
        guard !prerelease.isEmpty else { return base }
        let suffix = prerelease.map { part in
            switch part {
            case let .numeric(n): return String(n)
            case let .textual(s): return s
            }
        }.joined(separator: ".")
        return "\(base)-\(suffix)"
    }

    public var description: String { normalizedString }

    public static func < (lhs: SemanticVersion, rhs: SemanticVersion) -> Bool {
        if lhs.major != rhs.major { return lhs.major < rhs.major }
        if lhs.minor != rhs.minor { return lhs.minor < rhs.minor }
        if lhs.patch != rhs.patch { return lhs.patch < rhs.patch }

        // A normal version has higher precedence than a pre-release version (1.0.0 > 1.0.0-alpha)
        if lhs.prerelease.isEmpty && rhs.prerelease.isEmpty { return false }
        if lhs.prerelease.isEmpty { return false }
        if rhs.prerelease.isEmpty { return true }

        let count = min(lhs.prerelease.count, rhs.prerelease.count)
        for idx in 0..<count {
            if lhs.prerelease[idx] != rhs.prerelease[idx] {
                return lhs.prerelease[idx] < rhs.prerelease[idx]
            }
        }
        return lhs.prerelease.count < rhs.prerelease.count
    }
}

/// Downloadable asset attached to a GitHub Release.
public struct GitHubReleaseAsset: Codable, Equatable, Sendable {
    public let name: String
    public let browserDownloadURL: URL
    public let size: Int64
    public let digest: String?

    enum CodingKeys: String, CodingKey {
        case name
        case browserDownloadURL = "browser_download_url"
        case size
        case digest
    }

    public init(name: String, browserDownloadURL: URL, size: Int64, digest: String? = nil) {
        self.name = name
        self.browserDownloadURL = browserDownloadURL
        self.size = size
        self.digest = digest
    }
}

/// Normalized GitHub Release metadata for LShot's in-app updater.
public struct GitHubReleaseInfo: Equatable, Sendable {
    public let tagName: String
    public let version: SemanticVersion
    public let title: String
    public let releaseNotes: String
    public let htmlURL: URL
    public let publishedAt: Date?
    public let isDraft: Bool
    public let isPrerelease: Bool
    public let dmgAsset: GitHubReleaseAsset?
    public let sha256Asset: GitHubReleaseAsset?

    public init(
        tagName: String,
        version: SemanticVersion,
        title: String,
        releaseNotes: String,
        htmlURL: URL,
        publishedAt: Date?,
        isDraft: Bool,
        isPrerelease: Bool,
        dmgAsset: GitHubReleaseAsset?,
        sha256Asset: GitHubReleaseAsset?
    ) {
        self.tagName = tagName
        self.version = version
        self.title = title
        self.releaseNotes = releaseNotes
        self.htmlURL = htmlURL
        self.publishedAt = publishedAt
        self.isDraft = isDraft
        self.isPrerelease = isPrerelease
        self.dmgAsset = dmgAsset
        self.sha256Asset = sha256Asset
    }

    /// Extracts a 64-character lowercase SHA-256 hex digest from GitHub's `asset.digest` (`"sha256:<hex>"`) if present.
    public var expectedSHA256FromAssetDigest: String? {
        guard let raw = dmgAsset?.digest?.trimmingCharacters(in: .whitespacesAndNewlines),
              raw.lowercased().hasPrefix("sha256:") else {
            return nil
        }
        let hex = String(raw.dropFirst("sha256:".count)).lowercased()
        return GitHubReleaseParser.isValidSHA256Hex(hex) ? hex : nil
    }
}

public enum GitHubReleaseParseError: LocalizedError, Equatable {
    case invalidJSON
    case invalidVersionTag(String)

    public var errorDescription: String? {
        switch self {
        case .invalidJSON:
            return "Invalid GitHub Release JSON payload."
        case let .invalidVersionTag(tag):
            return "Invalid semantic version tag: \(tag)"
        }
    }
}

/// Physical CPU architecture of the running Mac (detects Apple Silicon even if running under Rosetta 2).
public enum HostCPUArchitecture: String, Equatable, Sendable {
    case arm64
    case x86_64

    public static var currentHardware: HostCPUArchitecture {
        #if arch(arm64)
        return .arm64
        #elseif arch(x86_64)
        var translated: Int32 = 0
        var size = MemoryLayout<Int32>.size
        if Darwin.sysctlbyname("sysctl.proc_translated", &translated, &size, nil, 0) == 0,
           translated == 1 {
            return .arm64
        }
        return .x86_64
        #else
        return .arm64
        #endif
    }
}

public enum GitHubReleaseParser {
    public static let latestReleaseEndpoint = URL(string: "https://api.github.com/repos/JamesLee66/LShot/releases/latest")!
    public static let releasesPageURL = URL(string: "https://github.com/JamesLee66/LShot/releases")!

    private struct RawPayload: Decodable {
        let tag_name: String
        let name: String?
        let body: String?
        let html_url: URL
        let published_at: String?
        let draft: Bool?
        let prerelease: Bool?
        let assets: [GitHubReleaseAsset]?
    }

    public static func parseRelease(
        from jsonData: Data,
        preferredArchitecture: HostCPUArchitecture = .currentHardware
    ) throws -> GitHubReleaseInfo {
        let decoded: RawPayload
        do {
            decoded = try JSONDecoder().decode(RawPayload.self, from: jsonData)
        } catch {
            throw GitHubReleaseParseError.invalidJSON
        }

        guard let semver = SemanticVersion(parsing: decoded.tag_name) else {
            throw GitHubReleaseParseError.invalidVersionTag(decoded.tag_name)
        }

        let assets = decoded.assets ?? []
        let chosenDMG = selectBestDMGAsset(from: assets, for: preferredArchitecture)

        let chosenSHA256: GitHubReleaseAsset?
        if let dmg = chosenDMG {
            let exactSidecar = dmg.name.lowercased() + ".sha256"
            chosenSHA256 = assets.first(where: { $0.name.lowercased() == exactSidecar })
                ?? assets.first(where: {
                    let lower = $0.name.lowercased()
                    return lower.hasSuffix(".sha256") && !lower.hasSuffix(".dmg.sha256")
                })
        } else {
            chosenSHA256 = nil
        }

        let publishedDate = parseISO8601(decoded.published_at)
        let rawTitle = (decoded.name ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let displayTitle = rawTitle.isEmpty ? "LShot v\(semver.normalizedString)" : rawTitle

        return GitHubReleaseInfo(
            tagName: decoded.tag_name,
            version: semver,
            title: displayTitle,
            releaseNotes: (decoded.body ?? "").trimmingCharacters(in: .whitespacesAndNewlines),
            htmlURL: decoded.html_url,
            publishedAt: publishedDate,
            isDraft: decoded.draft ?? false,
            isPrerelease: decoded.prerelease ?? false,
            dmgAsset: chosenDMG,
            sha256Asset: chosenSHA256
        )
    }

    /// Selects the optimal `.dmg` asset for `architecture`:
    /// - `.arm64`: `arm64` DMG -> `universal` DMG -> generic untagged DMG (never `x86_64`-only)
    /// - `.x86_64`: `x86_64`/`intel` DMG -> `universal` DMG -> generic untagged DMG (never `arm64`-only)
    public static func selectBestDMGAsset(
        from assets: [GitHubReleaseAsset],
        for architecture: HostCPUArchitecture = .currentHardware
    ) -> GitHubReleaseAsset? {
        let dmgCandidates = assets.filter {
            let lower = $0.name.lowercased()
            return lower.hasSuffix(".dmg") && !lower.hasSuffix(".dmg.sha256")
        }
        guard !dmgCandidates.isEmpty else { return nil }

        func isArmTag(_ lower: String) -> Bool {
            lower.contains("arm64") || lower.contains("aarch64") || lower.contains("apple-silicon")
        }
        func isIntelTag(_ lower: String) -> Bool {
            lower.contains("x86_64") || lower.contains("x86-64") || lower.contains("x64") || lower.contains("intel")
        }

        switch architecture {
        case .arm64:
            if let exact = dmgCandidates.first(where: { let l = $0.name.lowercased(); return isArmTag(l) && !isIntelTag(l) }) {
                return exact
            }
            if let uni = dmgCandidates.first(where: { $0.name.lowercased().contains("universal") }) {
                return uni
            }
            return dmgCandidates.first(where: { !isIntelTag($0.name.lowercased()) })

        case .x86_64:
            if let exact = dmgCandidates.first(where: { let l = $0.name.lowercased(); return isIntelTag(l) && !isArmTag(l) }) {
                return exact
            }
            if let uni = dmgCandidates.first(where: { $0.name.lowercased().contains("universal") }) {
                return uni
            }
            return dmgCandidates.first(where: { !isArmTag($0.name.lowercased()) })
        }
    }

    /// Extracts a 64-char SHA-256 hex digest from `.sha256` sidecar contents (supports `shasum -a 256` format and bare hex).
    public static func parseSHA256Hex(from text: String, expectedFilename: String? = nil) -> String? {
        let lines = text
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }

        if let expectedFilename, !expectedFilename.isEmpty {
            let targetLower = expectedFilename.lowercased()
            for line in lines where line.lowercased().contains(targetLower) {
                if let hex = firstHexToken(in: line) {
                    return hex
                }
            }
        }

        for line in lines {
            if let hex = firstHexToken(in: line) {
                return hex
            }
        }
        return nil
    }

    public static func isValidSHA256Hex(_ candidate: String) -> Bool {
        guard candidate.count == 64 else { return false }
        return candidate.unicodeScalars.allSatisfy { scalar in
            (scalar.value >= 48 && scalar.value <= 57)
                || (scalar.value >= 65 && scalar.value <= 70)
                || (scalar.value >= 97 && scalar.value <= 102)
        }
    }

    private static func firstHexToken(in line: String) -> String? {
        let first = line.split(whereSeparator: { $0.isWhitespace }).first.map(String.init) ?? ""
        let lower = first.lowercased()
        return isValidSHA256Hex(lower) ? lower : nil
    }

    private static func parseISO8601(_ raw: String?) -> Date? {
        guard let raw, !raw.isEmpty else { return nil }
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = fractional.date(from: raw) { return d }
        let plain = ISO8601DateFormatter()
        plain.formatOptions = [.withInternetDateTime]
        return plain.date(from: raw)
    }
}

/// Pure CryptoKit SHA-256 file verifier.
public enum SHA256ChecksumVerifier {
    public static func sha256Hex(of fileURL: URL) throws -> String {
        let data = try Data(contentsOf: fileURL, options: .mappedIfSafe)
        let digest = SHA256.hash(data: data)
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    public static func verify(fileURL: URL, expectedHex: String) throws -> Bool {
        let normalizedExpected = expectedHex.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard GitHubReleaseParser.isValidSHA256Hex(normalizedExpected) else { return false }
        let actual = try sha256Hex(of: fileURL)
        return actual == normalizedExpected
    }
}

public enum UpdateCheckTrigger: Equatable, Sendable {
    case automatic
    case manual
}

public enum UpdateEvaluationOutcome: Equatable, Sendable {
    case updateAvailable(GitHubReleaseInfo)
    case upToDate(currentVersion: SemanticVersion)
    case skippedByUser(GitHubReleaseInfo)
    case ignoredDraftOrPrerelease
}

/// Pure decision policy for startup/background automatic checks vs user-triggered manual checks.
public enum UpdateCheckPolicy {
    public static let automaticIntervalSeconds: TimeInterval = 24 * 60 * 60
    public static let startupDelaySeconds: TimeInterval = 5.0

    public static func shouldRunAutomaticCheck(
        autoCheckEnabled: Bool,
        isOnboardingVisible: Bool
    ) -> Bool {
        autoCheckEnabled && !isOnboardingVisible
    }

    public static func evaluate(
        release: GitHubReleaseInfo,
        currentVersionString: String,
        trigger: UpdateCheckTrigger,
        skippedVersionString: String?
    ) -> UpdateEvaluationOutcome {
        if release.isDraft || (trigger == .automatic && release.isPrerelease) {
            return .ignoredDraftOrPrerelease
        }

        let currentVersion = SemanticVersion(parsing: currentVersionString) ?? SemanticVersion(major: 0, minor: 1, patch: 0)
        guard release.version > currentVersion else {
            return .upToDate(currentVersion: currentVersion)
        }

        if trigger == .automatic,
           let skippedRaw = skippedVersionString,
           let skippedVer = SemanticVersion(parsing: skippedRaw),
           skippedVer == release.version {
            return .skippedByUser(release)
        }

        return .updateAvailable(release)
    }
}

/// Resolves the target `.app` installation path and pre-flights POSIX write permissions BEFORE downloading any DMG bytes.
public enum InstallDirectoryPermissionProbe {
    public static func resolveTargetAppURL(currentBundleURL: URL = Bundle.main.bundleURL) -> URL {
        let standardized = currentBundleURL.standardizedFileURL
        // If running directly out of a mounted read-only DMG (/Volumes/...), target /Applications/<AppName>.app.
        if standardized.path.hasPrefix("/Volumes/"), standardized.pathExtension == "app" {
            return URL(fileURLWithPath: "/Applications").appendingPathComponent(standardized.lastPathComponent)
        }
        if standardized.pathExtension == "app" {
            return standardized
        }
        return URL(fileURLWithPath: "/Applications/LShot.app")
    }

    public static func hasWriteAccess(forTargetAppURL targetAppURL: URL) -> Bool {
        let parentDir = targetAppURL.deletingLastPathComponent().path
        guard Darwin.access(parentDir, W_OK) == 0 else {
            return false
        }
        if FileManager.default.fileExists(atPath: targetAppURL.path) {
            guard Darwin.access(targetAppURL.path, W_OK) == 0 else {
                return false
            }
        }
        return true
    }
}
