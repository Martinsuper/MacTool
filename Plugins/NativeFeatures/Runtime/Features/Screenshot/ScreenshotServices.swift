#if MACTOOL_FEATURE_SCREENSHOT || MACTOOL_UI_TEST_HOST
import AppKit
import CryptoKit
import Foundation
import Vision

final class ScreenshotHTTP: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    static let shared = ScreenshotHTTP()

    private lazy var session: URLSession = {
        let settings = URLSessionConfiguration.ephemeral
        settings.timeoutIntervalForRequest = 50
        settings.timeoutIntervalForResource = 110
        return URLSession(configuration: settings, delegate: self, delegateQueue: nil)
    }()

    private let sessionLock = NSLock()

    private func networkSession() -> URLSession {
        sessionLock.lock()
        defer { sessionLock.unlock() }
        return session
    }

    static func endpoint(_ address: String) throws -> URL {
        guard let url = URL(string: address.trimmingCharacters(in: .whitespacesAndNewlines)),
              let host = url.host?.lowercased(), url.user == nil, url.password == nil, url.fragment == nil,
              url.scheme == "https" || (url.scheme == "http" && ["localhost", "127.0.0.1", "::1", "[::1]"].contains(host)) else {
            throw CaptureError.configuration
        }
        return url
    }

    func send(_ url: URL, method: String = "POST", headers: [String: String], body: Data,
              progress: (@Sendable (Double) -> Void)? = nil) async throws -> Data {
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.httpBody = body
        for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
        let result: (Data, URLResponse)
        do {
            if let progress {
                result = try await networkSession().upload(for: request, from: body,
                                                          delegate: UploadProgressDelegate(progress))
            } else {
                result = try await networkSession().data(for: request)
            }
        } catch is CancellationError { throw CancellationError() }
        catch let error as URLError where error.code == .cancelled { throw CancellationError() }
        catch { throw CaptureError.offline }
        guard let response = result.1 as? HTTPURLResponse else { throw CaptureError.offline }
        guard (200...299).contains(response.statusCode) else { throw CaptureError.response(response.statusCode) }
        return result.0
    }

    func json(_ url: URL, headers: [String: String] = [:], payload: [String: Any]) async throws -> [String: Any] {
        let fields = ["Content-Type": "application/json"].merging(headers) { _, new in new }
        let result = try await send(url, headers: fields, body: JSONSerialization.data(withJSONObject: payload))
        return try Self.object(result)
    }

    static func object(_ data: Data) throws -> [String: Any] {
        guard let value = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw CaptureError.unavailable
        }
        return value
    }

    static func form(_ values: [String: String]) -> Data {
        let body = values.keys.sorted().map { key in
            encode(key) + "=" + encode(values[key] ?? "")
        }.joined(separator: "&")
        return Data(body.utf8)
    }

    static func encode(_ string: String) -> String {
        let harmless = Set("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~".utf8)
        return string.utf8.map { harmless.contains($0) ? String(UnicodeScalar($0)) : String(format: "%%%02X", $0) }.joined()
    }

    static func query(_ url: URL, _ parameters: [URLQueryItem]) throws -> URL {
        guard var pieces = URLComponents(url: url, resolvingAgainstBaseURL: false) else { throw CaptureError.configuration }
        pieces.queryItems = (pieces.queryItems ?? []) + parameters
        guard let result = pieces.url else { throw CaptureError.configuration }
        return result
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        // A redirect can otherwise move screenshot data or credentials to an unexpected service.
        completionHandler(nil)
    }

    static func sha256(_ data: Data) -> String { hex(SHA256.hash(data: data)) }

    static func hmac256(_ key: Data, _ message: String) -> Data {
        Data(HMAC<SHA256>.authenticationCode(for: Data(message.utf8), using: SymmetricKey(data: key)))
    }

    static func hmacSHA1(_ key: String, _ message: String) -> Data {
        Data(HMAC<Insecure.SHA1>.authenticationCode(for: Data(message.utf8), using: SymmetricKey(data: Data(key.utf8))))
    }

    static func hex<S: Sequence>(_ bytes: S) -> String where S.Element == UInt8 {
        bytes.map { String(format: "%02x", $0) }.joined()
    }

    static func date(_ now: Date, format: String) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = format
        return formatter.string(from: now)
    }
}

