# NexPDF Cloud for Swift

> This repository holds the open-source (MIT) bindings of **NexPDF**, a commercial PDF SDK.
> The NexPDF engine it calls is proprietary and distributed separately as binaries; viewing works
> without a key, and every other feature needs a NexPDF license key. The engine for each release is
> attached to this repository's [Releases](../../releases). Synced from the NexPDF source tree at
> commit `b61e37f`.


The Swift client for the [NexPDF Cloud](https://nexpdf.dev/docs/cloud) API: convert Office files to
PDF, OCR, merge, split, sign and verify signatures, extract Markdown, edit Excel and Word files, and
run whole pipelines in one call.
It uses only Foundation, with async/await. It runs on macOS 12+, iOS 15+ and Linux.

## Install

```swift
// Package.swift
.package(url: "https://github.com/nexdevit/nexpdf-cloud-swift", from: "1.1.1"),
// target dependencies
.product(name: "NexPdfCloud", package: "nexpdf-cloud-swift"),
```

## Quick start

Set your key in `NEXPDF_API_KEY`, then:

```swift
import NexPdfCloud

let nexpdf = try NexPdfCloud.Client()

// Convert a Word file.
let pdf = try await nexpdf.convertToPDF(.path("letter.docx"))
try pdf.save(to: "letter.pdf")

// A pipeline with the builder.
let ins = Instructions()
    .file("doc", pages: (0, -1))
    .html("cover")
    .redact("email", mode: .pattern)
    .watermark("CONFIDENTIAL")
    .encrypt("owner-secret", userPassword: "reader")
    .pdf(linearize: true)
let safe = try await nexpdf.build(ins, files: ["doc": .path("report.pdf"), "cover": .path("cover.html")])
try safe.save(to: "report-safe.pdf")

// The same call with a plain dictionary.
let md = try await nexpdf.build(["parts": [["file": "doc"]], "output": ["type": "markdown"]] as [String: Any],
                                files: ["doc": .path("report.pdf")])
print(md.text)

// Split into a ZIP of PDFs, two pages each.
let parts = try await nexpdf.split(.path("report.pdf"), every: 2)
try parts.save(to: "parts.zip")

// Check a signed PDF's signatures.
for sig in try await nexpdf.verifySignatures(.path("signed.pdf")) {
    print(sig["signer"] ?? "", sig["signature_ok"] ?? false)
}

// A file the server downloads, and a background job.
let job = try await nexpdf.createJob(["parts": [["file": "doc"]], "output": ["type": "markdown"]] as [String: Any],
                                     files: ["doc": .url("https://example.com/report.pdf")])
let id = job["id"] as! String
try await nexpdf.waitForJob(id) // every 2 s, for up to 900 s
print(try await nexpdf.jobResult(id).text)

// Structured data out of an invoice.
let data = try await nexpdf.aiExtract(.path("invoice.pdf"),
                                      schema: ["type": "object", "properties": ["total": ["type": "number"]]])
print(data)
```

## Methods

All methods are `async throws`.

| Method | API |
| --- | --- |
| `health()` | `GET /v1/health`, returns `Health(ok:version:)`. Sends no key. |
| `build(_:files:)` | `POST /v1/build`. Takes a `[String: Any]` or any `Encodable` (such as `Instructions`). |
| `convertToPDF(_:)` | `POST /v1/convert/pdf` |
| `ocr(_:languages:)` | `POST /v1/ocr`. `languages` is like `"eng+por"`; leave it out to let the server choose. |
| `merge(_:)` | `POST /v1/merge`, in the given order. 2 to 20 files, else `invalid_request` before sending. |
| `extractMarkdown(_:)` | `POST /v1/extract/markdown` |
| `editXLSX(_:edits:)` | `POST /v1/xlsx/edit`. `edits` is a `[String: Any]` or any `Encodable`. |
| `editDOCX(_:ops:)` | `POST /v1/docx/edit`. `ops` is an `[Any]` or any `Encodable` array. |
| `split(_:every:)` | `POST /v1/split`, as in `split(f, every: 2)`. A ZIP (`application/zip`) of `part-1.pdf`, `part-2.pdf`, ... |
| `split(_:ranges:)` | The same, one part per `(start, end)` range, as in `split(f, ranges: [(0, 0)])` (0-based; negative counts from the end). Give exactly one of `every` or `ranges`, else `invalid_request` before sending. |
| `verifySignatures(_:)` | `POST /v1/verify`, returns `[[String: Any]]`: one dictionary per signature (`field`, `signer`, `digest_ok`, `signature_ok`, `covers_whole_document`, `self_signed`, `reason`, ...). An unsigned PDF gives an empty list. |
| `estimate(_:files:)` | `POST /v1/estimate`, returns `[String: Any]`: `units`, `pages`, `operations` (`[{op, units}]`). Free; nothing runs. Takes a `[String: Any]` or any `Encodable`. |
| `createJob(_:files:)` | `POST /v1/jobs`: the same pipeline as `build`, in the background. Returns the job as `[String: Any]` (`id`, `status`, `created_at`, `units`, ...). |
| `batch(_:documents:files:)` | `POST /v1/batch`, as in `batch(ins, documents: [a, b], files: [:])`: one job running the pipeline on each document (sent as `document1`, `document2`, ...; the instructions take the file `"document"`). `files` (default `[:]`) are shared. Limits, checked before any request (`invalid_request`): at least 2 documents, documents + shared files at most 24, at most 10 inputs sent as URLs. Returns the job, with `items`. |
| `getJob(_:)` | `GET /v1/jobs/{id}`, returns the job. |
| `waitForJob(_:interval:timeout:)` | Polls `getJob` (`interval` a `TimeInterval`, default 2 s, growing 1.5x per poll up to 5x; a longer `Retry-After` is waited instead, at most 30 s) until the job succeeds (returns it) or fails (status 422, the job's error code, or `processing_failed` when it has none). A poll that still fails with a retryable error (`rate_limited`, `concurrency_limited`, `busy`, `unavailable`, `network`) does not end the wait; other errors do. It polls once more at the deadline, then throws code `timeout` after `timeout` seconds (default 900). Cancelling the task throws `CancellationError`. |
| `jobResult(_:)` | `GET /v1/jobs/{id}/result`, the finished job's `CloudResult`. |
| `deleteJob(_:)` | `DELETE /v1/jobs/{id}`. |
| `createViewer(_:expiresIn:download:)` | `POST /v1/viewer`, returns `id`, `url`, `expires_at`, `pages`. `expiresIn` (seconds) and `download` are left out when `nil`. |
| `deleteViewer(_:)` | `DELETE /v1/viewer/{id}`. |
| `prepareSignature(_:certificate:options:expiresIn:)` | `POST /v1/sign/prepare`, step 1 of signing with a key you hold (an ICP-Brasil A3 token, a smart card, an HSM); returns `id`, `to_be_signed` (base64), `to_be_signed_sha256`, `expires_at`, `level`, `policy`. `certificate` is the signer certificate (PEM or DER); `options` (`[String: Any]`, sent as given with snake_case keys: `name`, `reason`, `location`, `contact`, `field`, `appearance`, `level`, `policy`, `timestamp_authority`; the API refuses other keys) and `expiresIn` are left out when `nil`. See "Signing with a key you hold". |
| `completeSignature(_:signature:)` | `POST /v1/sign/complete`, step 2: your signature over `to_be_signed` (`Data`, sent base64-encoded); returns the signed PDF as a `CloudResult`. |
| `deleteSignature(_:)` | `DELETE /v1/sign/{id}`: drops a prepared signature. |
| `aiExtract(_:schema:prompt:)` | `POST /v1/ai/extract`, returns `Any`: the extracted data matching the JSON Schema (`[String: Any]`). |
| `aiClassify(_:labels:prompt:)` | `POST /v1/ai/classify`, returns `[String: Any]`: `label` and `reason`. `labels` is an `[Any]` of strings or `["name": ..., "description": ...]` dictionaries. |

## The builder

`Instructions()` is a value type. Each method returns an updated copy. Optional parameters you leave
out are left out of the JSON.

| Kind | Methods |
| --- | --- |
| Parts | `file(_:pages:password:)` (`pages: (start, end)`), `html(_:)` |
| Actions | `ocr(languages:)`, `watermark(_:)`, `rotate(_:pages:)`, `deletePages(_:)`, `flattenAnnotations()`, `flattenForms()`, `fillForm(_:)`, `redact(_:mode:fillWhite:)` (mode `.text`, `.regex`, `.pattern`), `pdfa(level:)`, `pdfua(part:lang:)`, `optimize()`, `encrypt(_:userPassword:permissions:)`, `sign(certificate:password:name:reason:location:contact:field:appearance:level:policy:timestampAuthority:)` |
| Output (last call wins) | `pdf(linearize:)`, `png(page:dpi:)`, `markdown()`, `toHTML()`, `json()`, `docx()`, `xlsx()`, `split(every:)` / `split(ranges:)` (a ZIP of PDFs) |

`sign` must be the last action, with a PDF output that is not linearized. `certificate` names an
uploaded PKCS#12 file; without it the server signs with a self-signed certificate. `appearance` is a
`SignAppearance(page:rect:text:)`, with `rect` as `[llx, lly, urx, ury]`. `policy` is a signature
policy, `"icp-brasil"` (ICP-Brasil AD-RB at `"B-B"`, AD-RT from `"B-T"`). `timestampAuthority` is your own RFC 3161 TSA,
`TimestampAuthority(url:username:password:token:)` (Basic or bearer, all but `url` optional), from `"B-T"`. `level` is the PAdES level
(`"B-B"`, the default, `"B-T"`, `"B-LT"` or `"B-LTA"`):

```swift
let signed = try await nexpdf.build(
    Instructions()
        .file("doc")
        .sign(certificate: "cert", password: "secret", reason: "Approved",
              appearance: SignAppearance(page: 0, rect: [36, 36, 236, 96], text: "Signed"))
        .pdf(),
    files: ["doc": .path("contract.pdf"), "cert": .path("signer.p12")])
```

`toDictionary()` returns the plain structure. `Instructions` is `Encodable`.

## Files

`CloudFile` is an enum:

- `.path("a.pdf")` reads a file from disk. The server sees its base name.
- `.bytes(data, name: "a.pdf")` sends bytes under the given name.
- `.url("https://example.com/a.pdf")` is downloaded by the server, not the client: it is sent as the
  text field `<name>_url` (for example `document_url`). Only `http` and `https` URLs are accepted,
  else `invalid_request` before sending.

The server detects the type from the bytes.

## Results

`CloudResult` has `data` (also `bytes`), `contentType`, `units` (units charged) and `requestID`.
`try result.save(to: "out.pdf")` writes the file. `result.text` is the body as a UTF-8 string,
for Markdown, HTML and JSON outputs.

## Errors

Every failure throws `NexPdfCloudError`:

```swift
do {
    _ = try await nexpdf.convertToPDF(.path("a.docx"))
} catch let e as NexPdfCloudError {
    print(e.status, e.code, e.message, e.requestID ?? "", e.retryAfter ?? 0)
}
```

- `status` is the HTTP status, or 0 for client-side and network errors.
- `code` is the API's code (`unauthorized`, `quota_exceeded`, `busy`, ...), or `missing_api_key`,
  `invalid_request` (checked before sending), `network`, `timeout` (`waitForJob`), or
  `http_<status>` for a non-JSON body.
- `retryAfter` holds the `Retry-After` seconds, when present.

- A body that cannot be read to the end is a `network` error; a 2xx answer that is not the JSON a method needs (`health`, `verifySignatures`, jobs, ...) is an error with the answer's status and code `http_<status>`.
- Cancelling the task throws `CancellationError` (never `network`) and is never retried.

### Retries

Up to `maxRetries` times, waiting `Retry-After` (seconds or an HTTP-date, at most 30 s), else 0.5 s,
1 s, 2 s, ... The same bytes are resent.

- Answers that mean "not done, try later" are retried for every method, POST included: `429
  rate_limited`, `429 concurrency_limited`, `503 busy`, `503 unavailable` and a `503` without a
  code. Never retried: `quota_exceeded`, `503 ai_unavailable`, `502`, `504`, `422` and other 4xx.
- GET and DELETE are also retried on any transport failure (connection errors, timeouts, resets, a
  body cut short), except cancellation.
- POST is retried on a transport failure only when it is known to have happened before the request
  was sent: DNS failure, connection refused, TLS failure, no network. A timeout (connect and read
  cannot be told apart), a reset after sending or a truncated body is reported as `network` and
  left to you, so a lost `202` from `createJob` or `batch` never starts a second job.
- Every POST carries `Idempotency-Key: <UUID v4>`, the same on every retry of one call (GET and
  DELETE send none). The API ignores it today; the rules above are what keep a retry safe.
- `timeout` limits each whole request (the client enforces it per request, whatever the session's
  own settings). The 10 s connect limit of the contract is not applied separately (URLSession has no
  per-request connect timeout), so a connect that hangs is cut by `timeout`.

### Client-side checks

Before any request, `invalid_request` is thrown for: a file field name outside `A-Za-z0-9_.-` or
not 1 to 64 characters long (`_url` counts for URL inputs), more than 25 fields in a request (24
files for `build`, `estimate`, `createJob`), more than 10 URL inputs, `merge` with fewer than 2 or
more than 20 files, and the `batch` limits above.

## Signing with a key you hold

`prepareSignature` + `completeSignature` keep the private key with you (a token, HSM, KMS, Keychain).

```swift
let p = try await nexpdf.prepareSignature(.path("contract.pdf"), certificate: .path("signer.pem"),
                                          options: ["name": "Ana", "level": "B-T", "policy": "icp-brasil",
                                                    "timestamp_authority": ["url": "https://act.example.com/tsp",
                                                                            "username": "u", "password": "p"]])
let tbs = Data(base64Encoded: p["to_be_signed"] as! String)!   // sign these bytes
let signature: Data = try sign(tbs)                             // see below
let signed = try await nexpdf.completeSignature(p["id"] as! String, signature: signature)
```

- `to_be_signed` is base64 text: decode it to bytes (the DER of the CMS signed attributes, starting
  `0x31`) and sign exactly those bytes. `to_be_signed_sha256` is the lower-case hex SHA-256 of the
  decoded bytes, for signers that take a digest. Never sign the base64 text or the hex.
- Always SHA-256 (also for a P-384 key). `completeSignature` takes the raw signature bytes and
  base64-encodes them itself.
- RSA: PKCS#1 v1.5 with SHA-256 (RSA-PSS is not accepted), the key's size in bytes. With
  Security.framework: `SecKeyCreateSignature(key, .rsaSignatureMessagePKCS1v15SHA256, tbs as CFData, &error)`.
  A raw "sign this digest" primitive (PKCS#11 `CKM_RSA_PKCS`, some KMS raw modes) needs the SHA-256
  `DigestInfo` prefix added by you; a hash-and-sign one (`CKM_SHA256_RSA_PKCS`, KMS `RSASSA_PKCS1_V1_5_SHA_256`) does not.
- ECDSA (P-256, P-384): DER `SEQUENCE { r, s }` or raw `r || s` (64 bytes for P-256, 96 for P-384)
  are both accepted. CryptoKit: `try P256.Signing.PrivateKey.signature(for: tbs).rawRepresentation`
  (raw) or `.derRepresentation` (DER). Security.framework:
  `SecKeyCreateSignature(key, .ecdsaSignatureMessageX962SHA256, tbs as CFData, &error)` (DER).
  PKCS#11 `CKM_ECDSA` / `CKM_ECDSA_SHA256` give raw (plain `CKM_ECDSA` takes the digest); AWS KMS
  `ECDSA_SHA_256` gives DER (use `MessageType: RAW` with the bytes, or `DIGEST` with the decoded
  `to_be_signed_sha256`).
- A signature that does not verify answers `422 processing_failed` and the prepared signature is
  kept, so you can send a corrected one. It lives `expiresIn` seconds (60 to 86400, default 3600), is
  consumed by a successful `completeSignature` and can be dropped with `deleteSignature`.

## Configuration

```swift
let nexpdf = try NexPdfCloud.Client(
    apiKey: "nxp_live_...",              // default: NEXPDF_API_KEY
    baseURL: "https://api.nexpdf.dev",  // default: NEXPDF_API_BASE, else this URL
    timeout: 300,                        // seconds, whole request
    maxRetries: 2
)
```

A missing key throws `missing_api_key`. You can also pass your own `session: URLSession`.

## Test keys

Keys starting with `nxp_test_` are for trying the API. Every PDF made with a test key carries the
watermark "NexPDF Cloud test key", and its forms and annotations are flattened. Excel and Word
editing needs a live key (`nxp_live_`). Use a live key in production.

## Tests

```sh
node ../conformance/mock-server.mjs 4010 &
NEXPDF_MOCK_URL=http://127.0.0.1:4010 ./test.sh
```

Docs: https://nexpdf.dev/docs/cloud
