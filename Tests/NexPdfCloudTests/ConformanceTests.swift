// Conformance scenarios of ../SPEC.md against the mock (URL in NEXPDF_MOCK_URL). XCTest runs
// these one at a time (do not pass --parallel): the mock's records are global.

import XCTest
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
#if canImport(CryptoKit)
import CryptoKit
#endif
@testable import NexPdfCloud

let mockURL: String = {
    var u = ProcessInfo.processInfo.environment["NEXPDF_MOCK_URL"] ?? "http://127.0.0.1:4010"
    while u.hasSuffix("/") { u.removeLast() }
    return u
}()

let fixtures = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    .deletingLastPathComponent().appendingPathComponent("conformance/fixtures")

func fx(_ name: String) -> String { fixtures.appendingPathComponent(name).path }
func key(_ c: Character) -> String { "nxp_test_" + String(repeating: c, count: 52) }

func mock(_ path: String, method: String = "GET") async throws -> (Int, Any?) {
    var req = URLRequest(url: URL(string: mockURL + path)!)
    req.httpMethod = method
    let (data, resp) = try await URLSession.shared.data(for: req)
    let status = (resp as! HTTPURLResponse).statusCode
    return (status, data.isEmpty ? nil : try? JSONSerialization.jsonObject(with: data))
}

func jsonEqual(_ a: Any?, _ b: Any?) -> Bool {
    guard let a, let b else { return a == nil && b == nil }
    return NSDictionary(dictionary: ["v": a]).isEqual(to: ["v": b])
}

final class ConformanceTests: XCTestCase {
    override func setUp() async throws {
        let (status, _) = try await mock("/__mock/reset", method: "POST")
        XCTAssertEqual(status, 204)
    }

    func client(_ k: String = key("A"), maxRetries: Int = 2) throws -> Client {
        try Client(apiKey: k, baseURL: mockURL + "/", maxRetries: maxRetries)
    }

    func last() async throws -> [String: Any]? {
        let (status, body) = try await mock("/__mock/last")
        return status == 200 ? body as? [String: Any] : nil
    }

    func attempts(_ k: String) async throws -> Int {
        let (_, body) = try await mock("/__mock/attempts")
        return (body as? [String: Any])?[k] as? Int ?? 0
    }

    func fields(_ r: [String: Any]?) -> [[String: Any]] { r?["fields"] as? [[String: Any]] ?? [] }

    func expectError(_ body: () async throws -> Void) async -> NexPdfCloudError? {
        do {
            try await body()
            XCTFail("expected an error")
            return nil
        } catch let e as NexPdfCloudError {
            return e
        } catch {
            XCTFail("wrong error type: \(error)")
            return nil
        }
    }

    func test01Health() async throws {
        let h = try await client().health()
        XCTAssertTrue(h.ok)
        XCTAssertFalse(h.version.isEmpty)
    }

