import Testing
import Foundation
@testable import PDF2EPUBCore

private func xhtml(_ body: String) -> String {
    "<?xml version=\"1.0\" encoding=\"utf-8\"?>\n<!DOCTYPE html>\n<html xmlns=\"http://www.w3.org/1999/xhtml\"><head><title>tumed</title></head>\n<body>\(body)</body></html>"
}

@Suite struct XHTMLTextTests {
    func parse(_ body: String) -> XHTMLText { XHTMLText(Data(xhtml(body).utf8))! }

    /// Rewrites the only passage and returns the body that results.
    func edit(_ body: String, _ change: (String) -> String, straight: Bool = false) -> String? {
        var t = parse(body)
        guard t.rewrite(t.passages[0], to: change(t.text(t.passages[0])), straightQuotes: straight) != nil else { return nil }
        let s = String(decoding: t.rendered(), as: UTF8.self)
        return String(s[s.range(of: "<body>")!.upperBound..<s.range(of: "</body>")!.lowerBound])
    }

    @Test func untouchedFilesComeBackByteForByte() {
        let t = parse("<p class='a > b'>One&nbsp;&amp; <i>two</i><!-- <p>no</p> --><br/>\r\n  three&#8217;s</p>")
        #expect(t.rendered() == Data(t.bytes))
        #expect(!t.isEdited)
        #expect(t.passages.map { t.text($0) } == ["One\u{00A0}& two\n three’s"])
    }

    @Test func editsKeepMarkupEntitiesAndWhitespace() {
        #expect(edit("<p>He <i>tu</i>med&nbsp;slowly,\n   &amp; left.</p>") { $0.replacingOccurrences(of: "tumed", with: "turned") }
            == "<p>He <i>tur</i>ned&nbsp;slowly,\n   &amp; left.</p>")
        #expect(edit("<p>ofthe <b>day</b></p>") { $0.replacingOccurrences(of: "ofthe", with: "of the") } == "<p>of the <b>day</b></p>")
        // Anything written is escaped.
        #expect(edit("<p>a x b</p>") { $0.replacingOccurrences(of: "x", with: "<") } == "<p>a &lt; b</p>")
    }

    @Test func imagesAndLineBreaksCannotBeEdited() {
        #expect(edit("<p>one<img src=\"a.png\"/>two</p>") { $0.replacingOccurrences(of: "\u{FFFC}", with: "") } == nil)
        #expect(edit("<p>one<br/>two</p>") { $0.replacingOccurrences(of: "\n", with: " ") } == nil)
    }

    @Test func straightQuotedBooksKeepStraightQuotes() {
        #expect(edit("<p>It's return d</p>", { _ in "It’s return’d" }, straight: true) == "<p>It's return'd</p>")
        // Curly quotes the book already has aren't "corrected" along the way.
        #expect(edit("<p>‘a’ tumed</p>", { $0.replacingOccurrences(of: "tumed", with: "turned") }, straight: true) == "<p>‘a’ turned</p>")
    }

    @Test func codeStylesAndHeadsAreNotText() {
        let t = parse("<style>tumed</style><pre>tumed</pre><p>see <code>tumed</code> now</p>")
        #expect(t.passages.map { t.text($0) } == ["see \u{FFFC} now"])
    }

    @Test func noteNumbersAndPageMarkersAreAsides() {
        let t = parse("<p>some<span class=\"pagenum\">[12]</span>thing<sup>3</sup></p>")
        #expect(InlineStyle.stripSuperscripts(t.text(t.passages[0])) == "something")
    }

    @Test func refusesOtherEncodings() {
        #expect(XHTMLText(xhtml("<p>é</p>").data(using: .utf16)!) == nil)
    }

    @Test func survivesMalformedInput() {
        for s in ["", "<", "<p", "<!", "<p>a</b></p></p>", "&", "<p>&;&#x;&#xFFFFFFFF;</p>", "<![CDATA[", "<!--"] {
            let t = XHTMLText(Data(s.utf8))
            #expect(t?.rendered() == Data(s.utf8))
        }
    }
}

@Suite struct ZipReaderTests {
    @Test func roundTripsWithTheWriter() throws {
        var w = ZipWriter()
        w.add("mimetype", "application/epub+zip", compress: false)
        w.add("a/é.txt", String(repeating: "hello ", count: 500))
        w.add("empty", "")
        let first = try ZipReader(w.finish())
        var copy = ZipWriter()
        for e in first.entries { copy.add(copying: e) }
        let second = try ZipReader(copy.finish())
        #expect(second.entries.map(\.name) == ["mimetype", "a/é.txt", "empty"])
        #expect(try second.contents("a/é.txt") == Data(String(repeating: "hello ", count: 500).utf8))
        #expect(copy.finish() == w.finish())
    }

