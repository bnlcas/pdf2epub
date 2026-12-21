import Foundation

/// The readable text of an XHTML (or NCX) file, with every character tied to the bytes it
/// came from, so corrections can be written back without touching anything else: markup,
/// attributes, entities and whitespace stay byte for byte as they were.
struct XHTMLText {
    /// One visible character (or whitespace run, entity, or embedded object) in the source.
    struct Unit {
        /// What the cleanup code sees. Usually one character.
        let text: String
        let range: Range<Int>
        /// Note references and page markers: not part of the sentence around them.
        let isAside: Bool
        /// A line break, image or code span. Text around it may change; it may not.
        let isFixed: Bool
        /// What to write instead of the source bytes, once edited.
        var replacement: String?
    }

    /// Text between two block-level tags, or a slice of it when it is very long.
    struct Passage {
        var units: Range<Int>
        var isHeading: Bool
        /// Index into `paragraphs`, for text directly inside a <p>.
        var paragraph: Int?
    }

    struct Paragraph {
        var openTag: Range<Int>
        var closeTag: Range<Int>?
        /// The <p> right before this one, when nothing but page markers lies between.
        var follows: Int?
    }

    private(set) var bytes: [UInt8]
    private(set) var units: [Unit] = []
    private(set) var passages: [Passage] = []
    private(set) var paragraphs: [Paragraph] = []
    private var tagEdits: [(range: Range<Int>, text: String)] = []

