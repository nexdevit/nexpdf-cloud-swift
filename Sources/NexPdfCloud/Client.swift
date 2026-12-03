import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// The client version, sent in the `User-Agent` header.
public let nexPdfCloudVersion = "1.1.1"

private let userAgent = "nexpdf-cloud-swift/1.1.1"

/// A file input: a path on disk, bytes with a file name, or a URL the server downloads.
public enum CloudFile: Sendable, Equatable {
    /// A file read from disk when the request is made, sent under its base name.
    case path(String)
    /// A file held in memory, sent under the given name.
    case bytes(Data, name: String)
    /// A file the server downloads. It is not fetched by the client: it is sent as the text field
    /// `<name>_url` (for example `document_url`). Only `http` and `https` URLs are accepted;
    /// others throw `invalid_request` before any request.
    case url(String)

    /// The file name sent in the multipart body (empty for a URL input).
    public var name: String {
        switch self {
        case .path(let p): return URL(fileURLWithPath: p).lastPathComponent
        case .bytes(_, let name): return name
        case .url: return ""
        }
    }

    func read() throws -> Data {
        switch self {
        case .bytes(let data, _): return data
        case .url(let u):
            throw NexPdfCloudError(code: "invalid_request", message: "\(u) is sent as a URL, not read")
        case .path(let p):
            do {
                return try Data(contentsOf: URL(fileURLWithPath: p))
            } catch {
                throw NexPdfCloudError(code: "invalid_request", message: "cannot read \(p): \(error.localizedDescription)")
            }
        }
    }
}

/// A successful API answer.
public struct CloudResult: Sendable {
    /// The response body (the produced file).
    public let data: Data
    /// The `Content-Type` header.
    public let contentType: String
    /// The `x-nexpdf-units` header (0 when absent).
    public let units: Int
    /// The `x-request-id` header.
    public let requestID: String
    /// The HTTP status of the answer.
    let httpStatus: Int

    init(data: Data, contentType: String, units: Int, requestID: String, httpStatus: Int = 200) {
        self.data = data
        self.contentType = contentType
        self.units = units
        self.requestID = requestID
        self.httpStatus = httpStatus
    }

    /// The response body (same as `data`).
    public var bytes: Data { data }

    /// The body decoded as UTF-8: Markdown, HTML and JSON outputs.
    public var text: String { String(decoding: data, as: UTF8.self) }

    /// Writes the bytes to `path`.
    public func save(to path: String) throws {
        try data.write(to: URL(fileURLWithPath: path))
    }
}

/// The answer of `GET /v1/health`.
public struct Health: Sendable, Decodable, Equatable {
    public let ok: Bool
    public let version: String
}

/// The single error type of the client.
public struct NexPdfCloudError: Error, Sendable, CustomStringConvertible, LocalizedError {
    /// HTTP status, 0 for client-side and network errors.
    public let status: Int
    /// The API's `error.code`, or `missing_api_key`, `invalid_request` (client-side checks),
    /// `network` (connection failures, timeouts), `timeout` (`waitForJob`), or `http_<status>`
    /// for a non-JSON error body.
    public let code: String
    /// A human-readable description.
    public let message: String
    /// From the body's `request_id` or the `x-request-id` header.
    public let requestID: String?
    /// Seconds from the `Retry-After` header, when the response had one.
    public let retryAfter: Double?

    public init(status: Int = 0, code: String, message: String, requestID: String? = nil, retryAfter: Double? = nil) {
        self.status = status
        self.code = code
        self.message = message
        self.requestID = requestID
        self.retryAfter = retryAfter
    }

    public var description: String {
        var s = "nexpdf cloud: \(code)"
        if status != 0 { s += " (HTTP \(status))" }
        if !message.isEmpty { s += ": \(message)" }
        if let id = requestID { s += " [\(id)]" }
        return s
    }

    public var errorDescription: String? { description }
}

/// A NexPDF Cloud client. Safe to share between tasks.
public final class Client: Sendable {
    /// The base URL in use (no trailing `/`).
    public let baseURL: String
    /// Retries after the first attempt.
    public let maxRetries: Int
    /// Timeout of a whole request, in seconds.
    public let timeout: TimeInterval
    private let apiKey: String
    private let session: URLSession

