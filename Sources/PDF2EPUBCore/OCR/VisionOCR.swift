import Foundation
import Vision
import CoreGraphics

public struct OCRPage: Sendable {
    public var lines: [Line]
    /// Normalized (top-left origin) regions Vision recognised as tables; rendered as images.
    public var tables: [CGRect]
    public var usedFallback: Bool
}

/// Text recognition with the macOS 26 document-structure request, falling back to plain
/// line recognition if that fails.
public enum VisionOCR {
    /// Ratio of a recognised line's box height to its font size, used to estimate point sizes
    /// for scanned pages so they compare with text-layer pages.
    static let lineHeightPerPoint = 1.0

    public static func recognize(_ image: CGImage, pageSize: CGSize, languages: [String] = []) async -> OCRPage {
        var page: OCRPage
        // PDF2EPUB_OCR_MODE=lines|classic forces a recognizer, for experiments.
        switch ProcessInfo.processInfo.environment["PDF2EPUB_OCR_MODE"] {
        case "lines":
            page = OCRPage(lines: (try? await recognizeLines(image, pageSize: pageSize, languages: languages)) ?? [],
                           tables: [], usedFallback: true)
        case "classic":
            page = OCRPage(lines: recognizeClassic(image, pageSize: pageSize, languages: languages), tables: [], usedFallback: false)
        default:
            do {
                page = try await recognizeDocument(image, pageSize: pageSize, languages: languages)
            } catch {
                page = OCRPage(lines: (try? await recognizeLines(image, pageSize: pageSize, languages: languages)) ?? [],
                               tables: [], usedFallback: true)
            }
        }
        let lines = page.lines
        if lines.contains(where: { looksGarbled($0.text) }) {
            // The classic recognizer blocks its thread. Keep it off Swift's cooperative pool
            // (several pages OCR at once, and blocking that pool can deadlock Vision) and
            // run one re-read at a time.
            page.lines = await withCheckedContinuation { done in
                rereadQueue.async { done.resume(returning: repairGarbledLines(lines, image: image, languages: languages)) }
            }
        }
        return page
    }

    // MARK: - Garbled lines

    private static let rereadQueue = DispatchQueue(label: "pdf2epub.ocr.reread", qos: .userInitiated)

    /// Characters a non-Vietnamese book never contains, which macOS 27's recognizers emit
    /// for a curly quote at a line end ("neighbourhood.”" → "neighbourhoodỊạỊ"), plus ®.
    static func isGarble(_ c: Character) -> Bool {
        c.unicodeScalars.contains { (0x1EA0...0x1EFF).contains($0.value) || $0.value == 0xAE }
    }

    /// The same misreading in ASCII: a closing quote as "i"/"ii" glued to punctuation
    /// ("it.ii") or to a garbled run, an opening quote as "*" glued to a capital ("*Nonsense").
    static let asciiGarble = #"(?<=[.,!?;:]|\p{L}[-—–]{1,4}|[\x{1EA0}-\x{1EFF}®])[iI]{1,2}(?=\s|$)|(^|(?<=\s))\*(?=\p{Lu})"#

    static func looksGarbled(_ s: String) -> Bool {
        s.contains(where: isGarble) || s.range(of: asciiGarble, options: .regularExpression) != nil
    }

    /// Re-reads garbled lines from a crop of the page at a few scales (the misreading is
    /// sensitive to the input), keeping a reading whose letters agree with the original.
    /// If none comes out clean, a garbled run becomes the quote mark it almost always was.
    static func repairGarbledLines(_ lines: [Line], image: CGImage, languages: [String]) -> [Line] {
        let langs = ocrLanguages(languages)
        guard !langs.contains(where: { $0.hasPrefix("vi") }), lines.contains(where: { looksGarbled($0.text) }) else { return lines }
        return lines.map { line in
            guard looksGarbled(line.text) else { return line }
            var fixed = line
            let wanted = String(quoteForGarble(line.text).filter(\.isLetter))
            for scale in [1.0, 0.75, 1.5, 2.0] {
                guard let reread = rereadLine(line, image: image, scale: scale, languages: langs),
                      !looksGarbled(reread) else { continue }
                let got = String(reread.filter(\.isLetter))
                if TextMetrics.normalizedDistance(wanted, got) <= 0.1 {
                    fixed.text = SmartQuotes.apply(reread)
                    return fixed
                }
            }
            fixed.text = SmartQuotes.apply(quoteForGarble(line.text))
            return fixed
        }
    }