    /// Nil when the file isn't UTF-8 (EPUB also allows UTF-16, which is vanishingly rare).
    init?(_ data: Data) {
        guard String(data: data, encoding: .utf8) != nil else { return nil }
        bytes = [UInt8](data)
        let head = String(decoding: bytes.prefix(200), as: UTF8.self).lowercased()
        if let r = head.range(of: #"^\s*<\?xml[^>]*encoding\s*=\s*["'][^"']+"#, options: .regularExpression),
           !head[r].contains("utf-8"), !head[r].contains("ascii"), bytes.contains(where: { $0 >= 0x80 }) { return nil }
        scan()
    }

    // MARK: - Reading

    /// Tags that sit inside a line of text. Everything else ends the passage.
    static let inline: Set<String> = [
        "a", "abbr", "acronym", "b", "bdi", "bdo", "big", "br", "cite", "del", "dfn", "em", "font", "i", "img", "ins",
        "label", "mark", "q", "ruby", "s", "small", "span", "strike", "strong", "sub", "sup", "time", "u", "var", "wbr",
        "code", "kbd", "samp", "tt", "math", "svg", "rt", "rp",
    ]
    /// Content that isn't prose. ("docTitle" and "docAuthor" are the NCX's book metadata.)
    static let skipped: Set<String> = [
        "head", "script", "style", "pre", "code", "kbd", "samp", "tt", "math", "svg", "rt", "rp", "textarea", "template",
        "audio", "video", "object", "iframe", "doctitle", "docauthor",
    ]
    static let void: Set<String> = ["br", "img", "hr", "wbr", "input", "meta", "link", "col", "area", "source", "track", "embed"]
    static let sliceLength = 1200, maxSliceLength = 3000

    private struct Open { var name: String; var aside: Bool; var skip: Bool }

    private mutating func scan() {
        var stack: [Open] = []
        var start = 0                   // first unit of the passage being read
        var current: Int?               // the <p> being read
        var last: (paragraph: Int, depth: Int)?   // a <p> just closed, with nothing after it yet
        var skipStart = 0
        let n = bytes.count
        var i = 0

        func find(_ s: StaticString, from: Int) -> Int {
            let pattern = Array(s.description.utf8)
            var k = from
            while k + pattern.count <= n {
                if bytes[k] == pattern[0], bytes[k..<(k + pattern.count)].elementsEqual(pattern) { return k + pattern.count }
                k += 1
            }
            return n
        }
        func endPassage() {
            let heading = stack.contains { $0.name.count == 2 && $0.name.first == "h" && $0.name.last!.isNumber }
            addPassages(start..<units.count, heading: heading, paragraph: current)
            start = units.count
        }

        while i < n {
            guard bytes[i] == UInt8(ascii: "<") else {
                var j = i
                while j < n, bytes[j] != UInt8(ascii: "<") { j += 1 }
                if !stack.contains(where: \.skip), !stack.isEmpty {
                    let before = units.count
                    addText(i..<j, aside: stack.contains(where: \.aside))
                    if current == nil, units[before...].contains(where: { $0.text != " " }) { last = nil }
                }
                i = j
                continue
            }
            if bytes[i...].starts(with: Array("<!--".utf8)) { i = find("-->", from: i + 4); continue }
            if bytes[i...].starts(with: Array("<?".utf8)) { i = find("?>", from: i + 2); continue }
            if bytes[i...].starts(with: Array("<![CDATA[".utf8)) {
                let end = find("]]>", from: i + 9)
                if !stack.contains(where: \.skip) { units.append(Unit(text: "\u{FFFC}", range: i..<end, isAside: false, isFixed: true)) }
                i = end
                continue
            }
            // A tag (or DOCTYPE): runs to the next ">" outside quotes and brackets.
            var j = i + 1
            var quote: UInt8?
            var brackets = 0
            while j < n {
                let c = bytes[j]
                if let q = quote { if c == q { quote = nil } }
                else if c == UInt8(ascii: "\"") || c == UInt8(ascii: "'") { quote = c }
                else if c == UInt8(ascii: "["), bytes[i + 1] == UInt8(ascii: "!") { brackets += 1 }
                else if c == UInt8(ascii: "]"), bytes[i + 1] == UInt8(ascii: "!") { brackets -= 1 }
                else if c == UInt8(ascii: ">"), brackets <= 0 { break }
                j += 1
            }
            let tag = i..<min(n, j + 1)
            i = tag.upperBound
            if bytes[tag.lowerBound + 1 < n ? tag.lowerBound + 1 : tag.lowerBound] == UInt8(ascii: "!") { continue }

            let source = String(decoding: bytes[tag], as: UTF8.self)
            let closing = source.hasPrefix("</")
            let name = String(source.dropFirst(closing ? 2 : 1).prefix { !$0.isWhitespace && $0 != ">" && $0 != "/" }
                .split(separator: ":").last ?? "").lowercased()
            let empty = !closing && (source.hasSuffix("/>") || Self.void.contains(name))
            let wasSkipping = stack.contains(where: \.skip)

            if !Self.inline.contains(name), !wasSkipping { endPassage() }
            if closing {
                if let k = stack.lastIndex(where: { $0.name == name }) { stack.removeSubrange(k...) }
                if wasSkipping, !stack.contains(where: \.skip), Self.inline.contains(name) {
                    units.append(Unit(text: "\u{FFFC}", range: skipStart..<tag.upperBound, isAside: false, isFixed: true))
                }
                if name == "p", let c = current {
                    paragraphs[c].closeTag = tag
                    last = (c, stack.count)
                    current = nil
                } else if !Self.inline.contains(name) { last = nil }
                continue
            }
            if wasSkipping {
                if !empty { stack.append(Open(name: name, aside: false, skip: false)) }
                continue
            }
            if name == "p", !empty {
                paragraphs.append(Paragraph(openTag: tag, follows: last.flatMap { $0.depth == stack.count ? $0.paragraph : nil }))
                current = paragraphs.count - 1
                last = nil
            } else if !(name == "a" || name == "span") { last = nil }
            if name == "br" || name == "img" || (empty && Self.skipped.contains(name) && Self.inline.contains(name)) {
                units.append(Unit(text: name == "br" ? "\n" : "\u{FFFC}", range: tag, isAside: false, isFixed: true))
            }
            if !empty {
                if Self.skipped.contains(name) { skipStart = tag.lowerBound }
                stack.append(Open(name: name, aside: name == "sup" || name == "sub" || Self.isPageMarker(source),
                                  skip: Self.skipped.contains(name)))
            }
        }
        endPassage()
    }

    /// <span class="pagenum">[Pg 12]</span>, <a epub:type="pagebreak">…
    private static func isPageMarker(_ tag: String) -> Bool {
        tag.range(of: #"(class|type|role)\s*=\s*["'][^"']*(page-?break|page-?num|pageno|page-number|noteref)"#,
                  options: [.regularExpression, .caseInsensitive]) != nil
    }

    private static let invisible: Set<Character> = ["\u{00AD}", "\u{200B}", "\u{FEFF}", "\u{2060}"]
    static let entities: [String: String] = [
        "amp": "&", "lt": "<", "gt": ">", "quot": "\"", "apos": "'", "nbsp": "\u{00A0}", "shy": "\u{00AD}",
        "mdash": "—", "ndash": "–", "hellip": "…", "lsquo": "‘", "rsquo": "’", "ldquo": "“", "rdquo": "”",
        "eacute": "é", "egrave": "è", "ecirc": "ê", "euml": "ë", "agrave": "à", "aacute": "á", "acirc": "â", "auml": "ä",
        "aelig": "æ", "AElig": "Æ", "oelig": "œ", "OElig": "Œ", "ccedil": "ç", "iacute": "í", "icirc": "î", "iuml": "ï",
        "oacute": "ó", "ocirc": "ô", "ouml": "ö", "uacute": "ú", "ugrave": "ù", "ucirc": "û", "uuml": "ü", "ntilde": "ñ", "szlig": "ß",
    ]

    private mutating func addText(_ range: Range<Int>, aside: Bool) {
        var at = range.lowerBound
        // Between entities, plain text; each entity is one unit.
        while at < range.upperBound {
            if bytes[at] == UInt8(ascii: "&"),
               let semi = bytes[at..<min(range.upperBound, at + 12)].firstIndex(of: UInt8(ascii: ";")) {
                let name = String(decoding: bytes[(at + 1)..<semi], as: UTF8.self)
                var text = Self.entities[name]
                if name.hasPrefix("#") {
                    let digits = name.dropFirst()
                    let value = digits.lowercased().hasPrefix("x") ? UInt32(digits.dropFirst(), radix: 16) : UInt32(digits)
                    text = value.flatMap(Unicode.Scalar.init).map { String(Character($0)) }
                }
                addCharacter(text ?? "\u{FFFC}", at..<(semi + 1), aside: aside)
                at = semi + 1
                continue
            }
            var end = at + 1
            while end < range.upperBound, bytes[end] != UInt8(ascii: "&") { end += 1 }
            for c in String(decoding: bytes[at..<end], as: UTF8.self) {
                let next = at + c.utf8.count
                addCharacter(String(c), at..<next, aside: aside)
                at = next
            }
        }
    }

    private mutating func addCharacter(_ text: String, _ range: Range<Int>, aside: Bool) {
        let c = text.first!
        if Self.invisible.contains(c) { return }
        if " \t\n\r\r\n".contains(c) {
            // A run of source whitespace reads as one space.
            if let k = units.indices.last, units[k].text == " ", !units[k].isFixed, units[k].isAside == aside,
               units[k].range.upperBound == range.lowerBound {
                units[k] = Unit(text: " ", range: units[k].range.lowerBound..<range.upperBound, isAside: aside, isFixed: false)
            } else {
                units.append(Unit(text: " ", range: range, isAside: aside, isFixed: false))
            }
            return
        }
        // Private-use characters (icon fonts) would be mistaken for our style markers.
        let opaque = InlineStyle.isMarker(c) || text == "\u{FFFC}"
        units.append(Unit(text: opaque ? "\u{FFFC}" : text, range: range, isAside: aside, isFixed: opaque))
    }

    /// Slices long passages at sentence ends (at any space, if it comes to that).
    private mutating func addPassages(_ range: Range<Int>, heading: Bool, paragraph: Int?) {
        guard units[range].contains(where: { !$0.isFixed && $0.text != " " }) else { return }
        var start = range.lowerBound
        for k in range where units[k].text == " " || units[k].text == "\n" {
            let length = k - start
            let sentenceEnd = k > start && ".!?”\"".contains(units[k - 1].text)
            if length >= Self.maxSliceLength || (length >= Self.sliceLength && sentenceEnd) {
                passages.append(Passage(units: start..<k, isHeading: heading, paragraph: paragraph))
                start = k
            }
        }
        if start < range.upperBound {
            passages.append(Passage(units: start..<range.upperBound, isHeading: heading, paragraph: paragraph))
        }
    }

    /// The passage as the cleanup code wants it, with asides marked as superscripts.
    func text(_ p: Passage) -> String {
        var out = ""
        var aside = false
        for u in units[p.units] {
            if u.isAside != aside { out.append(u.isAside ? InlineStyle.supOn : InlineStyle.supOff); aside = u.isAside }
            out += u.text
        }
        if aside { out.append(InlineStyle.supOff) }
        return out
    }

    // MARK: - Editing

    struct Change { var old: String; var new: String }

    /// Rewrites a passage to read `newText` (markers ignored), changing only the characters
    /// that differ. Returns the words changed, or nil if the edit can't be made safely.
    mutating func rewrite(_ p: Passage, to newText: String, straightQuotes: Bool) -> [Change]? {
        var owner: [Int] = []           // unit index of each old character
        var old: [Character] = []
        for k in p.units { for c in units[k].text { old.append(c); owner.append(k) } }
        let new = Array(InlineStyle.strip(newText))
        if old == new { return [] }
        // Only the differing middle needs aligning.
        var head = 0
        while head < min(old.count, new.count), old[head] == new[head] { head += 1 }
        var tail = 0
        while tail < min(old.count, new.count) - head, old[old.count - 1 - tail] == new[new.count - 1 - tail] { tail += 1 }
        var middle = TextPatch.align(Array(old[head..<(old.count - tail)]), Array(new[head..<(new.count - tail)]))
        if straightQuotes {
            // Only what is being written: curly quotes already in the book stay.
            let straight: [Character: Character] = ["’": "'", "‘": "'", "“": "\"", "”": "\""]
            middle = middle.map { op in
                switch op {
                case .substitute(let c): return .substitute(straight[c] ?? c)
                case .insert(let c): return .insert(straight[c] ?? c)
                default: return op
                }
            }
        }
        let ops = Array(repeating: TextPatch.Op.keep, count: head) + middle + Array(repeating: .keep, count: tail)

        var output: [Int: String] = [:]
        var changes: [Change] = []
        var word = Change(old: "", new: "")
        var pending = ""                // inserted before the first character, or after a space
        var at = 0
        func flush() {
            if word.old != word.new { changes.append(word) }
            word = Change(old: "", new: "")
        }
        for op in ops {
            if case .insert(let c) = op {
                if at > 0, old[at - 1] != " ", !units[owner[at - 1]].isFixed { output[owner[at - 1], default: ""].append(c) } else { pending.append(c) }
                word.new.append(c)
                continue
            }
            let unit = owner[at]
            var result = output[unit] ?? ""
            result += pending
            pending = ""
            switch op {
            case .keep:
                if old[at].isWhitespace { flush() } else { word.old.append(old[at]); word.new.append(old[at]) }
                result.append(old[at])
            case .substitute(let c):
                word.old.append(old[at]); word.new.append(c)
                result.append(c)
            default:
                word.old.append(old[at])
            }
            output[unit] = result
            at += 1
        }
        flush()
        if !pending.isEmpty { return nil }
        for (k, text) in output where text != units[k].text && units[k].isFixed { return nil }
        for (k, text) in output where text != units[k].text { units[k].replacement = text }
        return changes
    }

    /// Deletes or replaces a single unit (a line-end hyphen, the space after it).
    mutating func replaceUnit(_ k: Int, with text: String) { units[k].replacement = text }

    /// Runs paragraph `b` on from paragraph `a`. An id on `b` survives as an empty span, so
    /// links to it still work.
    mutating func join(_ b: Int, onto a: Int, separator: String) {
        guard let close = paragraphs[a].closeTag else { return }
        tagEdits.append((close, separator))
        let tag = String(decoding: bytes[paragraphs[b].openTag], as: UTF8.self)
        let id = tag.range(of: #"(?<=\s)id\s*=\s*("[^"]*"|'[^']*')"#, options: .regularExpression).map { String(tag[$0]) }
        tagEdits.append((paragraphs[b].openTag, id.map { "<span \($0)></span>" } ?? ""))
    }

    var isEdited: Bool { !tagEdits.isEmpty || units.contains { $0.replacement != nil } }

    /// The file with every edit applied.
    func rendered() -> Data {
        var edits = tagEdits
        for u in units {
            guard let r = u.replacement else { continue }
            edits.append((u.range, r.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
                .replacingOccurrences(of: ">", with: "&gt;")))
        }
        var out = Data()
        var at = 0
        for e in edits.sorted(by: { $0.range.lowerBound < $1.range.lowerBound }) {
            out.append(contentsOf: bytes[at..<e.range.lowerBound])
            out.append(contentsOf: e.text.utf8)
            at = e.range.upperBound
        }
        out.append(contentsOf: bytes[at...])
        return out
    }
}
