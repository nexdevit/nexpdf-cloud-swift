import Foundation

/// A JSON value, used by the `Instructions` builder.
public enum JSONValue: Encodable, Equatable, Sendable {
    case string(String)
    case int(Int)
    case double(Double)
    case bool(Bool)
    case array([JSONValue])
    case object([String: JSONValue])
    case null

    /// Converts a `JSONSerialization`-style value (`String`, numbers, `Bool`, arrays, dictionaries).
    public init(any value: Any) {
        switch value {
        case let v as JSONValue: self = v
        case let v as String: self = .string(v)
        case let v as Bool where type(of: value) == Bool.self: self = .bool(v)
        case let v as Int: self = .int(v)
        case let v as Double: self = .double(v)
        case let v as NSNumber:
            #if canImport(Darwin)
            if CFGetTypeID(v) == CFBooleanGetTypeID() { self = .bool(v.boolValue); return }
            if CFNumberIsFloatType(v) { self = .double(v.doubleValue); return }
            self = .int(v.intValue)
            #else
            self = v.doubleValue == Double(v.intValue) ? .int(v.intValue) : .double(v.doubleValue)
            #endif
        case let v as [Any]: self = .array(v.map { JSONValue(any: $0) })
        case let v as [String: Any]: self = .object(v.mapValues { JSONValue(any: $0) })
        default: self = .null
        }
    }

    /// The `JSONSerialization`-style value.
    public var anyValue: Any {
        switch self {
        case .string(let v): return v
        case .int(let v): return v
        case .double(let v): return v
        case .bool(let v): return v
        case .array(let v): return v.map(\.anyValue)
        case .object(let v): return v.mapValues(\.anyValue)
        case .null: return NSNull()
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .string(let v): try c.encode(v)
        case .int(let v): try c.encode(v)
        case .double(let v): try c.encode(v)
        case .bool(let v): try c.encode(v)
        case .array(let v): try c.encode(v)
        case .object(let v): try c.encode(v)
        case .null: try c.encodeNil()
        }
    }
}

/// `[{"start": s, "end": e}, ...]`, as `/v1/split` and the split output take ranges.
func splitRanges(_ ranges: [(start: Int, end: Int)]) -> JSONValue {
    .array(ranges.map { .object(["start": .int($0.start), "end": .int($0.end)]) })
}

/// How `redact` reads its query.
public enum RedactMode: String, Sendable {
    case text, regex, pattern
}

/// Where a visible signature is drawn (the `appearance` of `sign`).
public struct SignAppearance: Equatable, Sendable {
    /// The page (0-based); `nil` leaves it to the server.
    public var page: Int?
    /// `[llx, lly, urx, ury]` in PDF points.
    public var rect: [Double]
    /// The text drawn in the rectangle.
    public var text: String?

    public init(page: Int? = nil, rect: [Double], text: String? = nil) {
        self.page = page
        self.rect = rect
        self.text = text
    }

    var jsonValue: JSONValue {
        var obj: [String: JSONValue] = ["rect": .array(rect.map(JSONValue.double))]
        if let page { obj["page"] = .int(page) }
        if let text { obj["text"] = .string(text) }
        return .object(obj)
    }
}

/// Your own RFC 3161 time-stamp authority for `sign(timestampAuthority:)`, for example an
/// ICP-Brasil ACT you have a contract with: HTTP Basic (`username`, `password`) or a bearer
/// `token`. Credentials are only sent over https and it needs level `B-T` or above; the API checks
/// both. `nil` fields are left out of the JSON.
public struct TimestampAuthority: Equatable, Sendable {
    /// The authority's URL.
    public var url: String
    /// The HTTP Basic user name.
    public var username: String?
    /// The HTTP Basic password.
    public var password: String?
    /// A bearer token (instead of a user name and password).
    public var token: String?

    public init(url: String, username: String? = nil, password: String? = nil, token: String? = nil) {
        self.url = url
        self.username = username
        self.password = password
        self.token = token
    }

