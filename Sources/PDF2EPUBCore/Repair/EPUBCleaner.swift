import Foundation
import NaturalLanguage

public struct CleanReport: Sendable {
    public var output: URL
    /// Words corrected, as "old → new", in book order.
    public var corrections: [String]
    /// Paragraphs rejoined after a page break had split them.
    public var joins: Int
    public var warnings: [String]
}

public enum CleanError: Error, CustomStringConvertible {
    case cannotOpen(URL)
    case protected(URL)
    case noContent

    public var description: String {
        switch self {
        case .cannotOpen(let u): return "Could not open \(u.lastPathComponent) as an EPUB."
        case .protected(let u): return "\(u.lastPathComponent) is copy-protected, so its text can't be corrected."
        case .noContent: return "Found no text in this EPUB."
        }
    }
}

/// Proofreads an existing EPUB made from a scan: the same dictionary fixes and model
/// questions a PDF gets, without the OCR and layout stages. The book is edited in place, so
/// its styling, images, links and metadata come through untouched.
///
/// Unlike a PDF page, nothing says whether this text came from OCR. It may be a publisher's
/// own file, so the rules here are stricter than for scanned pages.
public final class EPUBCleaner {
    let options: ConversionOptions
    let log: Log
    let lexicon = Lexicon()
    public var cleaner: (any BlockCleaner)?

    public init(options: ConversionOptions, log: Log) {
        self.options = options
        self.log = log
    }

    /// "Book.epub" → "Book (cleaned).epub", never the original.
    public static func defaultOutput(for input: URL) -> URL {
        input.deletingLastPathComponent().appendingPathComponent(input.deletingPathExtension().lastPathComponent + " (cleaned).epub")
    }

    struct Document {
        var path: String
        var text: XHTMLText
        /// Contents lists repeat the headings, so they don't count as evidence of usage.
        var isContents: Bool
    }

    public func clean(input: URL, output: URL) async throws -> CleanReport {
        guard let data = try? Data(contentsOf: input), let zip = try? ZipReader(data) else { throw CleanError.cannotOpen(input) }
        guard !Self.isProtected(zip) else { throw CleanError.protected(input) }
        guard let package = Package(zip) else { throw CleanError.cannotOpen(input) }

        var documents: [Document] = []
        for item in package.documents {
            guard let data = try? zip.contents(item.path) else { continue }
            guard let text = XHTMLText(data) else { log.warn("\(item.path) isn't UTF-8 text; left as it was"); continue }
            documents.append(Document(path: item.path, text: text, isContents: item.isContents))
        }
        guard documents.contains(where: { !$0.text.passages.isEmpty }) else { throw CleanError.noContent }

        let (corrections, joins) = await proofread(&documents, fixedLayout: package.isFixedLayout)

        log.progress("writing", 0, 1)
        var edited: [String: Data] = [:]
        for d in documents where d.text.isEdited {
            let new = d.text.rendered()
            // Edits never touch markup except to join paragraphs, but make sure of it.
            if XMLParser(data: Data(d.text.bytes)).parse(), !XMLParser(data: new).parse() {
                log.warn("\(d.path): corrections would have damaged the file; left as it was")
                continue
            }
            edited[d.path] = new
        }
        if !edited.isEmpty, let opf = try? zip.contents(package.path) { edited[package.path] = Self.touch(opf) }

        var out = ZipWriter()
        out.add("mimetype", "application/epub+zip", compress: false)
        for e in zip.entries where e.name != "mimetype" {
            if let new = edited[e.name] { out.add(e.name, new) } else { out.add(copying: e) }
        }
        try out.finish().write(to: output, options: .atomic)
        log.progress("writing", 1, 1)
        return CleanReport(output: output, corrections: corrections, joins: joins, warnings: log.warnings)
    }

    // MARK: - Proofreading

