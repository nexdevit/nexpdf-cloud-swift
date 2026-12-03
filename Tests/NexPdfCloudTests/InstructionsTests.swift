import XCTest
import Foundation
@testable import NexPdfCloud

final class InstructionsTests: XCTestCase {
    static let scenario5 = Instructions()
        .file("doc", pages: (0, -1))
        .html("cover")
        .redact("email", mode: .pattern)
        .watermark("CONFIDENTIAL")
        .encrypt("owner-secret", userPassword: "reader")
        .pdf(linearize: true)

    static let scenario5JSON = """
    {"parts":[{"file":"doc","pages":{"start":0,"end":-1}},{"html":"cover"}],
     "actions":[{"type":"redact","query":"email","mode":"pattern"},
                {"type":"watermark","text":"CONFIDENTIAL"},
                {"type":"encrypt","owner_password":"owner-secret","user_password":"reader"}],
     "output":{"type":"pdf","linearize":true}}
    """

    static let scenario18 = Instructions()
        .file("doc")
        .sign(certificate: "cert", password: "segredo", reason: "Approved",
              appearance: SignAppearance(page: 0, rect: [36, 36, 236, 96], text: "Signed"))
        .pdf()

    static let scenario18JSON = """
    {"parts":[{"file":"doc"}],
     "actions":[{"type":"sign","certificate":"cert","password":"segredo","reason":"Approved",
                 "appearance":{"page":0,"rect":[36,36,236,96],"text":"Signed"}}],
     "output":{"type":"pdf"}}
    """

    func assertJSON(_ ins: Instructions, _ want: String, file: StaticString = #filePath, line: UInt = #line) throws {
        let data = try JSONEncoder().encode(ins)
        XCTAssertFalse(String(decoding: data, as: UTF8.self).contains("null"), file: file, line: line)
        let got = try JSONSerialization.jsonObject(with: data)
        let exp = try JSONSerialization.jsonObject(with: Data(want.utf8))
        XCTAssertTrue(jsonEqual(got, exp), "got \(String(decoding: data, as: UTF8.self))", file: file, line: line)
        // The dictionary form matches too.
        XCTAssertTrue(jsonEqual(ins.toDictionary(), exp), file: file, line: line)
    }

    func testScenario5() throws {
        try assertJSON(Self.scenario5, Self.scenario5JSON)
    }

    func testEmpty() throws {
        try assertJSON(Instructions().file("a"), #"{"parts":[{"file":"a"}]}"#)
    }

    func testScenario18() throws {
        try assertJSON(Self.scenario18, Self.scenario18JSON)
    }

    func testParts() throws {
        try assertJSON(Instructions().file("a", pages: (1, 2), password: "pw").html("h"),
                       #"{"parts":[{"file":"a","password":"pw","pages":{"start":1,"end":2}},{"html":"h"}]}"#)
    }

    func testActions() throws {
        let base = Instructions().file("a")
        let cases: [(Instructions, String)] = [
            (base.ocr(), #"{"type":"ocr"}"#),
            (base.ocr(languages: "eng+por"), #"{"type":"ocr","languages":"eng+por"}"#),
            (base.watermark("X"), #"{"type":"watermark","text":"X"}"#),
            (base.rotate(90), #"{"type":"rotate","degrees":90}"#),
            (base.rotate(-90, pages: [0, 2]), #"{"type":"rotate","degrees":-90,"pages":[0,2]}"#),
            (base.deletePages([1, 3]), #"{"type":"delete_pages","pages":[1,3]}"#),
            (base.flattenAnnotations(), #"{"type":"flatten_annotations"}"#),
            (base.flattenForms(), #"{"type":"flatten_forms"}"#),
            (base.fillForm(["name": "Ana", "ok": true]), #"{"type":"fill_form","values":{"name":"Ana","ok":true}}"#),
            (base.redact("secret"), #"{"type":"redact","query":"secret"}"#),
            (base.redact("\\d+", mode: .regex, fillWhite: true), #"{"type":"redact","query":"\\d+","mode":"regex","fill_white":true}"#),
            (base.pdfa(), #"{"type":"pdfa"}"#),
            (base.pdfa(level: "2b"), #"{"type":"pdfa","level":"2b"}"#),
            (base.pdfua(), #"{"type":"pdfua"}"#),
            (base.pdfua(part: 1, lang: "en-US"), #"{"type":"pdfua","part":1,"lang":"en-US"}"#),
            (base.optimize(), #"{"type":"optimize"}"#),
            (base.encrypt("o"), #"{"type":"encrypt","owner_password":"o"}"#),
            (base.encrypt("o", userPassword: "u", permissions: 4), #"{"type":"encrypt","owner_password":"o","user_password":"u","permissions":4}"#),
            (base.sign(), #"{"type":"sign"}"#),
            (base.sign(name: "N", location: "L", contact: "C", field: "F", appearance: SignAppearance(rect: [1, 2, 3, 4])),
             #"{"type":"sign","name":"N","location":"L","contact":"C","field":"F","appearance":{"rect":[1,2,3,4]}}"#),
        ]
        for (ins, want) in cases {
            try assertJSON(ins, #"{"parts":[{"file":"a"}],"actions":["# + want + "]}")
        }
    }

    func testOutputs() throws {
        let base = Instructions().file("a")
        let cases: [(Instructions, String)] = [
            (base.pdf(), #"{"type":"pdf"}"#),
            (base.pdf(linearize: true), #"{"type":"pdf","linearize":true}"#),
            (base.png(), #"{"type":"png"}"#),
            (base.png(page: 2, dpi: 150), #"{"type":"png","page":2,"dpi":150}"#),
            (base.markdown(), #"{"type":"markdown"}"#),
            (base.toHTML(), #"{"type":"html"}"#),
            (base.json(), #"{"type":"json"}"#),
            (base.docx(), #"{"type":"docx"}"#),
            (base.xlsx(), #"{"type":"xlsx"}"#),
            (base.pdf().markdown(), #"{"type":"markdown"}"#),
            (base.split(every: 2), #"{"type":"split","every":2}"#),
            (base.split(ranges: [(0, 0), (1, -1)]), #"{"type":"split","ranges":[{"start":0,"end":0},{"start":1,"end":-1}]}"#),
        ]
        for (ins, want) in cases {
            try assertJSON(ins, #"{"parts":[{"file":"a"}],"output":"# + want + "}")
        }
    }

    func testBuilderIsAValue() {
        let a = Instructions().file("a")
        _ = a.markdown()
        XCTAssertNil(a.toDictionary()["output"])
    }
}