    var jsonValue: JSONValue {
        var obj: [String: JSONValue] = ["url": .string(url)]
        if let username { obj["username"] = .string(username) }
        if let password { obj["password"] = .string(password) }
        if let token { obj["token"] = .string(token) }
        return .object(obj)
    }
}

/// Builds the JSON of `/v1/build`. A value type: each method returns an updated copy.
/// Optional parameters left `nil` are left out of the JSON.
///
/// ```swift
/// let ins = Instructions()
///     .file("doc", pages: (0, -1))
///     .html("cover")
///     .redact("email", mode: .pattern)
///     .watermark("CONFIDENTIAL")
///     .encrypt("owner-secret", userPassword: "reader")
///     .pdf(linearize: true)
/// ```
public struct Instructions: Encodable, Equatable, Sendable {
    private var parts: [JSONValue] = []
    private var actions: [JSONValue] = []
    private var output: JSONValue?

    public init() {}

    private func with(_ change: (inout Instructions) -> Void) -> Instructions {
        var copy = self
        change(&copy)
        return copy
    }

    private func action(_ type: String, _ fields: [String: JSONValue?] = [:]) -> Instructions {
        var obj: [String: JSONValue] = ["type": .string(type)]
        for (k, v) in fields { if let v { obj[k] = v } }
        return with { $0.actions.append(.object(obj)) }
    }

    private func out(_ type: String, _ fields: [String: JSONValue?] = [:]) -> Instructions {
        var obj: [String: JSONValue] = ["type": .string(type)]
        for (k, v) in fields { if let v { obj[k] = v } }
        return with { $0.output = .object(obj) }
    }

    // MARK: Parts

    /// A part read from the file sent under `name`. `pages` is `(start, end)`, 0-based;
    /// negative counts from the end (-1 is the last page).
    public func file(_ name: String, pages: (start: Int, end: Int)? = nil, password: String? = nil) -> Instructions {
        var obj: [String: JSONValue] = ["file": .string(name)]
        if let pages { obj["pages"] = .object(["start": .int(pages.start), "end": .int(pages.end)]) }
        if let password { obj["password"] = .string(password) }
        return with { $0.parts.append(.object(obj)) }
    }

    /// A part converted from the HTML page sent under `name`.
    public func html(_ name: String) -> Instructions {
        with { $0.parts.append(.object(["html": .string(name)])) }
    }

    // MARK: Actions

    /// Adds a text layer; `languages` is like `"eng+por"`.
    public func ocr(languages: String? = nil) -> Instructions {
        action("ocr", ["languages": languages.map(JSONValue.string)])
    }

    /// Stamps text on every page.
    public func watermark(_ text: String) -> Instructions {
        action("watermark", ["text": .string(text)])
    }

    /// Turns pages (0-based; `nil` is every page) by a multiple of 90 degrees.
    public func rotate(_ degrees: Int, pages: [Int]? = nil) -> Instructions {
        action("rotate", ["degrees": .int(degrees), "pages": pages.map { .array($0.map(JSONValue.int)) }])
    }

    /// Removes pages (0-based).
    public func deletePages(_ pages: [Int]) -> Instructions {
        action("delete_pages", ["pages": .array(pages.map(JSONValue.int))])
    }

    /// Burns annotations into the page content.
    public func flattenAnnotations() -> Instructions { action("flatten_annotations") }

    /// Burns form fields into the page content.
    public func flattenForms() -> Instructions { action("flatten_forms") }

    /// Fills form fields: `["name": "Ana", "agree": true]`.
    public func fillForm(_ values: [String: Any]) -> Instructions {
        action("fill_form", ["values": JSONValue(any: values)])
    }

    /// Finds and removes text.
    public func redact(_ query: String, mode: RedactMode? = nil, fillWhite: Bool? = nil) -> Instructions {
        action("redact", ["query": .string(query), "mode": mode.map { .string($0.rawValue) }, "fill_white": fillWhite.map(JSONValue.bool)])
    }

    /// Converts to PDF/A; `level` is like `"2b"`.
    public func pdfa(level: String? = nil) -> Instructions {
        action("pdfa", ["level": level.map(JSONValue.string)])
    }