    /// Creates a client.
    /// - Parameters:
    ///   - apiKey: defaults to `NEXPDF_API_KEY`. Missing or empty throws `missing_api_key`.
    ///   - baseURL: defaults to `NEXPDF_API_BASE`, else `https://api.nexpdf.dev`.
    ///   - timeout: seconds for a whole request (default 300).
    ///   - maxRetries: retries after the first attempt (default 2).
    ///   - session: a custom `URLSession`.
    public init(apiKey: String? = nil, baseURL: String? = nil, timeout: TimeInterval = 300,
                maxRetries: Int = 2, session: URLSession? = nil) throws {
        let env = ProcessInfo.processInfo.environment
        func nonEmpty(_ s: String?) -> String? { (s?.isEmpty ?? true) ? nil : s }
        guard let key = nonEmpty(apiKey) ?? nonEmpty(env["NEXPDF_API_KEY"]) else {
            throw NexPdfCloudError(code: "missing_api_key", message: "no API key: pass apiKey or set NEXPDF_API_KEY")
        }
        var base = nonEmpty(baseURL) ?? nonEmpty(env["NEXPDF_API_BASE"]) ?? "https://api.nexpdf.dev"
        while base.hasSuffix("/") { base.removeLast() }
        self.apiKey = key
        self.baseURL = base
        self.timeout = timeout
        self.maxRetries = max(0, maxRetries)
        if let session {
            self.session = session
        } else {
            let config = URLSessionConfiguration.ephemeral
            config.timeoutIntervalForRequest = timeout
            config.timeoutIntervalForResource = timeout
            config.requestCachePolicy = .reloadIgnoringLocalCacheData
            self.session = URLSession(configuration: config)
        }
    }

    // MARK: Methods

    /// Checks the service. Sends no key.
    public func health() async throws -> Health {
        let res = try await request("GET", "/v1/health", auth: false)
        do {
            return try JSONDecoder().decode(Health.self, from: res.data)
        } catch {
            throw NexPdfCloudError(status: res.httpStatus, code: "http_\(res.httpStatus)", message: "health answer is not JSON",
                                   requestID: res.requestID.isEmpty ? nil : res.requestID)
        }
    }

    /// Runs a `/v1/build` pipeline with a plain dictionary (serialised with `JSONSerialization`).
    public func build(_ instructions: [String: Any], files: [String: CloudFile]) async throws -> CloudResult {
        try await build(json: try jsonText(instructions, what: "instructions"), files: files)
    }

    /// Runs a `/v1/build` pipeline with the `Instructions` builder or any `Encodable` value.
    public func build<T: Encodable>(_ instructions: T, files: [String: CloudFile]) async throws -> CloudResult {
        try await build(json: try encodableText(instructions, what: "instructions"), files: files)
    }

    private func build(json: String, files: [String: CloudFile]) async throws -> CloudResult {
        try await post("/v1/build", buildFields(json: json, files: files))
    }

    /// Each file under its name (sorted), then the instructions as JSON text.
    private func buildFields(json: String, files: [String: CloudFile]) -> [Field] {
        var fields: [Field] = files.keys.sorted().map { .file($0, files[$0]!) }
        fields.append(.text("instructions", json))
        return fields
    }

    /// Converts an Office, HTML or image file to PDF.
    public func convertToPDF(_ document: CloudFile) async throws -> CloudResult {
        try await post("/v1/convert/pdf", [.file("document", document)])
    }

    /// Adds a searchable text layer. `languages` is like `"eng+por"`.
    public func ocr(_ document: CloudFile, languages: String? = nil) async throws -> CloudResult {
        var fields: [Field] = [.file("document", document)]
        if let languages { fields.append(.text("languages", languages)) }
        return try await post("/v1/ocr", fields)
    }

    /// Joins two or more files into one PDF, in the given order.
    public func merge(_ documents: [CloudFile]) async throws -> CloudResult {
        guard (2...20).contains(documents.count) else {
            throw NexPdfCloudError(code: "invalid_request", message: "merge needs 2 to 20 files, got \(documents.count)")
        }
        return try await post("/v1/merge", documents.enumerated().map { .file("file\($0.offset + 1)", $0.element) })
    }

    /// Extracts the text as Markdown; read it with `result.text`.
    public func extractMarkdown(_ document: CloudFile) async throws -> CloudResult {
        try await post("/v1/extract/markdown", [.file("document", document)])
    }

