import AppKit
import FoundationModels
import NaturalLanguage
import PDFKit
import UniformTypeIdentifiers

/// "Podsumuj": a short summary of a PDF or a document. Where Apple Intelligence's on-device model is ready
/// (FoundationModels) it writes the summary; everywhere else the app picks the key sentences itself (the ones
/// whose words recur most in the text). Nothing leaves the Mac.
enum Summarizer {
    static let textLimit = 60_000
    /// What the model is given: its context is small.
    static let modelLimit = 7_000

    struct Result {
        var text: String
        /// Written by the on-device model (false: key sentences picked from the document).
        var byModel: Bool
    }

    /// Whether a file is something a summary makes sense for.
    static func canSummarise(_ url: URL) -> Bool {
        let ext = url.pathExtension.lowercased()
        if ["pdf", "docx", "doc", "odt", "rtf", "html", "htm", "md", "markdown", "txt", "epub"].contains(ext) { return ext != "epub" }
        guard let type = UTType(filenameExtension: ext) else { return false }
        return type.conforms(to: .plainText) && !type.conforms(to: .sourceCode)
    }

    /// The document's text, bounded: a PDF's first pages, a word-processor file through AppKit, plain text as it is.
    nonisolated static func text(of url: URL) -> String? {
        let ext = url.pathExtension.lowercased()
        var out = ""
        if ext == "pdf" {
            guard let doc = PDFDocument(url: url) else { return nil }
            for i in 0..<min(doc.pageCount, 60) {
                out += (doc.page(at: i)?.string ?? "") + "\n"
                if out.count > textLimit { break }
            }
        } else if ["html", "htm"].contains(ext) {
            // the app's own tag stripping: AppKit's HTML importer needs the main thread and may fetch what the page links to
            if let prefix = try? PreviewText.readPrefix(url, limit: 2 << 20), PreviewText.looksLikeText(prefix.data) {
                out = stripHTML(PreviewText.decode(prefix.data, truncated: prefix.truncated))
            }
        } else if ["docx", "doc", "odt", "rtf"].contains(ext) {
            let attributed = try? NSAttributedString(url: url, options: [:], documentAttributes: nil)
            out = attributed?.string ?? ""
        } else if let prefix = try? PreviewText.readPrefix(url, limit: 512 << 10), PreviewText.looksLikeText(prefix.data) {
            out = PreviewText.decode(prefix.data, truncated: prefix.truncated)
        }
        out = out.replacingOccurrences(of: "\u{00AD}", with: "").split(whereSeparator: { $0 == "\n" || $0 == "\r" }).joined(separator: "\n")
        return out.count > 80 ? String(out.prefix(textLimit)) : nil
    }

    /// The text of an HTML page: scripts and styles dropped, tags removed, the common entities decoded.
    nonisolated static func stripHTML(_ html: String) -> String {
        var out = ""
        out.reserveCapacity(html.count / 2)
        var tag = ""
        var inTag = false
        var skipping: String?
        for c in html {
            if inTag {
                if c == ">" {
                    inTag = false
                    let name = tag.lowercased().drop { $0 == "/" }.prefix { $0.isLetter || $0.isNumber }
                    if let s = skipping {
                        if tag.hasPrefix("/"), name == s { skipping = nil }
                    } else if !tag.hasPrefix("/"), name == "script" || name == "style" {
                        skipping = String(name)
                    }
                    if ["p", "div", "br", "li", "tr", "h1", "h2", "h3", "h4", "h5", "h6"].contains(String(name)) { out.append("\n") } else { out.append(" ") }
                } else if tag.count < 200 { tag.append(c) }
            } else if c == "<" {
                inTag = true
                tag = ""
            } else if skipping == nil {
                out.append(c)
            }
        }
        for (entity, text) in [("&nbsp;", " "), ("&amp;", "&"), ("&lt;", "<"), ("&gt;", ">"), ("&quot;", "\""), ("&#39;", "'")] {
            out = out.replacingOccurrences(of: entity, with: text)
        }
        return out
    }

    /// The sentences that carry the text: each is scored by how often its longer words occur in the whole text, and the
    /// best few are put back in the order they came.
    nonisolated static func keySentences(_ text: String, count: Int = 5) -> String {
        var sentences: [String] = []
        let tokenizer = NLTokenizer(unit: .sentence)
        tokenizer.string = text
        tokenizer.enumerateTokens(in: text.startIndex..<text.endIndex) { range, _ in
            let s = text[range].split(whereSeparator: \.isNewline).joined(separator: " ").trimmingCharacters(in: .whitespaces)
            if s.count >= 40, s.count <= 400, s.contains(where: \.isLetter) { sentences.append(s) }
            return sentences.count < 4000
        }
        guard !sentences.isEmpty else { return String(text.prefix(400)) }
        func words(_ s: String) -> [String] {
            var w: [String] = []
            let t = NLTokenizer(unit: .word)
            t.string = s
            t.enumerateTokens(in: s.startIndex..<s.endIndex) { r, _ in
                if s[r].count >= 5 { w.append(s[r].lowercased()) }
                return true
            }
            return w
        }
        let tokens = sentences.map(words)
        var frequency: [String: Int] = [:]
        for ws in tokens { for w in ws { frequency[w, default: 0] += 1 } }
        let scores: [(Int, Double)] = tokens.enumerated().map { i, ws in
            guard !ws.isEmpty else { return (i, 0) }
            let sum = ws.reduce(0.0) { $0 + Double(frequency[$1] ?? 0) }
            // a mild bonus for the beginning: summaries open the text
            return (i, sum / pow(Double(ws.count), 0.8) * (i < 5 ? 1.25 : 1))
        }
        let best = scores.sorted { $0.1 > $1.1 }.prefix(count).map(\.0).sorted()
        return best.map { "• " + sentences[$0] }.joined(separator: "\n")
    }

    /// Whether the system's language model can be used now (Apple Intelligence is on and the model is ready).
    static var modelReady: Bool {
        if case .available = SystemLanguageModel.default.availability { return true }
        return false
    }

    static func summarise(_ url: URL) async -> Result? {
        guard let text = await Task.detached(priority: .userInitiated, operation: { text(of: url) }).value else { return nil }
        if modelReady {
            let session = LanguageModelSession(instructions: "You summarise documents for a busy reader. Answer in the language of the document, in 3 to 5 short sentences, with no preamble.")
            if let reply = try? await session.respond(to: "Summarise this document:\n\n" + String(text.prefix(modelLimit))) {
                return Result(text: reply.content, byModel: true)
            }
        }
        return Result(text: await Task.detached(priority: .userInitiated, operation: { keySentences(text) }).value, byModel: false)
    }
}