    func proofread(_ documents: inout [Document], fixedLayout: Bool = false) async -> (corrections: [String], joins: Int) {
        // One block per passage, in book order. `page` is the file's number, for messages.
        var blocks: [Block] = []
        var origin: [(document: Int, passage: Int)] = []
        for (d, doc) in documents.enumerated() {
            for (p, passage) in doc.text.passages.enumerated() {
                blocks.append(Block(page: d, bbox: .zero, kind: passage.isHeading ? .heading(1) : .paragraph, text: doc.text.text(passage)))
                origin.append((d, p))
            }
        }
        let body = blocks.indices.filter { !documents[origin[$0].document].isContents }
        let sample = stride(from: 0, to: body.count, by: max(1, body.count / 200)).map { blocks[body[$0]].plainText }.joined(separator: "\n")
        lexicon.detectLanguage(from: sample)
        // A language the Mac has no dictionary for makes every word look misspelled.
        let quality = lexicon.quality(of: sample)
        guard quality.tokens < 50 || quality.score >= 0.5 else {
            log.warn("most words here aren't in this Mac's dictionaries (an uncommon language, or a very poor scan); left the text as it was")
            return ([], 0)
        }

        let suspects = OCRSuspects(lexicon: lexicon, lines: body.map { Line(text: blocks[$0].text, bbox: .zero, fontSize: 0) })
        let vocabulary = TextJoiner.vocabulary(from: body.map { blocks[$0].text })
        let context = LayoutContext(bodySize: [.textLayer: 10], lexicon: lexicon,
                                    hyphenatedWords: vocabulary.hyphenated, knownWords: vocabulary.words)
        for i in blocks.indices {
            log.progress("preparing", i / 2 + 1, blocks.count)
            let repaired = repair(blocks[i].text, context: context)
            if repaired != blocks[i].plainText, let patched = TextPatch.apply(to: blocks[i].text, newPlain: repaired) { blocks[i].text = patched }
            if suspects.hasSuspectWords(InlineStyle.stripSuperscripts(blocks[i].text)), !isForeign(blocks[i].plainText) {
                blocks[i].flags.insert(.lowConfidence)
            }
        }
        if !fixedLayout { markJoins(&blocks, documents: documents, origin: origin) }

        let fixer = OCRFixer(suspects: suspects)
        _ = fixer.applyCertainFixes(&blocks, log: log)
        if let cleaner {
            if let llm = cleaner as? LLMCleaner {
                llm.suspects = suspects
                llm.pageNoun = "section"
                llm.isStrict = true
                if let dir = options.keepIntermediate {
                    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                    llm.transcriptURL = dir.appendingPathComponent("llm-transcript.txt")
                }
            }
            await cleaner.clean(&blocks, log: log)
        }

        // Write it all back. Books typed with straight quotes keep them.
        let all = body.map { blocks[$0].plainText }.joined()
        let straight = all.filter { "'\"".contains($0) }.count > all.filter { "‘’“”".contains($0) }.count
        var corrections: [String] = []
        var joins: [String] = []
        for (i, at) in origin.enumerated() {
            let passage = documents[at.document].text.passages[at.passage]
            let changes = documents[at.document].text.rewrite(passage, to: blocks[i].text, straightQuotes: straight) ?? []
            corrections += changes.map { "\($0.old) → \($0.new)" }
        }
        for i in blocks.indices where blocks[i].continuesFromPrevious {
            join(i, blocks: blocks, document: &documents[origin[i].document].text, origin: origin, context: context)
            joins.append("\(blocks[i - 1].plainText.suffix(60)) ⏐ \(blocks[i].plainText.prefix(60))")
        }
        if let dir = options.keepIntermediate {
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try? corrections.joined(separator: "\n").write(to: dir.appendingPathComponent("corrections.txt"), atomically: true, encoding: .utf8)
            try? joins.joined(separator: "\n").write(to: dir.appendingPathComponent("joins.txt"), atomically: true, encoding: .utf8)
        }
        return (corrections, joins.count)
    }