    /// Edits workbook cells: `["sheet": "Budget", "edits": [["cell": "C2", "value": 6.5]]]`.
    public func editXLSX(_ document: CloudFile, edits: [String: Any]) async throws -> CloudResult {
        try await post("/v1/xlsx/edit", [.file("document", document), .text("edits", try jsonText(edits, what: "edits"))])
    }

    /// Edits workbook cells, with any `Encodable` value.
    public func editXLSX<T: Encodable>(_ document: CloudFile, edits: T) async throws -> CloudResult {
        try await post("/v1/xlsx/edit", [.file("document", document), .text("edits", try encodableText(edits, what: "edits"))])
    }

    /// Applies operations (a JSON array) to a Word document.
    public func editDOCX(_ document: CloudFile, ops: [Any]) async throws -> CloudResult {
        try await post("/v1/docx/edit", [.file("document", document), .text("ops", try jsonText(ops, what: "ops"))])
    }

    /// Applies operations to a Word document, with any `Encodable` array.
    public func editDOCX<T: Encodable>(_ document: CloudFile, ops: T) async throws -> CloudResult {
        try await post("/v1/docx/edit", [.file("document", document), .text("ops", try encodableText(ops, what: "ops"))])
    }

    /// Cuts a PDF into parts: every `every` pages, or one part per `(start, end)` range (0-based;
    /// negative counts from the end). Give exactly one of the two, else it throws
    /// `invalid_request` before sending. The answer is a ZIP (`application/zip`) holding
    /// `part-1.pdf`, `part-2.pdf`, ...
    public func split(_ document: CloudFile, every: Int? = nil, ranges: [(start: Int, end: Int)]? = nil) async throws -> CloudResult {
        var fields: [Field] = [.file("document", document)]
        switch (every, ranges) {
        case (let every?, nil):
            fields.append(.text("every", String(every)))
        case (nil, let ranges?):
            fields.append(.text("ranges", try encodableText(splitRanges(ranges), what: "ranges")))
        default:
            throw NexPdfCloudError(code: "invalid_request", message: "split needs exactly one of every or ranges")
        }
        return try await post("/v1/split", fields)
    }

    /// Checks a PDF's digital signatures: one dictionary per signature (`field`, `signer`,
    /// `digest_ok`, `signature_ok`, `covers_whole_document`, `self_signed`, `reason`, ...).
    /// An unsigned PDF gives an empty list.
    public func verifySignatures(_ document: CloudFile) async throws -> [[String: Any]] {
        let res = try await post("/v1/verify", [.file("document", document)])
        guard let report = (try? JSONSerialization.jsonObject(with: res.data)) as? [[String: Any]] else {
            throw NexPdfCloudError(status: res.httpStatus, code: "http_\(res.httpStatus)", message: "verify answer is not a JSON list",
                                   requestID: res.requestID.isEmpty ? nil : res.requestID)
        }
        return report
    }

    /// Prices a `/v1/build` pipeline without running it (free): `units`, `pages` and
    /// `operations` (`[{op, units}]`).
    public func estimate(_ instructions: [String: Any], files: [String: CloudFile]) async throws -> [String: Any] {
        try await postObject("/v1/estimate", buildFields(json: try jsonText(instructions, what: "instructions"), files: files))
    }

    /// Prices a pipeline given with the `Instructions` builder or any `Encodable` value.
    public func estimate<T: Encodable>(_ instructions: T, files: [String: CloudFile]) async throws -> [String: Any] {
        try await postObject("/v1/estimate", buildFields(json: try encodableText(instructions, what: "instructions"), files: files))
    }

    /// Starts a `/v1/build` pipeline in the background and returns the job (`id`, `status`,
    /// `created_at`, `units`, ...). Follow it with `waitForJob` and `jobResult`.
    public func createJob(_ instructions: [String: Any], files: [String: CloudFile]) async throws -> [String: Any] {
        try await postObject("/v1/jobs", buildFields(json: try jsonText(instructions, what: "instructions"), files: files))
    }

    /// Starts a background job with the `Instructions` builder or any `Encodable` value.
    public func createJob<T: Encodable>(_ instructions: T, files: [String: CloudFile]) async throws -> [String: Any] {
        try await postObject("/v1/jobs", buildFields(json: try encodableText(instructions, what: "instructions"), files: files))
    }

