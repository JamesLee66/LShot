import Foundation
import Security
import CryptoKit
import LShotCore

public enum TranslationError: Error, LocalizedError, Equatable, Sendable {
    case missingCredentials(TranslationEngineKind)
    case http(Int, String)
    case invalidResponse(String)
    case countMismatch(expected: Int, actual: Int)

    public var errorDescription: String? {
        switch self {
        case .missingCredentials(let kind):
            return "Missing credentials for \(kind.rawValue)"
        case .http(let status, let detail):
            return detail.isEmpty ? "HTTP \(status)" : "HTTP \(status): \(detail)"
        case .invalidResponse(let detail):
            return detail
        case .countMismatch(let expected, let actual):
            return "Expected \(expected) translations, got \(actual)"
        }
    }
}

public enum TranslationCredentialKey: String, CaseIterable, Sendable {
    case deeplAPIKey
    case googleAPIKey
    case baiduAppID
    case baiduSecret
    case tencentSecretID
    case tencentSecretKey
    case openAIAPIKey
}

public enum TranslationCredentialStore {
    private static let service = "com.lshot.translation"

    public static func load(_ key: TranslationCredentialKey) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key.rawValue,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess,
              let data = result as? Data,
              let str = String(data: data, encoding: .utf8) else {
            return nil
        }
        let trimmed = str.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    public static func save(_ value: String, for key: TranslationCredentialKey) {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            delete(key)
            return
        }
        let encoded = Data(trimmed.utf8)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key.rawValue
        ]
        let attributes: [String: Any] = [
            kSecValueData as String: encoded,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        ]
        let updateStatus = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if updateStatus == errSecItemNotFound {
            var addQuery = query
            addQuery[kSecValueData as String] = encoded
            addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            SecItemAdd(addQuery as CFDictionary, nil)
        }
    }

    public static func delete(_ key: TranslationCredentialKey) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key.rawValue
        ]
        SecItemDelete(query as CFDictionary)
    }

    public static func hasCredentials(
        for engine: TranslationEngineKind,
        openAIBaseURL: String? = nil
    ) -> Bool {
        switch engine {
        case .appleOffline:
            return true
        case .deepL:
            return load(.deeplAPIKey) != nil
        case .google:
            return load(.googleAPIKey) != nil
        case .baidu:
            return load(.baiduAppID) != nil && load(.baiduSecret) != nil
        case .tencent:
            return load(.tencentSecretID) != nil && load(.tencentSecretKey) != nil
        case .openAICompatible:
            if load(.openAIAPIKey) != nil {
                return true
            }
            if let raw = openAIBaseURL, let host = URL(string: raw)?.host?.lowercased(),
               host == "localhost" || host == "127.0.0.1" || host == "::1" {
                return true
            }
            return false
        }
    }
}

public protocol OnlineTranslationProvider: Sendable {
    func translate(texts: [String], to target: SupportedLanguage) async throws -> [String]
}

// MARK: - Pure Request Builders & Parsers (Unit-Testable)

public enum TranslationRequestBuilder {
    // MARK: DeepL

    public static func deepLHost(apiKey: String) -> String {
        apiKey.trimmingCharacters(in: .whitespacesAndNewlines).hasSuffix(":fx")
            ? "api-free.deepl.com"
            : "api.deepl.com"
    }

