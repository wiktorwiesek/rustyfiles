import Foundation
import FoundationModels

/// Ask's answer for what the rules do not know: Apple's on-device language model (Apple Intelligence), asked for
/// steps in a fixed shape (guided generation), never for text to be run. What comes back is only proposals; the
/// validator (Ask.swift) decides what is allowed, as for the rules. Nothing leaves the Mac. Whether the model can
/// be used is looked at when it is needed, not assumed: a Mac without Apple Intelligence, with it turned off or with
/// the model still downloading, says so in the sheet.
enum AskModel {
    enum Status: Equatable {
        case available
        /// Why not, in words for the sheet.
        case unavailable(String)
    }

    /// The most items sent to the model: its window is small, and a plan over more would be cut off.
    static let itemLimit = 40

    static func status() -> Status {
        switch SystemLanguageModel.default.availability {
        case .available:
            return .available
        case .unavailable(let reason):
            switch reason {
            case .deviceNotEligible: return .unavailable(String(localized: "This Mac can’t run Apple Intelligence."))
            case .appleIntelligenceNotEnabled: return .unavailable(String(localized: "Apple Intelligence is turned off in System Settings."))
            case .modelNotReady: return .unavailable(String(localized: "The model isn’t ready yet: it may still be downloading."))
            @unknown default: return .unavailable(String(localized: "The model isn’t available."))
            }
        }
    }

    /// For a test or a demo: answers in place of the model.
    nonisolated(unsafe) static var stub: (@Sendable (String, [AskItem]) async throws -> (proposals: [AskProposal], summary: String))?

    struct Failure: LocalizedError {
        let errorDescription: String?
    }

    @Generable
    struct Step {
        @Guide(description: "One of: rename, move, tag.")
        var kind: String
        @Guide(description: "The name of one listed item, exactly as listed.")
        var item: String
        @Guide(description: "rename: the whole new file name, extension included. move: the folder to move the item into, a plain name or a/b path inside the current folder. tag: one tag name.")
        var value: String
    }

    @Generable
    struct Plan {
        @Guide(description: "One short sentence saying what the plan does, in the language of the request.")
        var summary: String
        @Guide(description: "The steps, at most one rename and one move per item.")
        var steps: [Step]
    }

    static let instructions = """
        You turn a request about files into a plan of steps. The only things a step can do are: rename an item, move an item \
        into a folder inside the current folder (the folder is made if it is not there), and give an item a tag. Use only the \
        items in the list, spelled exactly as listed. Never delete anything, never replace an existing file, never use paths \
        that start with / or ~ or contain "..". A rename keeps the extension unless the request is about the extension. \
        If the request cannot be done with these steps, return no steps and say why in the summary. \
        Answer in the language of the request.
        """

    /// The list the model sees: one line per item.
    static func listing(_ items: [AskItem], now: Date = Date()) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd HH:mm:ss"
        func d(_ x: Date?) -> String { x.map(f.string) ?? "-" }
        return items.map { i in
            "\(i.name) | \(i.kind.rawValue) | \(ByteCountFormatter.string(fromByteCount: i.size, countStyle: .file)) | created \(d(i.created)) | modified \(d(i.modified)) | taken \(d(i.taken))"
        }.joined(separator: "\n")
    }

    /// Asks the model (or the stub). Throws a `Failure` with words for the sheet.
    static func propose(_ request: String, items: [AskItem]) async throws -> (proposals: [AskProposal], summary: String) {
        if let stub { return try await stub(request, items) }
        if case .unavailable(let why) = status() { throw Failure(errorDescription: why) }
        guard items.count <= itemLimit else {
            let n = itemLimit
            throw Failure(errorDescription: String(localized: "The on-device model takes up to \(n) items at a time. Select fewer, or ask for something the app does by rule."))
        }
        let prompt = "Request: \(request)\n\nItems in the current folder:\n\(listing(items))"
        do {
            let answer: Plan = try await withThrowingTaskGroup(of: Plan.self) { group in
                group.addTask {
                    let session = LanguageModelSession(instructions: instructions)
                    return try await session.respond(to: prompt, generating: Plan.self).content
                }
                group.addTask {
                    try await Task.sleep(for: .seconds(90))
                    throw Failure(errorDescription: String(localized: "The model took too long to answer."))
                }
                defer { group.cancelAll() }
                return try await group.next()!
            }
            return (answer.steps.map { AskProposal(kind: $0.kind, item: $0.item, value: $0.value) }, answer.summary)
        } catch let f as Failure {
            throw f
        } catch {
            throw Failure(errorDescription: String(localized: "The on-device model could not make a plan: \(error.localizedDescription)"))
        }
    }
}