    /// Runs the same pipeline on several documents as one background job. The instructions take
    /// the file `"document"`; `files` are shared by every run. Returns the job (with `items`).
    /// Limits (the API's, checked before any request with `invalid_request`): at least 2
    /// documents; documents plus shared files at most 24; at most 10 inputs sent as URLs.
    public func batch(_ instructions: [String: Any], documents: [CloudFile], files: [String: CloudFile] = [:]) async throws -> [String: Any] {
        try await batch(json: try jsonText(instructions, what: "instructions"), documents: documents, files: files)
    }

    /// A batch with the `Instructions` builder or any `Encodable` value.
    public func batch<T: Encodable>(_ instructions: T, documents: [CloudFile], files: [String: CloudFile] = [:]) async throws -> [String: Any] {
        try await batch(json: try encodableText(instructions, what: "instructions"), documents: documents, files: files)
    }

    private func batch(json: String, documents: [CloudFile], files: [String: CloudFile]) async throws -> [String: Any] {
        guard documents.count >= 2 else {
            throw NexPdfCloudError(code: "invalid_request", message: "batch needs at least 2 documents, got \(documents.count)")
        }
        guard documents.count + files.count <= 24 else {
            throw NexPdfCloudError(code: "invalid_request",
                                   message: "batch takes at most 24 documents and shared files together, got \(documents.count + files.count)")
        }
        let docs: [Field] = documents.enumerated().map { .file("document\($0.offset + 1)", $0.element) }
        return try await postObject("/v1/batch", docs + buildFields(json: json, files: files))
    }

    /// A job's current state.
    public func getJob(_ id: String) async throws -> [String: Any] {
        try object(try await request("GET", "/v1/jobs/\(Self.encodeID(id))"))
    }

