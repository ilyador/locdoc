import Foundation
import JavaScriptCore

struct InkTurn: Decodable, Sendable {
    let text: String
    private let selected: Bool?
    private let labels: [String]?
    var choice: Bool { selected == true }
    var tags: [String] { labels ?? [] }
    private enum CodingKeys: String, CodingKey {
        case text
        case selected = "choice"
        case labels = "tags"
    }
}

struct InkMessage: Decodable, Sendable {
    let text, severity: String
}

struct InkResult: Decodable, Sendable {
    let turns: [InkTurn]
    let choices: [String]
    let messages: [InkMessage]
    let history: [String]
}

// Each player owns one JavaScriptCore VM. Only the bundled Ink compiler and
// playback engine are evaluated. Workspace text crosses as inert JSON data.
actor InkRuntime {
    private var run: JSValue?
    private var generation = UUID()
    private var ready = false

    func compile(
        source: String, path: String, entries: [Entry], api: API, directory: URL,
        history: [String]
    ) async throws -> InkResult {
        let request = UUID()
        generation = request
        ready = false
        let files = try await InkProject.load(source, path: path, entries: entries, api: api, directory: directory)
        guard generation == request else { throw CancellationError() }
        let result = try execute(["type": "compile", "path": path, "files": files, "history": history])
        ready = true
        return result
    }

    func choose(_ index: Int) throws -> InkResult {
        guard ready else { throw SyncFailure("Restart the story before choosing.") }
        return try execute(["type": "choose", "index": index])
    }

    private func execute(_ request: [String: Any]) throws -> InkResult {
        try Task.checkCancellation()
        if run == nil {
            guard let url = Bundle.main.url(forResource: "InkRuntime", withExtension: "txt"),
                let context = JSContext()
            else { throw SyncFailure("The Ink player is unavailable.") }
            context.evaluateScript(try String(contentsOf: url, encoding: .utf8))
            let bridge = context.evaluateScript(
                """
                globalThis.performance = { now: Date.now };
                const player = new LocdocInk.InkRuntime();
                request => JSON.stringify(player.run(JSON.parse(request)))
                """)
            guard context.exception == nil else { throw SyncFailure("The Ink player could not start.") }
            run = bridge
        }
        let input = String(decoding: try JSONSerialization.data(withJSONObject: request), as: UTF8.self)
        guard let output = run?.call(withArguments: [input]), output.isString, let json = output.toString() else {
            run = nil
            ready = false
            throw SyncFailure("This story could not run.")
        }
        return try JSONDecoder().decode(InkResult.self, from: Data(json.utf8))
    }
}