    func test02ConvertToPDF() async throws {
        let res = try await client().convertToPDF(.path(fx("sample.docx")))
        XCTAssertTrue(res.text.hasPrefix("%PDF"))
        XCTAssertEqual(res.units, 1)
        XCTAssertTrue(res.requestID.hasPrefix("req_"))
        XCTAssertEqual(res.contentType, "application/pdf")
        let r = try await last()
        XCTAssertEqual(r?["method"] as? String, "POST")
        XCTAssertEqual(r?["path"] as? String, "/v1/convert/pdf")
        let f = fields(r)
        XCTAssertEqual(f.count, 1)
        XCTAssertEqual(f.first?["name"] as? String, "document")
        XCTAssertEqual(f.first?["filename"] as? String, "sample.docx")
        let raw = try Data(contentsOf: URL(fileURLWithPath: fx("sample.docx")))
        XCTAssertEqual(f.first?["size"] as? Int, raw.count)
        #if canImport(CryptoKit)
        let sum = SHA256.hash(data: raw).map { String(format: "%02x", $0) }.joined()
        XCTAssertEqual(f.first?["sha256"] as? String, sum)
        #endif
        let headers = r?["headers"] as? [String: String]
        XCTAssertEqual(headers?["authorization"], "Bearer \(key("A"))")
        XCTAssertTrue(headers?["user-agent"]?.hasPrefix("nexpdf-cloud-swift/") ?? false)

        let out = FileManager.default.temporaryDirectory.appendingPathComponent("nexpdf-cloud-swift-\(UUID().uuidString).pdf").path
        try res.save(to: out)
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: out)), res.data)
        try? FileManager.default.removeItem(atPath: out)
    }

    func test03OCRLanguages() async throws {
        _ = try await client().ocr(.path(fx("scan.pdf")), languages: "eng+por")
        let f = fields(try await last()).first { $0["name"] as? String == "languages" }
        XCTAssertEqual(f?["text"] as? String, "eng+por")
    }

    func test04MergeOrder() async throws {
        let a = try Data(contentsOf: URL(fileURLWithPath: fx("sample.pdf")))
        _ = try await client().merge([.bytes(a, name: "a.pdf"), .path(fx("scan.pdf"))])
        let f = fields(try await last())
        XCTAssertEqual(f.map { $0["name"] as? String }, ["file1", "file2"])
        XCTAssertEqual(f.map { $0["filename"] as? String }, ["a.pdf", "scan.pdf"])
    }

    func test05BuildWithBuilder() async throws {
        let res = try await client().build(InstructionsTests.scenario5, files: [
            "doc": .path(fx("sample.pdf")),
            "cover": .path(fx("page.html")),
        ])
        XCTAssertEqual(res.units, 5)
        let want = try JSONSerialization.jsonObject(with: Data(InstructionsTests.scenario5JSON.utf8))
        let got = try await last()?["instructions"]
        XCTAssertTrue(jsonEqual(got, want))
    }

    func test06BuildWithDictionaryAndMarkdown() async throws {
        let c = try client()
        let res = try await c.build(["parts": [["file": "doc"]], "output": ["type": "markdown"]] as [String: Any],
                                    files: ["doc": .path(fx("sample.pdf"))])
        XCTAssertTrue(res.text.hasPrefix("# "))
        let md = try await c.extractMarkdown(.path(fx("sample.pdf")))
        XCTAssertTrue(md.text.hasPrefix("# "))
    }

    func test07EditXLSX() async throws {
        let edits: [String: Any] = ["sheet": "Budget", "edits": [["cell": "C2", "value": 6.5]]]
        _ = try await client().editXLSX(.path(fx("budget.xlsx")), edits: edits)
        let got = try await last()?["edits"]
        XCTAssertTrue(jsonEqual(got, edits))
    }

    func testEditDOCX() async throws {
        let ops: [Any] = [["op": "replace", "find": "a", "with": "b"]]
        let res = try await client().editDOCX(.path(fx("sample.docx")), ops: ops)
        XCTAssertEqual(res.units, 1)
        let got = try await last()?["ops"]
        XCTAssertTrue(jsonEqual(got, ops))
    }

    func test08WrongKey() async throws {
        let e = await expectError { _ = try await self.client("nxp_test_wrong").convertToPDF(.path(fx("sample.docx"))) }
        XCTAssertEqual(e?.status, 401)
        XCTAssertEqual(e?.code, "unauthorized")
        XCTAssertTrue(e?.requestID?.hasPrefix("req_") ?? false)
    }

    func test09RetryRateLimited() async throws {
        _ = try await client(key("F")).convertToPDF(.path(fx("sample.docx")))
        let n = try await attempts(key("F"))
        XCTAssertEqual(n, 2)
    }

    func test10QuotaNotRetried() async throws {
        let e = await expectError { _ = try await self.client(key("Q")).convertToPDF(.path(fx("sample.docx"))) }
        XCTAssertEqual(e?.code, "quota_exceeded")
        XCTAssertEqual(e?.status, 429)
        let n = try await attempts(key("Q"))
        XCTAssertEqual(n, 1)
    }

    func test11BusyWithOneRetry() async throws {
        let e = await expectError { _ = try await self.client(key("B"), maxRetries: 1).convertToPDF(.path(fx("sample.docx"))) }
        XCTAssertEqual(e?.code, "busy")
        XCTAssertEqual(e?.status, 503)
        XCTAssertEqual(e?.retryAfter, 0)
        let n = try await attempts(key("B"))
        XCTAssertEqual(n, 2)
    }

    func test12MissingKey() async throws {
        let saved = ProcessInfo.processInfo.environment["NEXPDF_API_KEY"]
        unsetenv("NEXPDF_API_KEY")
        defer { if let saved { setenv("NEXPDF_API_KEY", saved, 1) } }
        let e = await expectError { _ = try Client(baseURL: mockURL) }
        XCTAssertEqual(e?.code, "missing_api_key")
        XCTAssertEqual(e?.status, 0)
        let e2 = await expectError { _ = try Client(apiKey: "", baseURL: mockURL) }
        XCTAssertEqual(e2?.code, "missing_api_key")
        let r = try await last()
        XCTAssertNil(r)
    }

    func test13MergeOneFile() async throws {
        let e = await expectError { _ = try await self.client().merge([.path(fx("sample.pdf"))]) }
        XCTAssertEqual(e?.code, "invalid_request")
        XCTAssertEqual(e?.status, 0)
        let r = try await last()
        XCTAssertNil(r)
    }

    func test14SplitEvery() async throws {
        let res = try await client().split(.path(fx("sample.pdf")), every: 2)
        XCTAssertEqual(res.contentType, "application/zip")
        XCTAssertTrue(res.data.starts(with: Data("PK".utf8)))
        XCTAssertEqual(res.units, 3)
        let r = try await last()
        XCTAssertEqual(r?["method"] as? String, "POST")
        XCTAssertEqual(r?["path"] as? String, "/v1/split")
        XCTAssertEqual(r?["every"] as? Int, 2)
    }

    func test15SplitRanges() async throws {
        let res = try await client().split(.path(fx("sample.pdf")), ranges: [(0, 0), (1, -1)])
        XCTAssertEqual(res.units, 2)
        let got = try await last()?["ranges"]
        XCTAssertTrue(jsonEqual(got, [["start": 0, "end": 0], ["start": 1, "end": -1]]))
    }

    func test16SplitNeitherOrBoth() async throws {
        let c = try client()
        let e = await expectError { _ = try await c.split(.path(fx("sample.pdf"))) }
        XCTAssertEqual(e?.code, "invalid_request")
        XCTAssertEqual(e?.status, 0)
        let e2 = await expectError { _ = try await c.split(.path(fx("sample.pdf")), every: 2, ranges: [(0, 0)]) }
        XCTAssertEqual(e2?.code, "invalid_request")
        let r = try await last()
        XCTAssertNil(r)
    }

    func test17VerifySignatures() async throws {
        let report = try await client().verifySignatures(.path(fx("sample.pdf")))
        XCTAssertEqual(report.first?["signature_ok"] as? Bool, true)
        let r = try await last()
        XCTAssertEqual(r?["method"] as? String, "POST")
        XCTAssertEqual(r?["path"] as? String, "/v1/verify")
        XCTAssertEqual(fields(r).map { $0["name"] as? String }, ["document"])
    }

    func test18BuildSign() async throws {
        _ = try await client().build(InstructionsTests.scenario18, files: [
            "doc": .path(fx("sample.pdf")),
            "cert": .bytes(Data("not-a-real-p12".utf8), name: "cert.p12"),
        ])
        let want = try JSONSerialization.jsonObject(with: Data(InstructionsTests.scenario18JSON.utf8))
        let got = try await last()?["instructions"]
        XCTAssertTrue(jsonEqual(got, want), "got \(String(describing: got))")
    }

    func test19BuildSplitOutput() async throws {
        let res = try await client().build(Instructions().file("doc").split(every: 1), files: ["doc": .path(fx("sample.pdf"))])
        XCTAssertEqual(res.contentType, "application/zip")
        let got = (try await last()?["instructions"] as? [String: Any])?["output"]
        XCTAssertTrue(jsonEqual(got, ["type": "split", "every": 1]))
    }

    func textField(_ r: [String: Any]?, _ name: String) -> String? {
        fields(r).first { $0["name"] as? String == name }?["text"] as? String
    }

    func names(_ r: [String: Any]?) -> [String] { fields(r).compactMap { $0["name"] as? String } }

    func test20URLInput() async throws {
        let c = try client()
        let res = try await c.convertToPDF(.url("https://example.com/report.docx"))
        XCTAssertTrue(res.text.hasPrefix("%PDF"))
        let r = try await last()
        XCTAssertEqual(textField(r, "document_url"), "https://example.com/report.docx")
        XCTAssertFalse(names(r).contains("document"))

        _ = try await mock("/__mock/reset", method: "POST")
        let e = await expectError { _ = try await c.convertToPDF(.url("ftp://example.com/a.pdf")) }
        XCTAssertEqual(e?.code, "invalid_request")
        XCTAssertEqual(e?.status, 0)
        let none = try await last()
        XCTAssertNil(none)
    }

    func test21SignLevel() async throws {
        _ = try await client().build(Instructions().file("doc").sign(name: "Ana", level: "B-LTA"),
                                     files: ["doc": .path(fx("sample.pdf"))])
        let got = (try await last()?["instructions"] as? [String: Any])?["actions"]
        XCTAssertTrue(jsonEqual(got, [["type": "sign", "name": "Ana", "level": "B-LTA"]]), "got \(String(describing: got))")
    }

    func test29PrepareCompleteDeleteSignature() async throws {
        let c = try client()
        let cert = CloudFile.bytes(Data("not-a-real-cert".utf8), name: "cert.pem")
        let options: [String: Any] = ["name": "Ana", "level": "B-T", "policy": "icp-brasil"]
        let p = try await c.prepareSignature(.path(fx("sample.pdf")), certificate: cert, options: options, expiresIn: 600)
        let id = try XCTUnwrap(p["id"] as? String)
        XCTAssertTrue(id.hasPrefix("sig_"))
        XCTAssertEqual(p["level"] as? String, "B-T")
        XCTAssertEqual(p["policy"] as? String, "icp-brasil-ad-rt")
        let tbs = try XCTUnwrap(Data(base64Encoded: p["to_be_signed"] as? String ?? ""))
        XCTAssertEqual(String(decoding: tbs, as: UTF8.self), "mock signed attributes")
        let r = try await last()
        XCTAssertEqual(names(r), ["document", "certificate", "options", "expires_in"])
        XCTAssertTrue(jsonEqual(r?["options"], options))
        XCTAssertEqual(textField(r, "expires_in"), "600")
        let res = try await c.completeSignature(id, signature: Data([1, 2, 3]))
        XCTAssertTrue(res.text.hasPrefix("%PDF"))
        XCTAssertEqual(res.units, 2)
        let done = try await last()
        XCTAssertEqual(done?["signature"] as? String, "AQID")
        let e = await expectError { _ = try await c.completeSignature(id, signature: Data([1, 2, 3])) }
        XCTAssertEqual(e?.status, 404)
        XCTAssertEqual(e?.code, "not_found")
        let q = try await c.prepareSignature(.path(fx("sample.pdf")), certificate: cert)
        XCTAssertTrue(q["policy"] is NSNull, "got \(String(describing: q["policy"]))")
        let r2 = try await last()
        XCTAssertEqual(names(r2), ["document", "certificate"])
        let qid = try XCTUnwrap(q["id"] as? String)
        try await c.deleteSignature(qid)
        let d = try await last()
        XCTAssertEqual(d?["method"] as? String, "DELETE")
        XCTAssertEqual(d?["path"] as? String, "/v1/sign/\(qid)")
    }

    func test30SignPolicy() async throws {
        _ = try await client().build(Instructions().file("doc").sign(name: "Ana", level: "B-T", policy: "icp-brasil"),
                                     files: ["doc": .path(fx("sample.pdf"))])
        let got = (try await last()?["instructions"] as? [String: Any])?["actions"]
        XCTAssertTrue(jsonEqual(got, [["type": "sign", "name": "Ana", "level": "B-T", "policy": "icp-brasil"]]),
                      "got \(String(describing: got))")
    }

    func test31SignTimestampAuthority() async throws {
        let tsa = TimestampAuthority(url: "https://act.example.com.br/tsp", username: "cliente", password: "segredo")
        _ = try await client().build(Instructions().file("doc").sign(level: "B-T", policy: "icp-brasil", timestampAuthority: tsa),
                                     files: ["doc": .path(fx("sample.pdf"))])
        let got = (try await last()?["instructions"] as? [String: Any])?["actions"]
        XCTAssertTrue(jsonEqual(got, [["type": "sign", "level": "B-T", "policy": "icp-brasil",
                                       "timestamp_authority": ["url": "https://act.example.com.br/tsp",
                                                               "username": "cliente", "password": "segredo"]]]),
                      "got \(String(describing: got))")
        let bearer = TimestampAuthority(url: "https://act.example.com.br/tsp", token: "t0k")
        let e = await expectError {
            _ = try await self.client().build(Instructions().file("doc").sign(policy: "icp-brasil", timestampAuthority: bearer),
                                              files: ["doc": .path(fx("sample.pdf"))])
        }
        XCTAssertEqual(e?.status, 400)
        XCTAssertEqual(e?.code, "invalid_request")
    }

    func test22Estimate() async throws {
        let est = try await client().estimate(["parts": [["file": "doc"]], "actions": [["type": "ocr"]]] as [String: Any],
                                              files: ["doc": .path(fx("sample.pdf"))])
        XCTAssertEqual(est["units"] as? Int, 2)
        XCTAssertEqual(est["pages"] as? Int, 3)
        XCTAssertEqual((est["operations"] as? [Any])?.count, 2)
        let r = try await last()
        XCTAssertEqual(r?["method"] as? String, "POST")
        XCTAssertEqual(r?["path"] as? String, "/v1/estimate")
    }

    static let markdownJob: [String: Any] = ["parts": [["file": "doc"]], "output": ["type": "markdown"]]

    func test23Jobs() async throws {
        let c = try client()
        let job = try await c.createJob(Self.markdownJob, files: ["doc": .path(fx("sample.pdf"))])
        let id = try XCTUnwrap(job["id"] as? String)
        XCTAssertTrue(id.hasPrefix("job_"))
        XCTAssertEqual(job["status"] as? String, "queued")
        let done = try await c.waitForJob(id, interval: 0.01)
        XCTAssertEqual(done["status"] as? String, "succeeded")
        let res = try await c.jobResult(id)
        XCTAssertTrue(res.text.hasPrefix("# "))
        XCTAssertEqual(res.units, 1)
        try await c.deleteJob(id)
        let r = try await last()
        XCTAssertEqual(r?["method"] as? String, "DELETE")
        XCTAssertEqual(r?["path"] as? String, "/v1/jobs/\(id)")
        let e = await expectError { _ = try await c.getJob(id) }
        XCTAssertEqual(e?.status, 404)
        XCTAssertEqual(e?.code, "not_found")
    }

    func test24FailedJob() async throws {
        let c = try client()
        let job = try await c.createJob(Self.markdownJob, files: ["doc": .bytes(Data("broken".utf8), name: "broken.pdf")])
        let id = try XCTUnwrap(job["id"] as? String)
        let e = await expectError { _ = try await c.waitForJob(id, interval: 0.01) }
        XCTAssertEqual(e?.status, 422)
        XCTAssertEqual(e?.code, "processing_failed")
    }

    func test25Batch() async throws {
        let c = try client()
        let ins: [String: Any] = ["parts": [["file": "document"]], "output": ["type": "markdown"]]
        let job = try await c.batch(ins, documents: [.path(fx("sample.pdf")), .url("https://example.com/b.pdf")], files: [:])
        XCTAssertEqual((job["items"] as? [Any])?.count, 2)
        let r = try await last()
        XCTAssertEqual(names(r), ["document1", "document2_url", "instructions"])
        XCTAssertEqual(fields(r).first?["filename"] as? String, "sample.pdf")
        XCTAssertNotNil(textField(r, "document2_url"))

        _ = try await mock("/__mock/reset", method: "POST")
        let e = await expectError { _ = try await c.batch(ins, documents: [.path(fx("sample.pdf"))]) }
        XCTAssertEqual(e?.code, "invalid_request")
        XCTAssertEqual(e?.status, 0)
        let none = try await last()
        XCTAssertNil(none)
    }

    func test26Viewer() async throws {
        let c = try client()
        let v = try await c.createViewer(.path(fx("sample.pdf")), expiresIn: 3600, download: false)
        XCTAssertTrue((v["url"] as? String ?? "").hasPrefix("https://"))
        XCTAssertEqual(v["pages"] as? Int, 3)
        let id = try XCTUnwrap(v["id"] as? String)
        XCTAssertTrue(id.hasPrefix("vw_"))
        let r = try await last()
        XCTAssertEqual(textField(r, "expires_in"), "3600")
        XCTAssertEqual(textField(r, "download"), "false")
        try await c.deleteViewer(id)
        let d = try await last()
        XCTAssertEqual(d?["method"] as? String, "DELETE")
        XCTAssertEqual(d?["path"] as? String, "/v1/viewer/\(id)")
    }

    func test27AIExtract() async throws {
        let schema: [String: Any] = [
            "type": "object",
            "properties": ["total": ["type": "number"], "vendor": ["type": "string"]],
            "required": ["total", "vendor"],
        ]
        let data = try await client().aiExtract(.path(fx("sample.pdf")), schema: schema, prompt: "Amounts in EUR")
        XCTAssertTrue(jsonEqual(data, ["total": 1, "vendor": "mock"]), "got \(data)")
        let r = try await last()
        XCTAssertTrue(jsonEqual(r?["schema"], schema))
        XCTAssertEqual(textField(r, "prompt"), "Amounts in EUR")
    }

    func test28AIClassify() async throws {
        let labels: [Any] = ["invoice", ["name": "receipt", "description": "proof of payment"]]
        let out = try await client().aiClassify(.path(fx("sample.pdf")), labels: labels)
        XCTAssertEqual(out["label"] as? String, "invoice")
        XCTAssertFalse((out["reason"] as? String ?? "").isEmpty)
        let r = try await last()
        XCTAssertTrue(jsonEqual(r?["labels"], labels))
        XCTAssertFalse(names(r).contains("prompt"))
    }

    // MARK: Scenarios 32-42 (retries, limits, odd answers)

    func requests() async throws -> [[String: Any]] {
        let (_, body) = try await mock("/__mock/requests")
        return body as? [[String: Any]] ?? []
    }

    func idemKey(_ r: [String: Any]?) -> String? { (r?["headers"] as? [String: Any])?["idempotency-key"] as? String }

    func isUUIDv4(_ s: String?) -> Bool {
        guard let s else { return false }
        return s.range(of: "^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$",
                       options: [.regularExpression, .caseInsensitive]) != nil
    }

    func test32IdempotencyKey() async throws {
        _ = try await client().convertToPDF(.path(fx("sample.docx")))
        let one = idemKey(try await last())
        XCTAssertTrue(isUUIDv4(one), "got \(String(describing: one))")

        _ = try await mock("/__mock/reset", method: "POST")
        let c = try client(key("F"), maxRetries: 1)
        _ = try await c.convertToPDF(.path(fx("sample.docx")))
        let two = try await requests()
        XCTAssertEqual(two.count, 2)
        XCTAssertTrue(isUUIDv4(idemKey(two.first)))
        XCTAssertEqual(idemKey(two.first), idemKey(two.last))
        let first = idemKey(two.first)
        _ = try await c.convertToPDF(.path(fx("sample.docx")))
        let third = idemKey(try await last())
        XCTAssertNotEqual(third, first)

        _ = try await mock("/__mock/reset", method: "POST")
        let job = try await client().createJob(Self.markdownJob, files: ["doc": .path(fx("sample.pdf"))])
        _ = try await mock("/__mock/reset", method: "POST")
        _ = try await client().getJob(try XCTUnwrap(job["id"] as? String))
        let g = try await last()
        XCTAssertEqual(g?["method"] as? String, "GET")
        XCTAssertNil(idemKey(g))
    }

    func test33LostAnswerPostNotRetried() async throws {
        for k in ["R", "M"] as [Character] {
            _ = try await mock("/__mock/reset", method: "POST")
            let c = try client(key(k), maxRetries: 2)
            let e = await expectError { _ = try await c.createJob(Self.markdownJob, files: ["doc": .path(fx("sample.pdf"))]) }
            XCTAssertEqual(e?.status, 0, "key \(k)")
            XCTAssertEqual(e?.code, "network", "key \(k)")
            let reqs = try await requests()
            XCTAssertEqual(reqs.filter { $0["method"] as? String == "POST" && $0["path"] as? String == "/v1/jobs" }.count, 1, "key \(k)")
        }
    }

    func test34ReadTimeoutPostNotRetried() async throws {
        let c = try Client(apiKey: key("S"), baseURL: mockURL, timeout: 1, maxRetries: 2)
        let t0 = Date()
        let e = await expectError { _ = try await c.convertToPDF(.path(fx("sample.docx"))) }
        let took = Date().timeIntervalSince(t0)
        XCTAssertEqual(e?.code, "network")
        XCTAssertLessThan(took, 2.5)
        XCTAssertGreaterThanOrEqual(took, 0.9)
        let reqs = try await requests()
        XCTAssertEqual(reqs.count, 1)
    }

    func test35LostAnswerGetRetried() async throws {
        let job = try await client().createJob(Self.markdownJob, files: ["doc": .path(fx("sample.pdf"))])
        let id = try XCTUnwrap(job["id"] as? String)
        for k in ["R", "M"] as [Character] {
            _ = try await mock("/__mock/reset", method: "POST")
            // The mock keeps jobs across resets, so the job made above is still known.
            let got = try await client(key(k)).getJob(id)
            XCTAssertEqual(got["id"] as? String, id, "key \(k)")
            let gets = try await requests().filter { $0["method"] as? String == "GET" }
            XCTAssertEqual(gets.count, 2, "key \(k)")
        }
    }

    func test36HTTPDateRetryAfter() async throws {
        let e = await expectError { _ = try await self.client(key("T")).convertToPDF(.path(fx("sample.docx"))) }
        XCTAssertEqual(e?.code, "quota_exceeded")
        XCTAssertEqual(e?.status, 429)
        let ra = try XCTUnwrap(e?.retryAfter)
        XCTAssertTrue(ra >= 5 && ra <= 10, "retryAfter \(ra)")
        let reqs = try await requests()
        XCTAssertEqual(reqs.count, 1)
    }

    func test37AIUnavailableNotRetried() async throws {
        let e = await expectError { _ = try await self.client(key("U"), maxRetries: 2).aiClassify(.path(fx("sample.pdf")), labels: ["a", "b"]) }
        XCTAssertEqual(e?.status, 503)
        XCTAssertEqual(e?.code, "ai_unavailable")
        let reqs = try await requests()
        XCTAssertEqual(reqs.count, 1)
    }

    func test38WaitOutlastsFailingPolls() async throws {
        let c = try client(key("P"), maxRetries: 0)
        let job = try await c.createJob(Self.markdownJob, files: ["doc": .path(fx("sample.pdf"))])
        let done = try await c.waitForJob(try XCTUnwrap(job["id"] as? String), interval: 0.01)
        XCTAssertEqual(done["status"] as? String, "succeeded")
        let gets = try await requests().filter { $0["method"] as? String == "GET" }
        XCTAssertGreaterThanOrEqual(gets.count, 4)

        _ = try await mock("/__mock/reset", method: "POST")
        let c2 = try client()
        let slow = try await c2.createJob(Self.markdownJob, files: ["doc": .bytes(Data("x".utf8), name: "slow.pdf")])
        _ = try await mock("/__mock/reset", method: "POST")
        let id = try XCTUnwrap(slow["id"] as? String)
        let e = await expectError { _ = try await c2.waitForJob(id, interval: 0.01, timeout: 0.2) }
        XCTAssertEqual(e?.status, 0)
        XCTAssertEqual(e?.code, "timeout")
        let polls = try await requests().filter { $0["method"] as? String == "GET" }
        XCTAssertGreaterThanOrEqual(polls.count, 3)
    }

    func test39BatchLimits() async throws {
        let c = try client()
        let ins: [String: Any] = ["parts": [["file": "document"]], "output": ["type": "markdown"]]
        let docs = { (n: Int) in (0..<n).map { _ in CloudFile.bytes(Data("d".utf8), name: "d.pdf") } }
        let shared: [String: CloudFile] = ["s1": .bytes(Data("s".utf8), name: "s.pdf")]
        let bad: [(Int, [String: CloudFile])] = [(0, [:]), (1, [:]), (25, [:]), (24, shared)]
        for (n, files) in bad {
            _ = try await mock("/__mock/reset", method: "POST")
            let e = await expectError { _ = try await c.batch(ins, documents: docs(n), files: files) }
            XCTAssertEqual(e?.code, "invalid_request", "\(n) documents, \(files.count) shared")
            XCTAssertEqual(e?.status, 0)
            let none = try await last()
            XCTAssertNil(none)
        }
        _ = try await mock("/__mock/reset", method: "POST")
        let urls = (0..<11).map { CloudFile.url("https://example.com/\($0).pdf") }
        let eu = await expectError { _ = try await c.batch(ins, documents: urls) }
        XCTAssertEqual(eu?.code, "invalid_request")
        let none = try await last()
        XCTAssertNil(none)

        _ = try await c.batch(ins, documents: docs(2))
        _ = try await c.batch(ins, documents: docs(24))
        _ = try await mock("/__mock/reset", method: "POST")
        let job = try await c.batch(["parts": [["file": "document"], ["file": "s1"]], "output": ["type": "markdown"]] as [String: Any],
                                    documents: docs(23), files: shared)
        XCTAssertEqual((job["items"] as? [Any])?.count, 23)
        let want = (1...23).map { "document\($0)" } + ["s1", "instructions"]
        let sent = names(try await last())
        XCTAssertEqual(sent, want)
    }

    func test40FieldNames() async throws {
        let c = try client()
        let ins: [String: Any] = ["parts": [["file": "doc"]], "output": ["type": "markdown"]]
        let f = CloudFile.bytes(Data("x".utf8), name: "x.pdf")
        let tooMany = Dictionary(uniqueKeysWithValues: (0..<25).map { ("f\($0)", f) })
        let cases: [[String: CloudFile]] = [
            ["bad name": f], [String(repeating: "a", count: 65): f], ["": f], tooMany,
        ]
        for files in cases {
            let e = await expectError { _ = try await c.build(ins, files: files) }
            XCTAssertEqual(e?.code, "invalid_request")
            XCTAssertEqual(e?.status, 0)
        }
        // A 60-character name is fine as a file, not as a URL input (`_url` counts).
        let sixty = String(repeating: "a", count: 62)
        let eu = await expectError { _ = try await c.build(ins, files: [sixty: .url("https://example.com/a.pdf")]) }
        XCTAssertEqual(eu?.code, "invalid_request")
        let em = await expectError { _ = try await c.merge((0..<21).map { _ in f }) }
        XCTAssertEqual(em?.code, "invalid_request")
        let none = try await last()
        XCTAssertNil(none)
    }

    func test41OddAnswers() async throws {
        func quirk(_ q: String, key k: String = key("A")) throws -> Client {
            try Client(apiKey: k, baseURL: mockURL + "/__mock/" + q, maxRetries: 0)
        }
        let eh = await expectError { _ = try await quirk("badhealth").health() }
        XCTAssertEqual(eh?.status, 200)
        XCTAssertEqual(eh?.code, "http_200")
        for q in ["verifyobject", "verifybad"] {
            let e = await expectError { _ = try await quirk(q).verifySignatures(.path(fx("sample.pdf"))) }
            XCTAssertEqual(e?.status, 200, q)
            XCTAssertEqual(e?.code, "http_200", q)
        }
        for q in ["jobnocode", "jobnoerror"] {
            let c = try quirk(q)
            let job = try await c.createJob(Self.markdownJob, files: ["doc": .bytes(Data("broken".utf8), name: "broken.pdf")])
            let id = try XCTUnwrap(job["id"] as? String)
            let e = await expectError { _ = try await c.waitForJob(id, interval: 0.01) }
            XCTAssertEqual(e?.status, 422, q)
            XCTAssertEqual(e?.code, "processing_failed", q)
        }
    }

    func test42PrepareSignatureOptionKeys() async throws {
        let options: [String: Any] = [
            "level": "B-T", "policy": "icp-brasil",
            "timestamp_authority": ["url": "https://act.example.com.br/tsp", "username": "cliente", "password": "segredo"],
        ]
        _ = try await client().prepareSignature(.path(fx("sample.pdf")),
                                                certificate: .bytes(Data("not-a-real-cert".utf8), name: "cert.pem"),
                                                options: options)
        let sent = try await last()?["options"]
        XCTAssertTrue(jsonEqual(sent, options), "got \(String(describing: sent))")
    }

    func testCancellationIsNotNetworkError() async throws {
        let c = try Client(apiKey: key("S"), baseURL: mockURL, maxRetries: 2)
        let task = Task { try await c.convertToPDF(.path(fx("sample.docx"))) }
        try await Task.sleep(nanoseconds: 300_000_000)
        task.cancel()
        do {
            _ = try await task.value
            XCTFail("expected cancellation")
        } catch is CancellationError {
        } catch {
            XCTFail("wrong error: \(error)")
        }
        let reqs = try await requests()
        XCTAssertEqual(reqs.count, 1)
    }

    func testRetryAfterParsing() {
        XCTAssertEqual(Client.parseRetryAfter("7"), 7)
        XCTAssertEqual(Client.parseRetryAfter("0"), 0)
        XCTAssertEqual(Client.parseRetryAfter("Mon, 01 Jan 2001 00:00:00 GMT"), 0)
        XCTAssertNil(Client.parseRetryAfter("soon"))
        XCTAssertNil(Client.parseRetryAfter(nil))
    }

    func testEnvDefaults() async throws {
        setenv("NEXPDF_API_KEY", key("A"), 1)
        setenv("NEXPDF_API_BASE", mockURL + "/", 1)
        defer { unsetenv("NEXPDF_API_KEY"); unsetenv("NEXPDF_API_BASE") }
        let c = try Client()
        XCTAssertEqual(c.baseURL, mockURL)
        XCTAssertEqual(c.maxRetries, 2)
        _ = try await c.convertToPDF(.path(fx("sample.docx")))
    }

    func testNetworkError() async throws {
        let c = try Client(apiKey: key("A"), baseURL: "http://127.0.0.1:1", maxRetries: 0)
        let e = await expectError { _ = try await c.convertToPDF(.bytes(Data("x".utf8), name: "x.pdf")) }
        XCTAssertEqual(e?.code, "network")
        XCTAssertEqual(e?.status, 0)
    }
}