    /// Polls a job until it succeeds (returns it) or fails (status 422 and the job's error code,
    /// `processing_failed` when it has none). The wait between polls starts at `interval` seconds
    /// and grows 1.5x per poll up to 5x `interval`; a longer `Retry-After` is waited instead (at
    /// most 30 s), and no wait goes past the deadline. A poll that still fails with a retryable
    /// error (`rate_limited`, `concurrency_limited`, `busy`, `unavailable`, `network`) counts as
    /// "not finished yet"; any other error ends the wait. The job is polled once more at the
    /// deadline, then the call throws code `timeout`. Cancelling the task throws `CancellationError`.
    @discardableResult
    public func waitForJob(_ id: String, interval: TimeInterval = 2, timeout: TimeInterval = 900) async throws -> [String: Any] {
        let step = max(0, interval)
        let deadline = Date().addingTimeInterval(timeout)
        var delay = step
        var lastRetryable: NexPdfCloudError?
        while true {
            var retryAfter: Double?
            do {
                let job = try await getJob(id)
                lastRetryable = nil
                switch job["status"] as? String {
                case "succeeded":
                    return job
                case "failed":
                    let err = job["error"] as? [String: Any]
                    let code = (err?["code"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "processing_failed"
                    throw NexPdfCloudError(status: 422, code: code, message: err?["message"] as? String ?? "the job failed")
                default:
                    break
                }
            } catch let e as NexPdfCloudError where Self.keepsWaiting(e) {
                lastRetryable = e
                retryAfter = e.retryAfter
            }
            let remaining = deadline.timeIntervalSinceNow
            if remaining <= 0 {
                var message = "job \(id) did not finish in \(Int(timeout)) seconds"
                if let last = lastRetryable { message += " (last poll failed: \(last.code): \(last.message))" }
                throw NexPdfCloudError(code: "timeout", message: message)
            }
            var pause = delay
            if let ra = retryAfter, ra > pause { pause = min(ra, 30) }
            pause = min(pause, remaining)
            if pause > 0 { try await Task.sleep(nanoseconds: UInt64(pause * 1_000_000_000)) }
            delay = min(delay * 1.5, step * 5)
        }
    }

    private static func keepsWaiting(_ e: NexPdfCloudError) -> Bool {
        isRetryableAnswer(e) || (e.status == 0 && e.code == "network")
    }

    /// A finished job's output.
    public func jobResult(_ id: String) async throws -> CloudResult {
        try await request("GET", "/v1/jobs/\(Self.encodeID(id))/result")
    }

    /// Deletes a job and its result.
    public func deleteJob(_ id: String) async throws {
        _ = try await request("DELETE", "/v1/jobs/\(Self.encodeID(id))")
    }

    /// A hosted viewer link for a document: `id`, `url`, `expires_at`, `pages`. `nil` options are
    /// left to the server.
    public func createViewer(_ document: CloudFile, expiresIn: Int? = nil, download: Bool? = nil) async throws -> [String: Any] {
        var fields: [Field] = [.file("document", document)]
        if let expiresIn { fields.append(.text("expires_in", String(expiresIn))) }
        if let download { fields.append(.text("download", download ? "true" : "false")) }
        return try await postObject("/v1/viewer", fields)
    }

    /// Ends a viewer link before it expires.
    public func deleteViewer(_ id: String) async throws {
        _ = try await request("DELETE", "/v1/viewer/\(Self.encodeID(id))")
    }

    /// Step 1 of signing with a key you hold (smart card, token, HSM, KMS): `id`, `to_be_signed`
    /// (base64), `to_be_signed_sha256`, `expires_at`, `level`, `policy`. `certificate` is the signer
    /// certificate (PEM or DER); `options` holds `name`, `reason`, `location`, `contact`, `field`,
    /// `appearance`, `level`, `policy`, `timestamp_authority` (`["url": ..., "username": ...,
    /// "password": ..., "token": ...]`); the keys are sent as given, in snake_case, and the API
    /// refuses any other. `nil` options are left out.
    ///
    /// Sign the bytes you get by base64-decoding `to_be_signed` (the DER of the CMS signed
    /// attributes, a `SET` starting `0x31`) with SHA-256, and pass the signature to
    /// `completeSignature(_:signature:)`. RSA: `RSASSA-PKCS1-v1_5` with SHA-256 (CryptoKit has no
    /// RSA; with Security.framework use `SecKeyCreateSignature` with `.rsaSignatureMessagePKCS1v15SHA256`;
    /// a raw "sign this digest" primitive such as PKCS#11 `CKM_RSA_PKCS` needs the SHA-256
    /// `DigestInfo` prefix added by you). ECDSA (P-256 or P-384, always with SHA-256): either DER
    /// (`SEQUENCE { r, s }`) or raw `r || s` (64 bytes for P-256, 96 for P-384) is accepted;
    /// CryptoKit's `P256.Signing.PrivateKey.signature(for:).rawRepresentation` (raw) and
    /// `.derRepresentation` both work, as does `SecKeyCreateSignature` with
    /// `.ecdsaSignatureMessageX962SHA256` (DER). `to_be_signed_sha256` is the lower-case hex
    /// SHA-256 of the decoded bytes, for signers that take a digest (KMS `DIGEST` mode, PKCS#11
    /// `CKM_ECDSA`). Never sign the base64 text or the hex digest.
    public func prepareSignature(_ document: CloudFile, certificate: CloudFile, options: [String: Any]? = nil,
                                 expiresIn: Int? = nil) async throws -> [String: Any] {
        var fields: [Field] = [.file("document", document), .file("certificate", certificate)]
        if let options { fields.append(.text("options", try jsonText(options, what: "options"))) }
        if let expiresIn { fields.append(.text("expires_in", String(expiresIn))) }
        return try await postObject("/v1/sign/prepare", fields)
    }

    /// Step 2: the signed PDF, from the signature bytes over `to_be_signed` (RSA PKCS#1 v1.5 or
    /// ECDSA, DER or raw `r || s`, SHA-256). The client base64-encodes `signature`; pass the raw
    /// bytes. A signature that does not verify answers `422 processing_failed` and the prepared
    /// signature is kept, so a corrected one can be sent. See `prepareSignature`.
    public func completeSignature(_ id: String, signature: Data) async throws -> CloudResult {
        try await post("/v1/sign/complete", [.text("id", id), .text("signature", signature.base64EncodedString())])
    }

    /// Drops a prepared signature before it expires.
    public func deleteSignature(_ id: String) async throws {
        _ = try await request("DELETE", "/v1/sign/\(Self.encodeID(id))")
    }

    /// Reads structured data out of a document. `schema` is a JSON Schema (top level
    /// `["type": "object", ...]`). Returns the extracted data (the answer's `data`).
    public func aiExtract(_ document: CloudFile, schema: [String: Any], prompt: String? = nil) async throws -> Any {
        var fields: [Field] = [.file("document", document), .text("schema", try jsonText(schema, what: "schema"))]
        if let prompt { fields.append(.text("prompt", prompt)) }
        return try await postObject("/v1/ai/extract", fields)["data"] ?? NSNull()
    }

    /// Picks one of `labels` (strings or `["name": ..., "description": ...]` dictionaries) for a
    /// document: `label` and `reason`.
    public func aiClassify(_ document: CloudFile, labels: [Any], prompt: String? = nil) async throws -> [String: Any] {
        var fields: [Field] = [.file("document", document), .text("labels", try jsonText(labels, what: "labels"))]
        if let prompt { fields.append(.text("prompt", prompt)) }
        return try await postObject("/v1/ai/classify", fields)
    }

    // MARK: Transport

    private enum Field {
        case file(String, CloudFile)
        case text(String, String)
    }

    private func url(_ path: String) throws -> URL {
        guard let u = URL(string: baseURL + path) else {
            throw NexPdfCloudError(code: "invalid_request", message: "bad base URL \(baseURL)")
        }
        return u
    }

    private func jsonText(_ value: Any, what: String) throws -> String {
        guard JSONSerialization.isValidJSONObject(value) else {
            throw NexPdfCloudError(code: "invalid_request", message: "\(what) is not a JSON object")
        }
        let data = try JSONSerialization.data(withJSONObject: value, options: [.withoutEscapingSlashes])
        return String(decoding: data, as: UTF8.self)
    }

    private func encodableText<T: Encodable>(_ value: T, what: String) throws -> String {
        do {
            let enc = JSONEncoder()
            enc.outputFormatting = [.withoutEscapingSlashes]
            return String(decoding: try enc.encode(value), as: UTF8.self)
        } catch {
            throw NexPdfCloudError(code: "invalid_request", message: "\(what): \(error)")
        }
    }

    private static func quote(_ s: String) -> String {
        s.replacingOccurrences(of: "\"", with: "%22")
            .replacingOccurrences(of: "\r", with: "%0D")
            .replacingOccurrences(of: "\n", with: "%0A")
    }

    private func multipart(_ fields: [Field]) throws -> (Data, String) {
        let boundary = "----nexpdf-cloud-\(UUID().uuidString)"
        var body = Data()
        func add(_ s: String) { body.append(Data(s.utf8)) }
        for field in fields {
            add("--\(boundary)\r\n")
            switch field {
            case .text(let name, let value):
                add("Content-Disposition: form-data; name=\"\(Self.quote(name))\"\r\n\r\n")
                add(value)
            case .file(let name, .url(let u)):
                try Self.checkURL(u)
                add("Content-Disposition: form-data; name=\"\(Self.quote(name))_url\"\r\n\r\n")
                add(u)
            case .file(let name, let file):
                let data = try file.read()
                add("Content-Disposition: form-data; name=\"\(Self.quote(name))\"; filename=\"\(Self.quote(file.name))\"\r\n")
                add("Content-Type: application/octet-stream\r\n\r\n")
                body.append(data)
            }
            add("\r\n")
        }
        add("--\(boundary)--\r\n")
        return (body, "multipart/form-data; boundary=\(boundary)")
    }

    private static func checkURL(_ u: String) throws {
        guard let parsed = URLComponents(string: u), let scheme = parsed.scheme?.lowercased(),
              scheme == "http" || scheme == "https", !(parsed.host ?? "").isEmpty else {
            throw NexPdfCloudError(code: "invalid_request", message: "only http and https URLs are accepted: \(u)")
        }
    }

    private static let unreserved = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")

    /// Percent-encodes an id for a path segment.
    private static func encodeID(_ id: String) -> String {
        id.addingPercentEncoding(withAllowedCharacters: unreserved) ?? id
    }

    /// A successful answer's JSON object; anything else is an error with status 200, code `http_200`.
    private func object(_ res: CloudResult) throws -> [String: Any] {
        guard let obj = (try? JSONSerialization.jsonObject(with: res.data)) as? [String: Any] else {
            throw NexPdfCloudError(status: res.httpStatus, code: "http_\(res.httpStatus)", message: "the answer is not a JSON object",
                                   requestID: res.requestID.isEmpty ? nil : res.requestID)
        }
        return obj
    }

    private func postObject(_ path: String, _ fields: [Field]) async throws -> [String: Any] {
        try object(try await post(path, fields))
    }

    /// The API's multipart limits, checked before any request.
    private func validate(_ fields: [Field]) throws {
        func bad(_ m: String) -> NexPdfCloudError { NexPdfCloudError(code: "invalid_request", message: m) }
        guard fields.count <= 25 else {
            throw bad("a request takes at most 25 fields (files, URLs and text together), got \(fields.count)")
        }
        var urls = 0
        for field in fields {
            guard case .file(let name, let file) = field else { continue }
            var wire = name
            if case .url = file { urls += 1; wire += "_url" }
            let ok = !wire.isEmpty && wire.count <= 64 && wire.unicodeScalars.allSatisfy {
                ($0.value < 128) && (CharacterSet.alphanumerics.contains($0) || $0 == "_" || $0 == "-" || $0 == ".")
            }
            guard ok else {
                throw bad("field name \"\(wire)\" must be 1 to 64 characters of letters, digits, _, - and . (a URL input adds _url)")
            }
        }
        guard urls <= 10 else { throw bad("at most 10 files can be sent as URLs, got \(urls)") }
    }

    private func post(_ path: String, _ fields: [Field]) async throws -> CloudResult {
        try validate(fields)
        let (body, contentType) = try multipart(fields)
        return try await request("POST", path, body: body, contentType: contentType)
    }

    /// 429 rate_limited / concurrency_limited and 503 busy / unavailable / no code: "not done, try later".
    static func isRetryableAnswer(_ e: NexPdfCloudError) -> Bool {
        switch e.status {
        case 429: return e.code == "rate_limited" || e.code == "concurrency_limited"
        case 503: return e.code == "busy" || e.code == "unavailable" || e.code == "http_503"
        default: return false
        }
    }

    /// Makes the request, retrying as the contract says. GET and DELETE send no body. A POST
    /// carries one `Idempotency-Key` for all its attempts.
    private func request(_ method: String, _ path: String, body: Data? = nil, contentType: String? = nil,
                         auth: Bool = true) async throws -> CloudResult {
        var req = URLRequest(url: try url(path))
        req.httpMethod = method
        req.timeoutInterval = timeout
        if auth { req.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization") }
        req.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        if let contentType { req.setValue(contentType, forHTTPHeaderField: "Content-Type") }
        if method == "POST" { req.setValue(UUID().uuidString.lowercased(), forHTTPHeaderField: "Idempotency-Key") }
        req.httpBody = body

        var attempt = 0
        while true {
            try Task.checkCancellation()
            let failure: NexPdfCloudError
            do {
                let (data, resp) = try await send(req)
                if resp.statusCode < 400 {
                    return CloudResult(
                        data: data,
                        contentType: resp.value(forHTTPHeaderField: "Content-Type") ?? "",
                        units: Int((resp.value(forHTTPHeaderField: "x-nexpdf-units") ?? "").trimmingCharacters(in: .whitespaces)) ?? 0,
                        requestID: resp.value(forHTTPHeaderField: "x-request-id") ?? "",
                        httpStatus: resp.statusCode)
                }
                let e = apiError(resp, data)
                if !Self.isRetryableAnswer(e) { throw e }
                failure = e
            } catch let t as TransportFailure {
                if t.isCancelled || Task.isCancelled { throw CancellationError() }
                // A POST may have been acted on: resend it only when the failure came before the send.
                if method == "POST" && !t.happenedBeforeSend { throw t.error }
                failure = t.error
            }
            if attempt >= maxRetries { throw failure }
            let wait = failure.retryAfter.map { min($0, 30) } ?? 0.5 * pow(2, Double(attempt))
            if wait > 0 { try await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000)) }
            attempt += 1
        }
    }

    /// A transport failure of one exchange (no usable answer).
    private struct TransportFailure: Error {
        let underlying: Error?
        let message: String

        var urlCode: URLError.Code? { (underlying as? URLError)?.code }
        var isCancelled: Bool { urlCode == .cancelled || underlying is CancellationError }
        var error: NexPdfCloudError { NexPdfCloudError(code: "network", message: message) }

        /// Failures that are known to precede sending the request. `.timedOut` cannot tell the
        /// connect phase from the read phase here, so it is not counted.
        var happenedBeforeSend: Bool {
            guard let c = urlCode else { return false }
            switch c {
            case .cannotFindHost, .cannotConnectToHost, .dnsLookupFailed, .secureConnectionFailed,
                 .serverCertificateHasBadDate, .serverCertificateUntrusted, .serverCertificateHasUnknownRoot,
                 .serverCertificateNotYetValid, .clientCertificateRejected, .clientCertificateRequired,
                 .notConnectedToInternet:
                return true
            default:
                return false
            }
        }
    }

    /// One HTTP exchange, limited to `timeout` seconds in all (whatever the session says).
    /// Transport failures throw `TransportFailure`; a cancelled task throws it with `.cancelled`.
    private func send(_ req: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let box = TaskBox()
        let limit = timeout
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<(Data, HTTPURLResponse), Error>) in
                let task = session.dataTask(with: req) { data, resp, error in
                    box.finish()
                    if let error {
                        let underlying: Error = box.timedOut ? URLError(.timedOut) : error
                        cont.resume(throwing: TransportFailure(underlying: underlying, message: underlying.localizedDescription))
                    } else if let http = resp as? HTTPURLResponse {
                        let body = data ?? Data()
                        // Some stacks hand back a body cut short without an error: compare with the
                        // declared length (not when the body was content-decoded).
                        if http.expectedContentLength >= 0, Int64(body.count) < http.expectedContentLength,
                           http.value(forHTTPHeaderField: "Content-Encoding") == nil {
                            cont.resume(throwing: TransportFailure(underlying: nil,
                                                                   message: "the response body ended early (\(body.count) of \(http.expectedContentLength) bytes)"))
                        } else {
                            cont.resume(returning: (body, http))
                        }
                    } else {
                        cont.resume(throwing: TransportFailure(underlying: nil, message: "no HTTP response"))
                    }
                }
                box.set(task, limit: limit)
                task.resume()
            }
        } onCancel: {
            box.cancel()
        }
    }

    /// `Retry-After` as seconds, or an HTTP-date (RFC 9110): the difference to now, 0 when past.
    static func parseRetryAfter(_ header: String?) -> Double? {
        guard let h = header?.trimmingCharacters(in: .whitespaces), !h.isEmpty else { return nil }
        if let secs = Double(h) { return secs >= 0 && secs.isFinite ? secs : nil }
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "GMT")
        for format in ["EEE, dd MMM yyyy HH:mm:ss zzz", "EEEE, dd-MMM-yy HH:mm:ss zzz", "EEE MMM d HH:mm:ss yyyy"] {
            f.dateFormat = format
            if let d = f.date(from: h) { return max(0, d.timeIntervalSinceNow) }
        }
        return nil
    }

    private func apiError(_ resp: HTTPURLResponse, _ data: Data) -> NexPdfCloudError {
        let status = resp.statusCode
        let headerID = resp.value(forHTTPHeaderField: "x-request-id")
        let retryAfter = Self.parseRetryAfter(resp.value(forHTTPHeaderField: "Retry-After"))
        if let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
           let err = obj["error"] as? [String: Any], let code = err["code"] as? String {
            return NexPdfCloudError(status: status, code: code, message: err["message"] as? String ?? "",
                                    requestID: (obj["request_id"] as? String) ?? headerID, retryAfter: retryAfter)
        }
        let text = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        return NexPdfCloudError(status: status, code: "http_\(status)",
                                message: text.isEmpty ? HTTPURLResponse.localizedString(forStatusCode: status) : text,
                                requestID: headerID, retryAfter: retryAfter)
    }
}

/// Holds the running task so cancellation and the whole-request limit can reach it.
private final class TaskBox: @unchecked Sendable {
    private let lock = NSLock()
    private var task: URLSessionDataTask?
    private var cancelled = false
    private var _timedOut = false
    private var timer: DispatchWorkItem?

    var timedOut: Bool {
        lock.lock(); defer { lock.unlock() }
        return _timedOut
    }

    func set(_ t: URLSessionDataTask, limit: TimeInterval) {
        let item = DispatchWorkItem { [weak self] in self?.expire() }
        lock.lock()
        task = t
        timer = item
        let c = cancelled
        lock.unlock()
        if c { t.cancel() }
        if limit.isFinite && limit > 0 { DispatchQueue.global().asyncAfter(deadline: .now() + limit, execute: item) }
    }

    func finish() {
        lock.lock()
        let t = timer
        timer = nil
        lock.unlock()
        t?.cancel()
    }

    private func expire() {
        lock.lock()
        _timedOut = true
        let t = task
        lock.unlock()
        t?.cancel()
    }

    func cancel() {
        lock.lock()
        cancelled = true
        let t = task
        lock.unlock()
        t?.cancel()
    }
}