/// Reports upload body bytes to a caller-supplied handler for each task.
private final class UploadProgressDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private let update: @Sendable (Double) -> Void
    private let lock = NSLock()
    private var lastFraction = -1.0
    private var lastReport = Date.distantPast

    init(_ update: @escaping @Sendable (Double) -> Void) {
        self.update = update
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didSendBodyData bytesSent: Int64,
                    totalBytesSent: Int64, totalBytesExpectedToSend: Int64) {
        guard totalBytesExpectedToSend > 0 else { return }
        let fraction = min(1, Double(totalBytesSent) / Double(totalBytesExpectedToSend))
        let now = Date()
        lock.lock()
        // Throttle to 2% steps or 100ms, but always report completion.
        let report = fraction >= 1 || fraction - lastFraction >= 0.02
            || now.timeIntervalSince(lastReport) >= 0.1
        if report {
            lastFraction = fraction
            lastReport = now
        }
        lock.unlock()
        guard report else { return }
        update(fraction)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

enum ScreenshotOCR: String, CaseIterable, Identifiable {
    case apple, baidu, tencent, google, azure, ocrSpace, openAICompatible, ollama
    var id: Self { self }

    var label: String {
        switch self {
        case .apple: "本地识别（Apple Vision）"
        case .baidu: "百度 OCR"
        case .tencent: "腾讯云 OCR"
        case .google: "Google Cloud Vision"
        case .azure: "Azure AI Vision"
        case .ocrSpace: "OCR.space"
        case .openAICompatible: "OpenAI 兼容视觉模型"
        case .ollama: "Ollama"
        }
    }

    var defaultAddress: String {
        switch self {
        case .openAICompatible: "https://api.openai.com/v1/chat/completions"
        case .ollama: "http://localhost:11434/api/chat"
        default: ""
        }
    }

    var settings: SecureProviderSettings {
        .init(key: "ocr.\(rawValue).config", secretFields: ["apiKey", "secretKey"])
    }

    static var selected: Self {
        Self(rawValue: UserDefaults.standard.string(forKey: "ocr.provider") ?? "") ?? .apple
    }
}

enum ScreenshotTranslation: String, CaseIterable, Identifiable {
    case apple, openai, deepseek, claude, deepl, deeplx, custom
    var id: Self { self }

    var label: String {
        switch self {
        case .apple: "Apple 翻译"
        case .openai: "OpenAI"
        case .deepseek: "DeepSeek"
        case .claude: "Claude"
        case .deepl: "DeepL"
        case .deeplx: "DeepLX"
        case .custom: "自定义翻译接口"
        }
    }

    var settings: SecureProviderSettings {
        .init(key: "translation.\(rawValue).config", secretFields: ["apiKey"])
    }

    var defaultAddress: String {
        switch self {
        case .openai: "https://api.openai.com/v1/chat/completions"
        case .deepseek: "https://api.deepseek.com/chat/completions"
        case .claude: "https://api.anthropic.com/v1/messages"
        case .deepl: "https://api-free.deepl.com/v2/translate"
        case .deeplx: "https://api.deeplx.org/{{apiKey}}/translate"
        default: ""
        }
    }

    var defaultModel: String {
        switch self {
        case .openai: "gpt-4o-mini"
        case .deepseek: "deepseek-chat"
        case .claude: "claude-sonnet-4-6"
        default: ""
        }
    }

    var enabled: Bool {
        if self == .apple {
            if #available(macOS 15, *) { return true }
            return false
        }
        return UserDefaults.standard.bool(forKey: "translation.\(rawValue).enabled")
    }
}

enum ScreenshotServices {
    static func recognize(_ image: CGImage) async throws -> String {
        let provider = ScreenshotOCR.selected
        let result: String
        if provider == .apple {
            result = try await Task.detached(priority: .userInitiated) {
                let request = VNRecognizeTextRequest()
                request.recognitionLevel = .accurate
                request.usesLanguageCorrection = true
                request.automaticallyDetectsLanguage = true
                try VNImageRequestHandler(cgImage: image).perform([request])
                return (request.results ?? []).compactMap { $0.topCandidates(1).first?.string }.joined(separator: "\n")
            }.value
        } else {
            let configuration = try provider.settings.load() ?? [:]
            let data = try CaptureFiles.data(image, format: .jpeg)
            result = try await cloudOCR(data, provider: provider, config: configuration)
        }
        try Task.checkCancellation()
        let trimmed = result.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw CaptureError.noText }
        return trimmed
    }

    static func detectCodes(_ image: CGImage) async throws -> String {
        let codes = try await Task.detached(priority: .userInitiated) {
            let request = VNDetectBarcodesRequest()
            request.symbologies = [.qr]
            try VNImageRequestHandler(cgImage: image).perform([request])
            return (request.results ?? []).compactMap(\.payloadStringValue)
        }.value
        try Task.checkCancellation()
        guard !codes.isEmpty else { throw CaptureError.noQRCode }
        return codes.joined(separator: "\n")
    }

    private static func cloudOCR(_ data: Data, provider: ScreenshotOCR, config: [String: String]) async throws -> String {
        let apiKey = config["apiKey", default: ""]
        let secret = config["secretKey", default: ""]
        let encoded = data.base64EncodedString()
        let http = ScreenshotHTTP.shared
        switch provider {
        case .apple:
            throw CaptureError.unavailable
        case .openAICompatible, .ollama:
            let url = try ScreenshotHTTP.endpoint(value(config, "endpoint", fallback: provider.defaultAddress))
            let model = config["model", default: ""]
            guard !model.isEmpty else { throw CaptureError.configuration }
            let prompt = "Transcribe all visible text in this image. Preserve line breaks. Return only the transcription."
            var headers: [String: String] = [:]
            if !apiKey.isEmpty { headers["Authorization"] = "Bearer \(apiKey)" }
            if provider == .ollama {
                let result = try await http.json(url, headers: headers, payload: [
                    "model": model, "stream": false, "messages": [["role": "user", "content": prompt, "images": [encoded]]]
                ])
                return (result["message"] as? [String: Any])?["content"] as? String ?? ""
            }
            let result = try await http.json(url, headers: headers, payload: [
                "model": model,
                "messages": [["role": "user", "content": [
                    ["type": "text", "text": prompt],
                    ["type": "image_url", "image_url": ["url": "data:image/jpeg;base64,\(encoded)"]]
                ]]]
            ])
            return chatText(result)
        case .google:
            guard !apiKey.isEmpty else { throw CaptureError.configuration }
            let url = try ScreenshotHTTP.endpoint("https://vision.googleapis.com/v1/images:annotate")
            let result = try await http.json(url, headers: ["X-Goog-Api-Key": apiKey], payload: [
                "requests": [["image": ["content": encoded], "features": [["type": "DOCUMENT_TEXT_DETECTION"]]]]
            ])
            let first = (result["responses"] as? [[String: Any]])?.first
            if first?["error"] != nil { throw CaptureError.unavailable }
            return (first?["fullTextAnnotation"] as? [String: Any])?["text"] as? String ?? ""
        case .ocrSpace:
            guard !apiKey.isEmpty else { throw CaptureError.configuration }
            let url = try ScreenshotHTTP.endpoint("https://api.ocr.space/parse/image")
            let response = try await http.send(url, headers: ["Content-Type": "application/x-www-form-urlencoded", "apikey": apiKey],
                                               body: ScreenshotHTTP.form(["base64Image": "data:image/jpeg;base64,\(encoded)", "OCREngine": "2"]))
            let result = try ScreenshotHTTP.object(response)
            if result["IsErroredOnProcessing"] as? Bool == true { throw CaptureError.unavailable }
            return (result["ParsedResults"] as? [[String: Any]] ?? []).compactMap { $0["ParsedText"] as? String }.joined(separator: "\n")
        case .azure:
            guard !apiKey.isEmpty else { throw CaptureError.configuration }
            let configured = try ScreenshotHTTP.endpoint(config["endpoint", default: ""])
            let url = configured.path.contains("imageanalysis:analyze") ? configured :
                try ScreenshotHTTP.query(configured.appending(path: "computervision/imageanalysis:analyze"), [
                    .init(name: "api-version", value: "2024-02-01"), .init(name: "features", value: "read")
                ])
            let response = try await http.send(url, headers: ["Ocp-Apim-Subscription-Key": apiKey, "Content-Type": "application/octet-stream"], body: data)
            let result = try ScreenshotHTTP.object(response)
            let blocks = (result["readResult"] as? [String: Any])?["blocks"] as? [[String: Any]] ?? []
            return blocks.flatMap { $0["lines"] as? [[String: Any]] ?? [] }.compactMap { $0["text"] as? String }.joined(separator: "\n")
        case .baidu:
            guard !apiKey.isEmpty, !secret.isEmpty else { throw CaptureError.configuration }
            let tokenURL = try ScreenshotHTTP.endpoint("https://aip.baidubce.com/oauth/2.0/token")
            let form = ["Content-Type": "application/x-www-form-urlencoded"]
            let tokenResult = try await http.send(tokenURL, headers: form, body: ScreenshotHTTP.form([
                "grant_type": "client_credentials", "client_id": apiKey, "client_secret": secret
            ]))
            guard let token = try ScreenshotHTTP.object(tokenResult)["access_token"] as? String else { throw CaptureError.configuration }
            let endpoint = try ScreenshotHTTP.endpoint("https://aip.baidubce.com/rest/2.0/ocr/v1/accurate_basic")
            let url = try ScreenshotHTTP.query(endpoint, [.init(name: "access_token", value: token)])
            let response = try await http.send(url, headers: form, body: ScreenshotHTTP.form(["image": encoded, "detect_direction": "true"]))
            let result = try ScreenshotHTTP.object(response)
            if result["error_code"] != nil { throw CaptureError.unavailable }
            return (result["words_result"] as? [[String: Any]] ?? []).compactMap { $0["words"] as? String }.joined(separator: "\n")
        case .tencent:
            return try await tencentOCR(encoded, key: apiKey, secret: secret, region: value(config, "region", fallback: "ap-guangzhou"))
        }
    }

    private static func tencentOCR(_ encoded: String, key: String, secret: String, region: String) async throws -> String {
        guard !key.isEmpty, !secret.isEmpty else { throw CaptureError.configuration }
        let now = Date()
        let timestamp = String(Int(now.timeIntervalSince1970))
        let date = ScreenshotHTTP.date(now, format: "yyyy-MM-dd")
        let mime = "application/json; charset=utf-8"
        let host = "ocr.tencentcloudapi.com"
        let payload = try JSONSerialization.data(withJSONObject: ["ImageBase64": encoded])
        let canonical = "POST\n/\n\ncontent-type:\(mime)\nhost:\(host)\n\ncontent-type;host\n\(ScreenshotHTTP.sha256(payload))"
        let scope = "\(date)/ocr/tc3_request"
        let sign = "TC3-HMAC-SHA256\n\(timestamp)\n\(scope)\n\(ScreenshotHTTP.sha256(Data(canonical.utf8)))"
        let dayKey = ScreenshotHTTP.hmac256(Data(("TC3" + secret).utf8), date)
        let serviceKey = ScreenshotHTTP.hmac256(dayKey, "ocr")
        let requestKey = ScreenshotHTTP.hmac256(serviceKey, "tc3_request")
        let signature = ScreenshotHTTP.hex(ScreenshotHTTP.hmac256(requestKey, sign))
        let url = try ScreenshotHTTP.endpoint("https://\(host)")
        let response = try await ScreenshotHTTP.shared.send(url, headers: [
            "Content-Type": mime, "X-TC-Action": "GeneralBasicOCR", "X-TC-Version": "2018-11-19",
            "X-TC-Timestamp": timestamp, "X-TC-Region": region,
            "Authorization": "TC3-HMAC-SHA256 Credential=\(key)/\(scope), SignedHeaders=content-type;host, Signature=\(signature)"
        ], body: payload)
        let result = try ScreenshotHTTP.object(response)["Response"] as? [String: Any]
        if result?["Error"] != nil { throw CaptureError.unavailable }
        return (result?["TextDetections"] as? [[String: Any]] ?? []).compactMap { $0["DetectedText"] as? String }.joined(separator: "\n")
    }

    static func translate(_ text: String, into language: String, provider: ScreenshotTranslation) async throws -> String {
        guard provider != .apple, provider.enabled else { throw CaptureError.unavailable }
        let config = try provider.settings.load() ?? [:]
        let key = config["apiKey", default: ""]
        if provider != .custom && key.isEmpty { throw CaptureError.configuration }
        let template = value(config, "endpoint", fallback: provider.defaultAddress)
        let endpoint = template.replacingOccurrences(of: "{{apiKey}}", with: ScreenshotHTTP.encode(key))
        let url = try ScreenshotHTTP.endpoint(endpoint)
        let http = ScreenshotHTTP.shared
        let prompt = "Translate the user's text into language \(language). Preserve formatting. Output the translation only."
        let result: String
        switch provider {
        case .apple:
            throw CaptureError.unavailable
        case .deepl:
            let response = try await http.json(url, headers: ["Authorization": "DeepL-Auth-Key \(key)"],
                                                payload: ["text": [text], "target_lang": language.uppercased()])
            result = (response["translations"] as? [[String: Any]])?.first?["text"] as? String ?? ""
        case .deeplx:
            var headers: [String: String] = [:]
            if !template.contains("{{apiKey}}") {
                headers["Authorization"] = "Bearer \(key)"
            }
            let response = try await http.json(url, headers: headers, payload: ["text": text, "source_lang": "auto", "target_lang": language.uppercased()])
            result = response["data"] as? String ?? ""
        case .claude:
            let response = try await http.json(url, headers: ["x-api-key": key, "anthropic-version": "2023-06-01"], payload: [
                "model": value(config, "model", fallback: provider.defaultModel), "system": prompt, "max_tokens": 3500,
                "messages": [["role": "user", "content": text]]
            ])
            result = (response["content"] as? [[String: Any]] ?? []).compactMap { $0["text"] as? String }.joined()
        case .openai, .deepseek, .custom:
            let headers = key.isEmpty ? [:] : ["Authorization": "Bearer \(key)"]
            let response = try await http.json(url, headers: headers, payload: [
                "model": value(config, "model", fallback: provider.defaultModel),
                "messages": [["role": "system", "content": prompt], ["role": "user", "content": text]]
            ])
            result = chatText(response)
        }
        guard !result.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw CaptureError.unavailable }
        return result
    }

    static func value(_ config: [String: String], _ key: String, fallback: String = "") -> String {
        let current = (config[key] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return current.isEmpty ? fallback : current
    }

    private static func chatText(_ response: [String: Any]) -> String {
        let first = (response["choices"] as? [[String: Any]])?.first
        return (first?["message"] as? [String: Any])?["content"] as? String ?? ""
    }
}

#endif