    @Test func rejectsDamagedArchives() throws {
        var w = ZipWriter()
        w.add("a", String(repeating: "hello ", count: 500))
        let good = w.finish()
        #expect(throws: (any Error).self) { try ZipReader(Data("not a zip".utf8)) }
        #expect(throws: (any Error).self) { try ZipReader(good.dropFirst(40)) }
        var flipped = good
        flipped[40] ^= 0xFF
        let z = try ZipReader(flipped)
        #expect(throws: (any Error).self) { try z.contents("a") }
    }
}

@Suite struct EPUBCleanerTests {
    /// Enough ordinary prose to establish the language and the book's vocabulary.
    static let filler = (0..<6).map { _ in
        "<p>The foreigner turned slowly to the window and looked at the modern garden. He turned again; a foreigner in a modern house is always watched by the neighbours.</p>"
    }.joined(separator: "\n")

    func clean(_ body: String, fixedLayout: Bool = false) async -> (body: String, corrections: [String], joins: Int) {
        var docs = [EPUBCleaner.Document(path: "a.xhtml", text: XHTMLText(Data(xhtml(Self.filler + "@" + body).utf8))!, isContents: false)]
        let r = await EPUBCleaner(options: ConversionOptions(), log: Log(verbose: false)).proofread(&docs, fixedLayout: fixedLayout)
        let s = String(decoding: docs[0].text.rendered(), as: UTF8.self)
        return (String(s[s.range(of: "</p>@")!.upperBound..<s.range(of: "</body>")!.lowerBound]), r.corrections, r.joins)
    }

    @Test func fixesMisreadings() async {
        let r = await clean("<p>The <i>forcigner</i> arrived. Simultancusly the mathemati- cal clock struck ofthe hour.</p>")
        #expect(r.body == "<p>The <i>foreigner</i> arrived. Simultaneously the mathematical clock struck of the hour.</p>")
        #expect(r.corrections.contains("forcigner → foreigner"))
    }

    @Test func leavesTheAuthorsWordsAlone() async {
        for body in ["<p>He drew his lightsaber, unnumber’d and thereof, with two- and three-year olds in to-day’s rhetorick.</p>",
                     "<p>Il est impossible de comprendre la différente manière dont les generales parlent.</p>",
                     "<p>The α-helix and Москва, by Peroz of Clytæmnestra.</p>"] {
            let r = await clean(body)
            #expect(r.body == body)
            #expect(r.corrections.isEmpty)
        }
    }

    static let half = "The ambassadors came at last to the capital, where the whole court had gathered to see the"

    @Test func rejoinsParagraphsSplitByAPage() async {
        #expect(await clean("<p>\(Self.half)</p>\n<p class=\"x\">horses and the gifts.</p>").body == "<p>\(Self.half) \nhorses and the gifts.</p>")
        // Page markers stay, links to the second paragraph still land, hyphens close up.
        let r = await clean("<p>\(Self.half) neigh- </p><a id=\"p9\"></a><p id=\"q\">bours arrive.</p>")
        #expect(r.joins == 1)
        #expect(r.body == "<p>\(Self.half) neigh<a id=\"p9\"></a><span id=\"q\"></span>bours arrive.</p>")
    }

    @Test func leavesRealParagraphBreaks() async {
        for body in ["<p>\(Self.half) horses.</p><p>and then they left.</p>",        // ended sentence
                     "<p>shall I compare thee,</p><p>to a summer day</p>",            // verse
                     "<p>\(Self.half)</p><h2>interlude</h2><p>horses.</p>",           // something between
                     "<p>\(Self.half)</p><div><p>horses.</p></div>",
                     "<p>\(Self.half)</p><p>ioo</p>",                                // misread page number
                     "<p>\(Self.half) 12, 45</p><p>abbots, 9</p>"] {                  // index
            let r = await clean(body)
            #expect(r.body == body)
            #expect(r.joins == 0)
        }
        let fixed = await clean("<p>\(Self.half)</p><p>horses.</p>", fixedLayout: true)
        #expect(fixed.joins == 0)
    }