    /// Last resort: a garbled run after a word is a closing quote, before one an opening quote.
    static func quoteForGarble(_ raw: String) -> String {
        // ASCII stand-ins first: "it.ii" → "it.”", "teasingại" → "teasingạ”", "*Nonsense" → "“Nonsense".
        // (Only after a word: in "ẠI honour" the "I" is a word after an opening quote.)
        var s = raw.replacingOccurrences(of: #"(?<=[.,!?;:]|[\p{L}][-—–]{1,4}|[\p{L}.,!?;:][\x{1EA0}-\x{1EFF}®]{1,4})[iI]{1,2}(?=\s|$)"#,
                                         with: "”", options: .regularExpression)
        s = s.replacingOccurrences(of: #"(^|(?<=\s))\*(?=\p{Lu})"#, with: "“", options: .regularExpression)
        var out = ""
        var run = ""
        func flush(next: Character?) {
            guard !run.isEmpty else { return }
            let afterWord = out.last.map { !$0.isWhitespace } ?? false
            out += afterWord || next == nil || next!.isWhitespace ? "”" : "“"
            run = ""
        }
        for c in s {
            if isGarble(c) { run.append(c); continue }
            if c == "”", !run.isEmpty { run = "" }   // garble + the quote it stood for
            flush(next: c)
            out.append(c)
        }
        flush(next: nil)
        return out
    }

    /// OCRs a padded crop around one line and returns the reading nearest its middle.
    static func rereadLine(_ line: Line, image: CGImage, scale: Double, languages: [String]) -> String? {
        let w = Double(image.width), h = Double(image.height)
        let padY = Double(line.bbox.height) * 0.6
        let rect = CGRect(x: (Double(line.bbox.minX) - 0.02) * w, y: (Double(line.bbox.minY) - padY) * h,
                          width: (Double(line.bbox.width) + 0.04) * w, height: (Double(line.bbox.height) + 2 * padY) * h)
            .intersection(CGRect(x: 0, y: 0, width: w, height: h)).integral
        guard !rect.isEmpty, let crop = image.cropping(to: rect) else { return nil }
        var input = crop
        if scale != 1 {
            let sw = max(1, Int(Double(crop.width) * scale)), sh = max(1, Int(Double(crop.height) * scale))
            guard let ctx = CGContext(data: nil, width: sw, height: sh, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return nil }
            ctx.interpolationQuality = .high
            ctx.draw(crop, in: CGRect(x: 0, y: 0, width: sw, height: sh))
            guard let scaled = ctx.makeImage() else { return nil }
            input = scaled
        }
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = true
        if !languages.isEmpty {
            request.automaticallyDetectsLanguage = false
            request.recognitionLanguages = languages
        }
        guard (try? VNImageRequestHandler(cgImage: input).perform([request])) != nil else { return nil }
        // The target line sits in the middle of the crop (Vision's y runs bottom-up).
        let best = (request.results ?? []).min { abs($0.boundingBox.midY - 0.5) < abs($1.boundingBox.midY - 0.5) }
        return best?.topCandidates(1).first?.string.trimmingCharacters(in: .whitespaces)
    }


    static func recognizeDocument(_ image: CGImage, pageSize: CGSize, languages: [String]) async throws -> OCRPage {
        var request = RecognizeDocumentsRequest()
        request.textRecognitionOptions.useLanguageCorrection = true
        request.barcodeDetectionOptions.enabled = false
        let langs = ocrLanguages(languages)
        if !langs.isEmpty {
            // Auto-detection reads old-style numerals as Cyrillic (6→б, 3→з) and puts
            // fullwidth CJK punctuation into English text; pin the book's languages instead.
            request.textRecognitionOptions.automaticallyDetectLanguage = false
            request.textRecognitionOptions.recognitionLanguages = langs.map { Locale.Language(identifier: $0) }
        }
        let observations = try await request.perform(on: image)
        var lines: [Line] = []
        var tables: [CGRect] = []
        var group = 0
        for doc in observations {
            let titleLines = Set((doc.document.title?.lines ?? []).map(\.uuid))
            var containers: [DocumentObservation.Container.Text] = doc.document.paragraphs
            for list in doc.document.lists {
                for item in list.items { containers.append(item.content.text) }
            }
            for paragraph in containers {
                for obs in paragraph.lines {
                    guard let line = makeLine(obs, pageSize: pageSize, group: group,
                                              isTitle: obs.isTitle || titleLines.contains(obs.uuid)) else { continue }
                    if lines.contains(where: { overlap($0.bbox, line.bbox) > 0.5 }) { continue }
                    lines.append(line)
                }
                group += 1
            }
            for table in doc.document.tables {
                tables.append(topLeft(table.boundingRegion.boundingBox.cgRect))
            }
        }
        // Drop lines that sit inside a table; the table becomes an image.
        lines.removeAll { line in tables.contains { $0.insetBy(dx: -0.005, dy: -0.005).contains(line.bbox) } }
        return OCRPage(lines: smoothSizes(lines), tables: tables, usedFallback: false)
    }

    static func recognizeLines(_ image: CGImage, pageSize: CGSize, languages: [String]) async throws -> [Line] {
        var request = RecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = true
        let langs = ocrLanguages(languages)
        if !langs.isEmpty {
            request.automaticallyDetectsLanguage = false
            request.recognitionLanguages = langs.map { Locale.Language(identifier: $0) }
        }
        let observations = try await request.perform(on: image)
        return smoothSizes(observations.compactMap { makeLine($0, pageSize: pageSize, group: nil, isTitle: false) })
    }

    /// `PDF2EPUB_OCR_LANGS=en-US,zh-Hant` overrides the languages, for experiments.
    static func ocrLanguages(_ languages: [String]) -> [String] {
        if let env = ProcessInfo.processInfo.environment["PDF2EPUB_OCR_LANGS"] {
            return env.split(separator: ",").map(String.init)
        }
        return languages
    }

    /// The classic `VNRecognizeTextRequest`. On macOS 27 the newer recognizers misread a
    /// closing quote at a line end as stray Vietnamese letters ("hood.”" → "hoodỊạỊ");
    /// this one doesn't.
    static func recognizeClassic(_ image: CGImage, pageSize: CGSize, languages: [String]) -> [Line] {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = true
        let langs = ocrLanguages(languages)
        if !langs.isEmpty {
            request.automaticallyDetectsLanguage = false
            request.recognitionLanguages = langs
        }
        guard (try? VNImageRequestHandler(cgImage: image).perform([request])) != nil else { return [] }
        return smoothSizes((request.results ?? []).compactMap { obs -> Line? in
            guard let candidate = obs.topCandidates(1).first else { return nil }
            let text = candidate.string.trimmingCharacters(in: .whitespaces)
            guard !text.isEmpty else { return nil }
            let box = topLeft(obs.boundingBox)
            let left = hypot(Double(obs.topLeft.x - obs.bottomLeft.x) * pageSize.width, Double(obs.topLeft.y - obs.bottomLeft.y) * pageSize.height)
            let right = hypot(Double(obs.topRight.x - obs.bottomRight.x) * pageSize.width, Double(obs.topRight.y - obs.bottomRight.y) * pageSize.height)
            let edge = min(left, right)
            let size = (edge > 0 ? edge : Double(box.height * pageSize.height)) / lineHeightPerPoint
            return Line(text: text, bbox: box, fontSize: size, confidence: Double(candidate.confidence))
        })
    }

    static func makeLine(_ obs: RecognizedTextObservation, pageSize: CGSize, group: Int?, isTitle: Bool) -> Line? {
        if ProcessInfo.processInfo.environment["PDF2EPUB_DEBUG_CANDIDATES"] != nil {
            let all = obs.topCandidates(5).map { "\($0.string) [\(String(format: "%.2f", $0.confidence))]" }
            if all.count > 1 { FileHandle.standardError.write(Data("candidates: \(all.joined(separator: " | "))\n".utf8)) }
        }
        guard let candidate = obs.topCandidates(1).first else { return nil }
        let text = markSuperscripts(candidate, line: obs).trimmingCharacters(in: .whitespaces)
        guard !text.isEmpty else { return nil }
        let box = topLeft(obs.boundingBox.cgRect)
        // The quad's side edges measure the line height even when the box is skewed.
        let left = hypot(Double(obs.topLeft.x - obs.bottomLeft.x) * pageSize.width, Double(obs.topLeft.y - obs.bottomLeft.y) * pageSize.height)
        let right = hypot(Double(obs.topRight.x - obs.bottomRight.x) * pageSize.width, Double(obs.topRight.y - obs.bottomRight.y) * pageSize.height)
        let edge = min(left, right)
        let size = (edge > 0 ? edge : Double(box.height * pageSize.height)) / lineHeightPerPoint
        return Line(text: text, bbox: box, fontSize: size, confidence: Double(candidate.confidence),
                    group: group, isTitle: isTitle)
    }

    /// Note references ("care.¹⁴⁷") come out of OCR glued to the word: "care.147". Vision
    /// can locate any substring, so check whether those digits sit raised above the line.
    static func markSuperscripts(_ candidate: RecognizedText, line obs: RecognizedTextObservation) -> String {
        let s = candidate.string
        guard s.contains(where: \.isNumber) else { return s }
        let lineBox = obs.boundingBox.cgRect
        let h = lineBox.height
        guard h > 0, let regex = try? NSRegularExpression(pattern: #"(?<=[\p{L}.,;:!?’”"')\]])\d{1,3}(?=[\s.,;:)]|$)"#) else { return s }
        var out = s
        let ns = s as NSString
        for m in regex.matches(in: s, range: NSRange(location: 0, length: ns.length)).reversed() {
            guard let r = Range(m.range, in: s), let digits = candidate.boundingBox(for: r)?.boundingBox.cgRect else { continue }
            let raise = (digits.minY - lineBox.minY) / h
            if ProcessInfo.processInfo.environment["PDF2EPUB_DEBUG_SUP"] != nil {
                FileHandle.standardError.write(Data(String(format: "sup? %@ raise=%.2f height=%.2f\n", String(s[r]), raise, digits.height / h).utf8))
            }
            if raise > 0.3 && digits.height / h < 0.75, let ro = Range(m.range, in: out) {
                out.replaceSubrange(ro, with: "\(InlineStyle.supOn)\(out[ro])\(InlineStyle.supOff)")
            }
        }
        return out
    }

    static func smoothSizes(_ lines: [Line]) -> [Line] {
        lines.map { l in
            var l = l
            l.text = SmartQuotes.apply(l.text)
            return l
        }
    }

    /// Box heights swing ±25% with ascenders, descenders and quotes. Snap ordinary lines near
    /// the book's typical height to it, so only real size changes stand out. Short all-caps
    /// lines (likely headings, with no descenders) keep their measured size.
    public static func snapSizes(_ pages: inout [PageLines], body: Double) {
        for p in pages.indices where pages[p].source == .ocr {
            for i in pages[p].lines.indices {
                let l = pages[p].lines[i]
                let plain = l.plainText
                let letters = plain.filter(\.isLetter)
                let caps = !letters.isEmpty && letters.allSatisfy(\.isUppercase) && plain.count <= 40
                if !caps && l.fontSize > body * 0.65 && l.fontSize < body * 1.35 {
                    pages[p].lines[i].fontSize = body
                }
            }
        }
    }

    /// Vision's normalized rects have a bottom-left origin.
    static func topLeft(_ r: CGRect) -> CGRect {
        CGRect(x: r.minX, y: 1 - r.maxY, width: r.width, height: r.height)
    }

    static func overlap(_ a: CGRect, _ b: CGRect) -> Double {
        let i = a.intersection(b)
        guard !i.isNull else { return 0 }
        let smaller = min(a.width * a.height, b.width * b.height)
        return smaller > 0 ? Double(i.width * i.height / smaller) : 0
    }
}