    public static func makeDeepLRequest(
        texts: [String],
        target: SupportedLanguage,
        apiKey: String
    ) throws -> URLRequest {
        let host = deepLHost(apiKey: apiKey)
        guard let url = URL(string: "https://\(host)/v2/translate") else {
            throw TranslationError.invalidResponse("Invalid DeepL URL")
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("DeepL-Auth-Key \(apiKey)", forHTTPHeaderField: "Authorization")

        struct Body: Encodable {
            let text: [String]
            let target_lang: String
        }
        request.httpBody = try JSONEncoder().encode(
            Body(text: texts, target_lang: TranslationLanguageMapper.deepL(target))
        )
        return request
    }

    public static func parseDeepLResponse(_ data: Data, expectedCount: Int) throws -> [String] {
        struct Item: Decodable { let text: String }
        struct Resp: Decodable { let translations: [Item] }
        let decoded: Resp
        do {
            decoded = try JSONDecoder().decode(Resp.self, from: data)
        } catch {
            throw TranslationError.invalidResponse("Invalid DeepL JSON")
        }
        let values = decoded.translations.map(\.text)
        guard values.count == expectedCount else {
            throw TranslationError.countMismatch(expected: expectedCount, actual: values.count)
        }
        return values
    }

    // MARK: Google Cloud Translation v2

    public static func makeGoogleRequest(
        texts: [String],
        target: SupportedLanguage,
        apiKey: String
    ) throws -> URLRequest {
        let encodedKey = formURLEncode(apiKey)
        guard let url = URL(string: "https://translation.googleapis.com/language/translate/v2?key=\(encodedKey)") else {
            throw TranslationError.invalidResponse("Invalid Google Translate URL")
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")

        struct Body: Encodable {
            let q: [String]
            let target: String
            let format: String
        }
        request.httpBody = try JSONEncoder().encode(
            Body(q: texts, target: TranslationLanguageMapper.google(target), format: "text")
        )
        return request
    }

    public static func parseGoogleResponse(_ data: Data, expectedCount: Int) throws -> [String] {
        struct Item: Decodable { let translatedText: String }
        struct Payload: Decodable { let translations: [Item] }
        struct Resp: Decodable { let data: Payload }
        let decoded: Resp
        do {
            decoded = try JSONDecoder().decode(Resp.self, from: data)
        } catch {
            throw TranslationError.invalidResponse("Invalid Google Translate JSON")
        }
        let values = decoded.data.translations.map { decodeBasicHTMLEntities($0.translatedText) }
        guard values.count == expectedCount else {
            throw TranslationError.countMismatch(expected: expectedCount, actual: values.count)
        }
        return values
    }

    // MARK: Baidu Translate

    public static func baiduSign(appID: String, q: String, salt: String, secret: String) -> String {
        let raw = appID + q + salt + secret
        let digest = Insecure.MD5.hash(data: Data(raw.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    public static func formURLEncode(_ value: String) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        return value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
    }

    public static func makeBaiduRequest(
        texts: [String],
        target: SupportedLanguage,
        appID: String,
        secret: String,
        salt: String? = nil
    ) throws -> URLRequest {
        guard let url = URL(string: "https://fanyi-api.baidu.com/api/trans/vip/translate") else {
            throw TranslationError.invalidResponse("Invalid Baidu Translate URL")
        }
        let sanitized = texts.map {
            $0.replacingOccurrences(of: "\r\n", with: " ")
              .replacingOccurrences(of: "\n", with: " ")
              .replacingOccurrences(of: "\r", with: " ")
        }
        let q = sanitized.joined(separator: "\n")
        let actualSalt = salt ?? String(Int.random(in: 100_000_000...999_999_999))
        let sign = baiduSign(appID: appID, q: q, salt: actualSalt, secret: secret)
        let toCode = TranslationLanguageMapper.baidu(target)

        let pairs: [(String, String)] = [
            ("q", q),
            ("from", "auto"),
            ("to", toCode),
            ("appid", appID),
            ("salt", actualSalt),
            ("sign", sign)
        ]
        let formBody = pairs
            .map { "\($0.0)=\(formURLEncode($0.1))" }
            .joined(separator: "&")

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded; charset=utf-8", forHTTPHeaderField: "Content-Type")
        request.httpBody = Data(formBody.utf8)
        return request
    }

    public static func parseBaiduResponse(_ data: Data, expectedCount: Int) throws -> [String] {
        struct Item: Decodable {
            let src: String
            let dst: String
        }
        struct Resp: Decodable {
            let error_code: String?
            let error_msg: String?
            let trans_result: [Item]?
        }
        let decoded: Resp
        do {
            decoded = try JSONDecoder().decode(Resp.self, from: data)
        } catch {
            throw TranslationError.invalidResponse("Invalid Baidu Translate JSON")
        }
        if let code = decoded.error_code, !code.isEmpty, code != "52000" {
            let msg = decoded.error_msg ?? "Error \(code)"
            throw TranslationError.invalidResponse("Baidu \(code): \(msg)")
        }
        guard let items = decoded.trans_result else {
            throw TranslationError.invalidResponse("Missing Baidu trans_result")
        }
        let values = items.map(\.dst)
        guard values.count == expectedCount else {
            throw TranslationError.countMismatch(expected: expectedCount, actual: values.count)
        }
        return values
    }

    // MARK: Tencent Cloud Machine Translation (TMT) TC3-HMAC-SHA256

    public static func makeTencentRequest(
        texts: [String],
        target: SupportedLanguage,
        secretID: String,
        secretKey: String,
        timestamp: Int64? = nil
    ) throws -> URLRequest {
        let host = "tmt.tencentcloudapi.com"
        let service = "tmt"
        let action = "TextTranslateBatch"
        let version = "2018-03-21"
        let region = "ap-guangzhou"
        let contentType = "application/json; charset=utf-8"

        guard let url = URL(string: "https://\(host)") else {
            throw TranslationError.invalidResponse("Invalid Tencent TMT URL")
        }

        struct Body: Encodable {
            let ProjectId: Int
            let Source: String
            let SourceTextList: [String]
            let Target: String
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let payloadData = try encoder.encode(
            Body(
                ProjectId: 0,
                Source: "auto",
                SourceTextList: texts,
                Target: TranslationLanguageMapper.tencent(target)
            )
        )

        let ts = timestamp ?? Int64(Date().timeIntervalSince1970)
        let dateFormatter = DateFormatter()
        dateFormatter.calendar = Calendar(identifier: .gregorian)
        dateFormatter.locale = Locale(identifier: "en_US_POSIX")
        dateFormatter.timeZone = TimeZone(identifier: "UTC")
        dateFormatter.dateFormat = "yyyy-MM-dd"
        let dateStr = dateFormatter.string(from: Date(timeIntervalSince1970: TimeInterval(ts)))

        let hashedPayload = sha256Hex(payloadData)
        let canonicalHeaders = "content-type:\(contentType)\nhost:\(host)\nx-tc-action:\(action.lowercased())\n"
        let signedHeaders = "content-type;host;x-tc-action"
        let canonicalRequest = "POST\n/\n\n\(canonicalHeaders)\n\(signedHeaders)\n\(hashedPayload)"
        let credentialScope = "\(dateStr)/\(service)/tc3_request"
        let hashedCanonical = sha256Hex(Data(canonicalRequest.utf8))
        let stringToSign = "TC3-HMAC-SHA256\n\(ts)\n\(credentialScope)\n\(hashedCanonical)"

        let secretDate = hmacSHA256(key: Data(("TC3" + secretKey).utf8), message: Data(dateStr.utf8))
        let secretService = hmacSHA256(key: secretDate, message: Data(service.utf8))
        let secretSigning = hmacSHA256(key: secretService, message: Data("tc3_request".utf8))
        let signature = hexString(hmacSHA256(key: secretSigning, message: Data(stringToSign.utf8)))
        let authorization = "TC3-HMAC-SHA256 Credential=\(secretID)/\(credentialScope), SignedHeaders=\(signedHeaders), Signature=\(signature)"

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue(contentType, forHTTPHeaderField: "Content-Type")
        request.setValue(host, forHTTPHeaderField: "Host")
        request.setValue(action, forHTTPHeaderField: "X-TC-Action")
        request.setValue(version, forHTTPHeaderField: "X-TC-Version")
        request.setValue(String(ts), forHTTPHeaderField: "X-TC-Timestamp")
        request.setValue(region, forHTTPHeaderField: "X-TC-Region")
        request.setValue(authorization, forHTTPHeaderField: "Authorization")
        request.httpBody = payloadData
        return request
    }

    public static func parseTencentResponse(_ data: Data, expectedCount: Int) throws -> [String] {
        struct ErrorObj: Decodable {
            let Code: String
            let Message: String
        }
        struct Inner: Decodable {
            let TargetTextList: [String]?
            let Error: ErrorObj?
        }
        struct Resp: Decodable {
            let Response: Inner
        }
        let decoded: Resp
        do {
            decoded = try JSONDecoder().decode(Resp.self, from: data)
        } catch {
            throw TranslationError.invalidResponse("Invalid Tencent TMT JSON")
        }
        if let err = decoded.Response.Error {
            throw TranslationError.invalidResponse("\(err.Code): \(err.Message)")
        }
        guard let list = decoded.Response.TargetTextList else {
            throw TranslationError.invalidResponse("Missing Tencent TargetTextList")
        }
        guard list.count == expectedCount else {
            throw TranslationError.countMismatch(expected: expectedCount, actual: list.count)
        }
        return list
    }

    // MARK: OpenAI-Compatible LLM

    public static func makeOpenAIRequest(
        texts: [String],
        target: SupportedLanguage,
        baseURL: String,
        model: String,
        apiKey: String
    ) throws -> URLRequest {
        var trimmedBase = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        while trimmedBase.hasSuffix("/") {
            trimmedBase.removeLast()
        }
        let endpoint = trimmedBase.hasSuffix("/chat/completions")
            ? trimmedBase
            : "\(trimmedBase)/chat/completions"

        guard let url = URL(string: endpoint),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else {
            throw TranslationError.invalidResponse("Invalid OpenAI Base URL")
        }

        let targetName = TranslationLanguageMapper.englishName(target)
        let systemPrompt = """
        You are a professional translator. Translate each string in the user's JSON array into \(targetName). \
        Return ONLY a valid JSON array of translated strings with the exact same number of elements and order. \
        Do not include explanations or extra text.
        """

        let inputJSON = String(data: try JSONEncoder().encode(texts), encoding: .utf8) ?? "[]"

        struct Message: Encodable {
            let role: String
            let content: String
        }
        struct Body: Encodable {
            let model: String
            let temperature: Double
            let messages: [Message]
        }

        let trimmedModel = model.trimmingCharacters(in: .whitespacesAndNewlines)
        let activeModel = trimmedModel.isEmpty ? "gpt-4o-mini" : trimmedModel

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let trimmedKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedKey.isEmpty {
            request.setValue("Bearer \(trimmedKey)", forHTTPHeaderField: "Authorization")
        }
        request.httpBody = try JSONEncoder().encode(
            Body(
                model: activeModel,
                temperature: 0.1,
                messages: [
                    Message(role: "system", content: systemPrompt),
                    Message(role: "user", content: inputJSON)
                ]
            )
        )
        return request
    }

    public static func parseOpenAIContent(_ content: String, expectedCount: Int) throws -> [String] {
        guard let start = content.firstIndex(of: "["),
              let end = content.lastIndex(of: "]"),
              start <= end else {
            throw TranslationError.invalidResponse("OpenAI response did not contain a JSON array")
        }
        let slice = String(content[start...end])
        guard let data = slice.data(using: .utf8) else {
            throw TranslationError.invalidResponse("Invalid UTF-8 in OpenAI response")
        }
        let list: [String]
        do {
            list = try JSONDecoder().decode([String].self, from: data)
        } catch {
            throw TranslationError.invalidResponse("Failed to decode JSON string array from LLM output")
        }
        guard list.count == expectedCount else {
            throw TranslationError.countMismatch(expected: expectedCount, actual: list.count)
        }
        return list
    }

    public static func parseOpenAIResponse(_ data: Data, expectedCount: Int) throws -> [String] {
        struct Msg: Decodable { let content: String? }
        struct Choice: Decodable { let message: Msg }
        struct Resp: Decodable { let choices: [Choice] }
        let decoded: Resp
        do {
            decoded = try JSONDecoder().decode(Resp.self, from: data)
        } catch {
            throw TranslationError.invalidResponse("Invalid OpenAI chat completion JSON")
        }
        guard let content = decoded.choices.first?.message.content else {
            throw TranslationError.invalidResponse("Empty OpenAI choices")
        }
        return try parseOpenAIContent(content, expectedCount: expectedCount)
    }

    // MARK: Crypto & Text Helpers

    private static func sha256Hex(_ data: Data) -> String {
        let digest = SHA256.hash(data: data)
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    private static func hmacSHA256(key: Data, message: Data) -> Data {
        let symKey = SymmetricKey(data: key)
        let mac = HMAC<SHA256>.authenticationCode(for: message, using: symKey)
        return Data(mac)
    }

    private static func hexString(_ data: Data) -> String {
        data.map { String(format: "%02x", $0) }.joined()
    }

    private static func decodeBasicHTMLEntities(_ text: String) -> String {
        text
            .replacingOccurrences(of: "&amp;", with: "&")
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&#39;", with: "'")
            .replacingOccurrences(of: "&apos;", with: "'")
    }
}

// MARK: - Concrete HTTP Providers & Factory

private enum TranslationHTTPTransport {
    static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 20
        config.timeoutIntervalForResource = 25
        config.httpShouldSetCookies = false
        return URLSession(configuration: config)
    }()

    static func send(_ request: URLRequest) async throws -> Data {
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw TranslationError.invalidResponse("Non-HTTP response")
        }
        guard (200..<300).contains(http.statusCode) else {
            let bodySnippet = String(data: data.prefix(240), encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            throw TranslationError.http(http.statusCode, bodySnippet)
        }
        return data
    }
}

private struct DeepLProvider: OnlineTranslationProvider {
    let apiKey: String

    func translate(texts: [String], to target: SupportedLanguage) async throws -> [String] {
        guard !texts.isEmpty else { return [] }
        let req = try TranslationRequestBuilder.makeDeepLRequest(texts: texts, target: target, apiKey: apiKey)
        let data = try await TranslationHTTPTransport.send(req)
        return try TranslationRequestBuilder.parseDeepLResponse(data, expectedCount: texts.count)
    }
}

private struct GoogleTranslateProvider: OnlineTranslationProvider {
    let apiKey: String

    func translate(texts: [String], to target: SupportedLanguage) async throws -> [String] {
        guard !texts.isEmpty else { return [] }
        let req = try TranslationRequestBuilder.makeGoogleRequest(texts: texts, target: target, apiKey: apiKey)
        let data = try await TranslationHTTPTransport.send(req)
        return try TranslationRequestBuilder.parseGoogleResponse(data, expectedCount: texts.count)
    }
}

private struct BaiduTranslateProvider: OnlineTranslationProvider {
    let appID: String
    let secret: String

    func translate(texts: [String], to target: SupportedLanguage) async throws -> [String] {
        guard !texts.isEmpty else { return [] }
        let req = try TranslationRequestBuilder.makeBaiduRequest(
            texts: texts,
            target: target,
            appID: appID,
            secret: secret
        )
        let data = try await TranslationHTTPTransport.send(req)
        return try TranslationRequestBuilder.parseBaiduResponse(data, expectedCount: texts.count)
    }
}

private struct TencentTranslateProvider: OnlineTranslationProvider {
    let secretID: String
    let secretKey: String

    func translate(texts: [String], to target: SupportedLanguage) async throws -> [String] {
        guard !texts.isEmpty else { return [] }
        let req = try TranslationRequestBuilder.makeTencentRequest(
            texts: texts,
            target: target,
            secretID: secretID,
            secretKey: secretKey
        )
        let data = try await TranslationHTTPTransport.send(req)
        return try TranslationRequestBuilder.parseTencentResponse(data, expectedCount: texts.count)
    }
}

private struct OpenAICompatibleProvider: OnlineTranslationProvider {
    let baseURL: String
    let model: String
    let apiKey: String

    func translate(texts: [String], to target: SupportedLanguage) async throws -> [String] {
        guard !texts.isEmpty else { return [] }
        let req = try TranslationRequestBuilder.makeOpenAIRequest(
            texts: texts,
            target: target,
            baseURL: baseURL,
            model: model,
            apiKey: apiKey
        )
        let data = try await TranslationHTTPTransport.send(req)
        return try TranslationRequestBuilder.parseOpenAIResponse(data, expectedCount: texts.count)
    }
}

public enum OnlineTranslationProviderFactory {
    public static func make(
        _ engine: TranslationEngineKind,
        openAIBaseURL: String,
        openAIModel: String
    ) throws -> OnlineTranslationProvider {
        switch engine {
        case .appleOffline:
            throw TranslationError.invalidResponse("Apple Offline runs on-device via Translation.framework")
        case .deepL:
            guard let key = TranslationCredentialStore.load(.deeplAPIKey) else {
                throw TranslationError.missingCredentials(.deepL)
            }
            return DeepLProvider(apiKey: key)
        case .google:
            guard let key = TranslationCredentialStore.load(.googleAPIKey) else {
                throw TranslationError.missingCredentials(.google)
            }
            return GoogleTranslateProvider(apiKey: key)
        case .baidu:
            guard let appID = TranslationCredentialStore.load(.baiduAppID),
                  let secret = TranslationCredentialStore.load(.baiduSecret) else {
                throw TranslationError.missingCredentials(.baidu)
            }
            return BaiduTranslateProvider(appID: appID, secret: secret)
        case .tencent:
            guard let sid = TranslationCredentialStore.load(.tencentSecretID),
                  let skey = TranslationCredentialStore.load(.tencentSecretKey) else {
                throw TranslationError.missingCredentials(.tencent)
            }
            return TencentTranslateProvider(secretID: sid, secretKey: skey)
        case .openAICompatible:
            let key = TranslationCredentialStore.load(.openAIAPIKey) ?? ""
            let isLocalHost: Bool = {
                guard let host = URL(string: openAIBaseURL)?.host?.lowercased() else { return false }
                return host == "localhost" || host == "127.0.0.1" || host == "::1"
            }()
            guard !key.isEmpty || isLocalHost else {
                throw TranslationError.missingCredentials(.openAICompatible)
            }
            return OpenAICompatibleProvider(baseURL: openAIBaseURL, model: openAIModel, apiKey: key)
        }
    }
}