    @Test func modelIsAskedOnlySafeQuestions() {
        let verse = "<p>Your marchesite, your tutie, your magnesia, your toad, your crow,<br/>your dragon and your panther,</p><p>and worlds of other strange ingredients,<br/>would burst a man to name</p>"
        let capital = "Koreans of the ninth century had a tradition that a suit of mail had once fallen from the sky.</p>"
        let body = verse + "<p>\(Self.half)</p><p>\(capital)<p>\(Self.half) court</p><p>\(capital)"
        let doc = EPUBCleaner.Document(path: "a", text: XHTMLText(Data(xhtml(body).utf8))!, isContents: false)
        var blocks = doc.text.passages.map { Block(page: 0, bbox: .zero, kind: .paragraph, text: doc.text.text($0)) }
        EPUBCleaner(options: ConversionOptions(), log: Log(verbose: false))
            .markJoins(&blocks, documents: [doc], origin: blocks.indices.map { (0, $0) })
        let joined = blocks.indices.filter { blocks[$0].continuesFromPrevious }
        let asked = blocks.indices.filter { blocks[$0].flags.contains(.ambiguousJoin) }
        #expect(joined.isEmpty)
        #expect(asked == [3])
    }

    @Test func modelFixesAreHeldToRealWords() {
        var block = Block(page: 0, bbox: .zero, kind: .paragraph, text: "a speech45 in Vktnchou,46 and return d to it")
        block.flags.insert(.lowConfidence)
        let llm = LLMCleaner(model: .default, suspects: OCRSuspects(lexicon: Lexicon(), lines: []))
        func fragments() -> [String] { llm.makeTasks([block]).compactMap { if case .fix(_, let f) = $0 { f } else { nil } } }
        #expect(fragments().contains("speech45"))
        #expect(llm.accepts("C'"))
        llm.isStrict = true
        #expect(fragments() == ["return d"])
        #expect(llm.accepts("return’d") && llm.accepts("’Tis") && llm.accepts("turned"))
        #expect(!llm.accepts("C'") && !llm.accepts("oe") && !llm.accepts("S–s"))
    }

    // MARK: Whole files

    func epub(encryption: String? = nil) -> Data {
        var w = ZipWriter()
        w.add("mimetype", "application/epub+zip", compress: false)
        w.add("META-INF/container.xml", "<container xmlns=\"urn:oasis:names:tc:opendocument:xmlns:container\"><rootfiles><rootfile full-path=\"OPS/book.opf\"/></rootfiles></container>")
        if let encryption {
            w.add("META-INF/encryption.xml", "<encryption xmlns:enc=\"e\"><enc:EncryptedData><enc:EncryptionMethod Algorithm=\"\(encryption)\"/></enc:EncryptedData></encryption>")
        }
        w.add("OPS/book.opf", "<package><metadata><meta property=\"dcterms:modified\">2001-01-01T00:00:00Z</meta></metadata><manifest><item id=\"c\" href=\"text/ch%201.xhtml\" media-type=\"application/xhtml+xml\"/><item id=\"i\" href=\"i.png\" media-type=\"image/png\"/></manifest><spine><itemref idref=\"c\"/></spine></package>")
        w.add("OPS/text/ch 1.xhtml", xhtml(Self.filler + "<p>A forcigner.</p>"))
        w.add("OPS/i.png", Data([1, 2, 3]))
        return w.finish()
    }

    func run(_ data: Data) async throws -> (CleanReport, ZipReader) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let input = dir.appendingPathComponent("My Book.epub")
        try data.write(to: input)
        let output = EPUBCleaner.defaultOutput(for: input)
        #expect(output.lastPathComponent == "My Book (cleaned).epub")
        let report = try await EPUBCleaner(options: ConversionOptions(), log: Log(verbose: false)).clean(input: input, output: output)
        #expect(try Data(contentsOf: input) == data)
        return (report, try ZipReader(Data(contentsOf: output)))
    }

    @Test func rewritesOnlyWhatChanged() async throws {
        let before = try ZipReader(epub())
        let (report, after) = try await run(epub())
        #expect(report.corrections == ["forcigner. → foreigner."])
        #expect(after.entries.map(\.name) == before.entries.map(\.name))
        #expect(String(decoding: try after.contents("OPS/text/ch 1.xhtml")!, as: UTF8.self).contains("<p>A foreigner.</p>"))
        #expect(try after.contents("OPS/i.png") == Data([1, 2, 3]))
        #expect(!String(decoding: try after.contents("OPS/book.opf")!, as: UTF8.self).contains("2001"))
    }

    @Test func refusesCopyProtectionButNotObfuscatedFonts() async throws {
        await #expect(throws: CleanError.self) { try await run(epub(encryption: "http://www.w3.org/2001/04/xmlenc#aes128-cbc")) }
        _ = try await run(epub(encryption: "http://www.idpf.org/2008/embedding"))
    }
}