    /// Makes the document PDF/UA (accessible).
    public func pdfua(part: Int? = nil, lang: String? = nil) -> Instructions {
        action("pdfua", ["part": part.map(JSONValue.int), "lang": lang.map(JSONValue.string)])
    }

    /// Shrinks the file.
    public func optimize() -> Instructions { action("optimize") }

    /// AES-256 encryption. Must be the last action, with PDF output.
    public func encrypt(_ ownerPassword: String, userPassword: String? = nil, permissions: Int? = nil) -> Instructions {
        action("encrypt", ["owner_password": .string(ownerPassword), "user_password": userPassword.map(JSONValue.string),
                           "permissions": permissions.map(JSONValue.int)])
    }

    /// Signs the PDF digitally. `certificate` names an uploaded PKCS#12 file; without it the server
    /// signs with a self-signed certificate. Must be the last action, with a PDF output that is
    /// not linearized. `level` is the PAdES level: `B-B` (the server's default), `B-T`, `B-LT` or
    /// `B-LTA`. `policy` is a signature policy: `icp-brasil` (ICP-Brasil AD-RB at `B-B`, AD-RT
    /// from `B-T`). `timestampAuthority` is your own RFC 3161 time-stamp authority (`B-T` or above).
    public func sign(certificate: String? = nil, password: String? = nil, name: String? = nil, reason: String? = nil,
                     location: String? = nil, contact: String? = nil, field: String? = nil,
                     appearance: SignAppearance? = nil, level: String? = nil, policy: String? = nil,
                     timestampAuthority: TimestampAuthority? = nil) -> Instructions {
        action("sign", ["certificate": certificate.map(JSONValue.string), "password": password.map(JSONValue.string),
                        "name": name.map(JSONValue.string), "reason": reason.map(JSONValue.string),
                        "location": location.map(JSONValue.string), "contact": contact.map(JSONValue.string),
                        "field": field.map(JSONValue.string), "appearance": appearance?.jsonValue,
                        "level": level.map(JSONValue.string), "policy": policy.map(JSONValue.string),
                        "timestamp_authority": timestampAuthority?.jsonValue])
    }

    // MARK: Outputs (the last call wins)

    /// PDF output (the server's default).
    public func pdf(linearize: Bool? = nil) -> Instructions {
        out("pdf", ["linearize": linearize.map(JSONValue.bool)])
    }

    /// A PNG image of one page.
    public func png(page: Int? = nil, dpi: Double? = nil) -> Instructions {
        out("png", ["page": page.map(JSONValue.int), "dpi": dpi.map(JSONValue.double)])
    }

    /// Markdown output.
    public func markdown() -> Instructions { out("markdown") }

    /// HTML output (`html(_:)` adds an HTML part).
    public func toHTML() -> Instructions { out("html") }

    /// JSON output.
    public func json() -> Instructions { out("json") }

    /// Word output.
    public func docx() -> Instructions { out("docx") }

    /// Excel output.
    public func xlsx() -> Instructions { out("xlsx") }

    /// A ZIP of PDFs (`part-1.pdf`, `part-2.pdf`, ...): every `every` pages, or one part per
    /// `(start, end)` range (0-based; negative counts from the end). Give one of the two.
    public func split(every: Int? = nil, ranges: [(start: Int, end: Int)]? = nil) -> Instructions {
        out("split", ["every": every.map(JSONValue.int), "ranges": ranges.map(splitRanges)])
    }

    // MARK: Plain structure

    /// The structure as a `JSONValue`: `parts`, plus `actions` when any and `output` when set.
    public var jsonValue: JSONValue {
        var obj: [String: JSONValue] = ["parts": .array(parts)]
        if !actions.isEmpty { obj["actions"] = .array(actions) }
        if let output { obj["output"] = output }
        return .object(obj)
    }

    /// The plain structure, as `JSONSerialization` would read it.
    public func toDictionary() -> [String: Any] {
        jsonValue.anyValue as? [String: Any] ?? [:]
    }

    public func encode(to encoder: Encoder) throws {
        try jsonValue.encode(to: encoder)
    }
}