    /// Repairs that need no judgment: a hyphen left over from a line end ("mathemati- cal"),
    /// Cyrillic look-alikes inside Latin words, half-read small caps, lost spaces.
    func repair(_ marked: String, context: LayoutContext) -> String {
        var t = InlineStyle.strip(marked)
        if t.contains("- ") || t.contains("¬") {
            let pattern = try! NSRegularExpression(pattern: #"(\p{L}{2,})(?:- |¬ ?)(\p{Ll}{2,})"#)
            for m in pattern.matches(in: t, range: NSRange(t.startIndex..., in: t)).reversed() {
                guard let whole = Range(m.range, in: t), let l = Range(m.range(at: 1), in: t), let r = Range(m.range(at: 2), in: t) else { continue }
                let left = String(t[l]), right = String(t[r])
                // "two- and three-year" is a real hyphen.
                guard !["and", "or", "to", "nor", "but"].contains(right), lexicon.isWord(left + right),
                      !TextJoiner.decideHyphen(left: left, right: right, nextIsLower: true, context: context).keepHyphen else { continue }
                t.replaceSubrange(whole, with: left + right)
            }
        }
        if t.unicodeScalars.contains(where: { (0x0400...0x04FF).contains($0.value) }) {
            // Only words that mix alphabets: real Russian, and Greek (α-helix), stay.
            for word in Set(t.split(whereSeparator: { !$0.isLetter }).map(String.init))
            where word.contains(where: \.isASCII) && word.unicodeScalars.contains(where: { (0x0400...0x04FF).contains($0.value) }) {
                let fixed = OCRTextRepair.fixScripts(word)
                if lexicon.isWord(fixed) { t = t.replacingOccurrences(of: word, with: fixed) }
            }
        }
        t = OCRTextRepair.fixSmallCaps(t, lexicon: lexicon)
        for token in Set(t.split(whereSeparator: { !$0.isLetter }).map(String.init)) where token.count >= 5 && !lexicon.isWord(token) {
            guard let split = lostSpace(token) else { continue }
            t = t.replacingOccurrences(of: #"(?<!\p{L})"# + token + #"(?!\p{L})"#, with: split, options: .regularExpression)
        }
        return t
    }

    /// "ofany" → "of any". Splitting a coinage ("lightsaber") or an old compound ("thereof")
    /// would change the author's word, so one half must be a little word that doesn't form
    /// compounds. Between two readings ("of the", "oft he"), two little words win.
    func lostSpace(_ word: String) -> String? {
        guard word.count >= 5, word.allSatisfy(\.isLowercase) else { return nil }
        let little: Set<String> = ["of", "the", "and", "that", "with", "from", "was", "is", "his", "her", "their", "which"]
        let splits = (2...(word.count - 2)).map { (String(word.prefix($0)), String(word.dropFirst($0))) }
            .filter { lexicon.isWord($0.0) && lexicon.isWord($0.1) }
        let both = splits.filter { little.contains($0.0) && little.contains($0.1) }
        guard let best = both.count == 1 ? both.first : splits.count == 1 ? splits.first : nil,
              little.contains(best.0) || little.contains(best.1), !["where", "there", "here"].contains(best.0) else { return nil }
        return best.0 + " " + best.1
    }

    /// A quotation in another language: its words aren't misreadings.
    func isForeign(_ text: String) -> Bool {
        let q = lexicon.quality(of: text)
        guard q.tokens >= 6, q.score < 0.6 else { return false }
        let recognizer = NLLanguageRecognizer()
        recognizer.processString(text)
        guard let language = recognizer.dominantLanguage?.rawValue, let mine = lexicon.languageCode else { return false }
        return !language.hasPrefix(mine)
    }

    // MARK: - Paragraphs split by a page break

    static let minJoinLength = 80

    func markJoins(_ blocks: inout [Block], documents: [Document], origin: [(document: Int, passage: Int)]) {
        var candidates: [Int: [Int]] = [:]
        var pairs: [Int: Int] = [:]
        for i in blocks.indices.dropFirst() where origin[i].document == origin[i - 1].document {
            let d = origin[i].document, text = documents[d].text
            guard let b = text.passages[origin[i].passage].paragraph, let a = text.passages[origin[i - 1].passage].paragraph,
                  a != b, text.paragraphs[b].follows == a else { continue }
            pairs[d, default: 0] += 1
            let before = InlineStyle.stripSuperscripts(blocks[i - 1].text).trimmingCharacters(in: .whitespaces)
            let after = InlineStyle.stripSuperscripts(blocks[i].text).trimmingCharacters(in: .whitespaces)
            // Line breaks inside mean verse or an address.
            guard !before.contains("\n"), !after.contains("\n") else { continue }
            // A scrap is more likely a misread page number ("ioo") than the end of a paragraph.
            guard after.count >= 12 || TextMetrics.endsSentence(after) else { continue }
            // Short lines are verse, addresses or headings; a number ends an index entry.
            guard before.count >= Self.minJoinLength, !TextMetrics.endsSentence(before),
                  let end = before.last, end.isLetter || ",;-—\u{2010}".contains(end) else { continue }
            if TextMetrics.startsLowercase(after) {
                blocks[i].continuesFromPrevious = true
                candidates[d, default: []].append(i)
            } else if after.count >= Self.minJoinLength, after.first?.isUppercase == true, Self.leavesHanging(before) {
                // "…the gift of the" / "Koreans…". Anything less could be a quotation or a
                // heading, and a wrong join does more harm than a missed one.
                blocks[i].flags.insert(.ambiguousJoin)
                candidates[d, default: []].append(i)
            }
        }
        // When most paragraphs "continue", the file is a poem or a glossary, not broken prose.
        for (d, list) in candidates where list.count >= 6 && Double(list.count) > 0.4 * Double(pairs[d] ?? 0) {
            for i in list { blocks[i].continuesFromPrevious = false; blocks[i].flags.remove(.ambiguousJoin) }
        }
    }

    /// Ends on a word no paragraph ends on.
    static func leavesHanging(_ text: String) -> Bool {
        let last = text.split(whereSeparator: \.isWhitespace).last.map { $0.lowercased() } ?? ""
        return ["the", "a", "an", "of", "and", "or", "to", "in", "on", "by", "for", "from", "with", "at", "as", "that", "than",
                "his", "her", "their", "its", "my", "our", "your", "was", "were", "is", "are"].contains(last)
    }

    func join(_ i: Int, blocks: [Block], document: inout XHTMLText, origin: [(document: Int, passage: Int)], context: LayoutContext) {
        let first = document.passages[origin[i - 1].passage], second = document.passages[origin[i].passage]
        guard let a = first.paragraph, let b = second.paragraph else { return }
        let before = InlineStyle.stripSuperscripts(blocks[i - 1].text).trimmingCharacters(in: .whitespaces)
        let after = InlineStyle.stripSuperscripts(blocks[i].text).trimmingCharacters(in: .whitespaces)
        var separator = " "
        if let end = before.last, "-\u{2010}—".contains(end) {
            separator = ""
            // Drop the hyphen if the word was only broken by the page, and any space around it.
            let left = TextJoiner.trailingWord(before, before: before.index(before: before.endIndex))
            let keep = end == "—" || before.dropLast().last?.isLetter != true
                || TextJoiner.decideHyphen(left: left, right: TextJoiner.leadingWord(after),
                                           nextIsLower: after.first?.isLowercase == true, context: context).keepHyphen
            for k in first.units.reversed() where !document.units[k].isAside {
                if document.units[k].text == " " { document.replaceUnit(k, with: ""); continue }
                if !keep, document.units[k].text == String(end) { document.replaceUnit(k, with: "") }
                break
            }
            for k in second.units {
                guard document.units[k].text == " " else { break }
                document.replaceUnit(k, with: "")
            }
        }
        document.join(b, onto: a, separator: separator)
    }

    // MARK: - The package

    /// Encrypted content means DRM. Obfuscated fonts are also listed as encrypted, harmlessly.
    static func isProtected(_ zip: ZipReader) -> Bool {
        if zip.entries.contains(where: \.isEncrypted) { return true }
        guard let data = try? zip.contents("META-INF/encryption.xml") else { return false }
        let xml = Elements(data)
        let fonts = ["http://www.idpf.org/2008/embedding", "http://ns.adobe.com/pdf/enc#RC"]
        // Key-wrapping methods also count: they only appear alongside DRM.
        return xml.all("EncryptionMethod").contains { !fonts.contains($0.attributes["Algorithm"] ?? "") }
    }

    struct Package {
        struct Item { var path: String; var isContents: Bool }
        var path: String
        var documents: [Item] = []
        var isFixedLayout = false

        init?(_ zip: ZipReader) {
            guard let container = try? zip.contents("META-INF/container.xml"),
                  let root = Elements(container).all("rootfile").first?.attributes["full-path"],
                  let opf = try? zip.contents(root) else { return nil }
            path = root
            let xml = Elements(opf)
            isFixedLayout = xml.all("meta").contains { $0.attributes["property"] == "rendition:layout" && $0.text.contains("pre-paginated") }
            var items: [String: Item] = [:]
            var order: [String] = []
            for e in xml.all("item") {
                guard let id = e.attributes["id"], let href = e.attributes["href"], let type = e.attributes["media-type"],
                      ["application/xhtml+xml", "application/x-dtbncx+xml", "text/html"].contains(type) else { continue }
                let nav = (e.attributes["properties"] ?? "").split(separator: " ").contains("nav") || type.contains("ncx")
                items[id] = Item(path: Self.resolve(href, from: root), isContents: nav)
                order.append(id)
            }
            // Reading order first, then whatever the spine leaves out (the contents, usually).
            var seen = Set<String>()
            for id in xml.all("itemref").compactMap({ $0.attributes["idref"] }) + order {
                if let item = items[id], seen.insert(item.path).inserted { documents.append(item) }
            }
        }

        static func resolve(_ href: String, from base: String) -> String {
            var parts = base.split(separator: "/").dropLast().map(String.init)
            for p in (href.removingPercentEncoding ?? href).split(separator: "/") {
                if p == ".." { _ = parts.popLast() } else if p != "." { parts.append(String(p)) }
            }
            return parts.joined(separator: "/")
        }
    }

    /// Updates the EPUB 3 modification date, as the spec asks of any changed book.
    static func touch(_ opf: Data) -> Data {
        guard let text = String(data: opf, encoding: .utf8) else { return opf }
        let now = ISO8601DateFormatter().string(from: Date())
        return Data(text.replacingOccurrences(of: #"(property\s*=\s*["']dcterms:modified["'][^>]*>)[^<]*"#, with: "$1\(now)",
                                              options: .regularExpression).utf8)
    }
}

/// A flat list of an XML file's elements, enough to read an EPUB's small metadata files.
final class Elements: NSObject, XMLParserDelegate {
    struct Element { var name: String; var attributes: [String: String]; var text = "" }
    private var elements: [Element] = []
    private var open: [Int] = []

    init(_ data: Data) {
        super.init()
        let parser = XMLParser(data: data)
        parser.delegate = self
        parser.parse()
    }

    func all(_ name: String) -> [Element] { elements.filter { $0.name == name } }

    func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName: String?, attributes: [String: String] = [:]) {
        open.append(elements.count)
        elements.append(Element(name: name.split(separator: ":").last.map(String.init) ?? name, attributes: attributes))
    }
    func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) { _ = open.popLast() }
    func parser(_ parser: XMLParser, foundCharacters string: String) { if let i = open.last { elements[i].text += string } }
}
