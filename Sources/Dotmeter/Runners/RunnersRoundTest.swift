import Foundation
import Network

/// A made-up runner on 127.0.0.1, on a port of its own, that gives recorded answers and can be told how to behave
/// from one round to the next.
private final class StandIn: @unchecked Sendable {
    enum Manner: Equatable {
        /// `pieces` sends the whole answer in a dozen parts within a third of a second, `drips` never gets to the end.
        case well, pieces, drips, hangs, hangsUp, cut, garbage, refuses
        case late(Double), status(Int), hangsOn(String)
    }

    let kind: RunnerKind
    private let queue = DispatchQueue(label: "models.stand-in")
    private var listener: NWListener?
    private var connections: [NWConnection] = []
    private var manner = Manner.well
    private var book: [String: String] = [:]
    private var asked: [String: Int] = [:]
    private(set) var port = 0

    init(_ kind: RunnerKind) { self.kind = kind }

    var base: URL { RunnerEndpoints.local(port: port) }

    /// How it behaves from now on, and what it says to which path. One that refuses stops listening, and listens
    /// again on the same port when told to do anything else.
    func set(_ manner: Manner, _ book: [String: String]) async -> Bool {
        queue.sync { (self.manner, self.book) = (manner, book) }
        if manner == .refuses { stop(); return true }
        return listener == nil ? await start() : true
    }

    private func start() async -> Bool {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: NWEndpoint.Port(rawValue: UInt16(port)) ?? .any)
        parameters.acceptLocalOnly = true
        parameters.allowLocalEndpointReuse = true
        guard let listener = try? NWListener(using: parameters) else { return false }
        self.listener = listener
        listener.newConnectionHandler = { [weak self] connection in
            guard let self else { connection.cancel(); return }
            connections.append(connection)
            connection.start(queue: queue)
            read(connection, Data())
        }
        listener.start(queue: queue)
        for _ in 0..<300 {
            if case .ready = listener.state, let port = listener.port?.rawValue, port != 0 { self.port = Int(port); return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return false
    }

    func stop() {
        queue.sync {
            listener?.cancel()
            listener = nil
            connections.forEach { $0.cancel() }
            connections = []
        }
    }

    /// Which paths have been asked for, and how often.
    var requests: [String: Int] { queue.sync { asked } }
    func forget() { queue.sync { asked = [:] } }

    private func read(_ connection: NWConnection, _ before: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] data, _, done, error in
            guard let self, error == nil, let data else { connection.cancel(); return }
            var request = before + data
            if let end = request.range(of: Data("\r\n\r\n".utf8)) {
                let words = String(decoding: request[..<end.lowerBound], as: UTF8.self).split(separator: " ")
                answer(words.count > 1 ? String(words[1]) : "", on: connection)
                request = Data(request[end.upperBound...])
            }
            if !done { read(connection, request) }
        }
    }

    private func answer(_ path: String, on connection: NWConnection) {
        asked[path, default: 0] += 1
        var status = book[path] == nil ? 404 : 200
        var body = Data((book[path] ?? #"{"error":"not found"}"#).utf8)
        if case .status(let code) = manner { (status, body) = (code, Data(#"{"error":"made up"}"#.utf8)) }
        if manner == .garbage { (status, body) = (200, Data("<html>hello { ".utf8)) }
        let whole = Data("HTTP/1.1 \(status) Made Up\r\nContent-Type: application/json\r\nContent-Length: \(body.count)\r\n\r\n".utf8) + body
        func send(_ data: Data, then: @escaping () -> Void = {}) { connection.send(content: data, completion: .contentProcessed { _ in then() }) }
        func send(parts: Int, every step: Double) {
            let size = whole.count / parts + 1
            for index in 0..<parts { queue.asyncAfter(deadline: .now() + Double(index) * step) { send(Data(whole.dropFirst(index * size).prefix(size))) } }
        }
        switch manner {
        case .well, .garbage, .status, .refuses: send(whole)
        case .hangsOn(let one): if path != one { send(whole) }
        case .hangs: break
        case .hangsUp: connection.cancel()
        case .late(let seconds): queue.asyncAfter(deadline: .now() + seconds) { send(whole) }
        case .cut: send(whole.dropLast(body.count / 2 + 1)) { connection.cancel() }
        case .pieces: send(parts: 12, every: 0.025)
        case .drips: send(parts: 60, every: 0.1)
        }
    }
}

/// `--self-test models`, the part about rounds. Stand-ins that give recorded answers, well or badly, are asked at
/// the same moment by the model as the page uses it and by one that shows nothing until everybody has answered or
/// timed out. Whenever a round is over the two must be the same in everything, colours included. Before that, only
/// the very first round may show anything new, once, and nothing may act on it.
@MainActor
enum RunnersRoundTest {
    typealias Result = (name: String, ok: Bool, got: Any)
    private typealias Book = [String: String]

    // What a runner has to say, by path.
    nonisolated private static let ollama: Book = ["/api/ps": RunnerFixtures.ollamaPS, "/api/tags": RunnerFixtures.ollamaTags, "/api/version": #"{"version":"0.12.6"}"#]
    nonisolated private static let ollamaOther = ollama.merging(["/api/ps": RunnerFixtures.ollamaPSOld]) { $1 }
    nonisolated private static let ollamaSparse = ollama.merging(["/api/ps": RunnerFixtures.ollamaPSSparse]) { $1 }
    nonisolated private static let ollamaIdle = ollama.merging(["/api/ps": #"{"models":[]}"#]) { $1 }
    nonisolated private static let lmStudio: Book = ["/api/v1/models": RunnerFixtures.lmStudioV1]
    nonisolated private static let lmStudioOlder: Book = ["/api/v0/models": RunnerFixtures.lmStudioV0]
    nonisolated private static let lmStudioPlain: Book = ["/v1/models": RunnerFixtures.mlxModels]
    nonisolated private static let llama: Book = ["/v1/models": RunnerFixtures.llamaModels, "/props": #"{"build_info":"b6123-0a1b2c3d","default_generation_settings":{"n_ctx":8192}}"#]
    nonisolated private static let llamaRouter: Book = ["/v1/models": RunnerFixtures.llamaRouter]
    nonisolated private static let mlx: Book = ["/v1/models": RunnerFixtures.mlxModels]

    private struct Round {
        var manners: [StandIn.Manner]
        /// What Ollama, LM Studio and the local server have to say.
        var books: [Book]

        init(_ one: StandIn.Manner, _ two: StandIn.Manner, _ three: StandIn.Manner, _ books: [Book] = [ollama, lmStudio, llama]) {
            (manners, self.books) = ([one, two, three], books)
        }
    }

    private struct Condition {
        var name: String
        var rounds: [Round]
        var processes: [RunnerKind] = [.ollama, .lmStudio, .llamaCpp]
        /// Whether something must be shown before the first round is over, or must not. Nil is either: one that is
        /// merely late can still be in time to be shown with the rest, when the Mac is busy.
        var early: Bool?
        /// Which of the three answer in the end, round by round, where that is not left to the comparison.
        var answering: [[Bool]] = []
        var isMLX = false
        /// The page is closed right after it was opened, so nobody asks again until the round is long over.
        var closes = false
        /// What Ollama says from the moment something is shown.
        var turns: Book?
    }

    private static var conditions: [Condition] {
        func three(_ one: StandIn.Manner, _ two: StandIn.Manner, _ three: StandIn.Manner) -> [Round] { Array(repeating: Round(one, two, three), count: 3) }
        var all = [
            Condition(name: "all answer", rounds: three(.well, .well, .well), answering: [[true, true, true]]),
            Condition(name: "Ollama hangs", rounds: three(.hangs, .well, .well), early: true, answering: [[false, true, true]]),
            Condition(name: "LM Studio, with the largest model, hangs", rounds: three(.well, .hangs, .well), early: true, answering: [[true, false, true]]),
            Condition(name: "the local server hangs", rounds: three(.well, .well, .hangs), early: true, answering: [[true, true, false]]),
            Condition(name: "only Ollama's list on disk hangs", rounds: three(.hangsOn("/api/tags"), .well, .well), early: true, answering: [[true, true, true]]),
            Condition(name: "something that is no runner hangs on the local port", rounds: three(.well, .refuses, .hangs), processes: [.ollama], early: true),
            Condition(name: "one hangs and nobody else is there", rounds: three(.refuses, .refuses, .hangs), processes: [], early: false),
            Condition(name: "all refuse", rounds: three(.refuses, .refuses, .refuses), early: false, answering: [[false, false, false]]),
            Condition(name: "all are late", rounds: three(.late(0.3), .late(0.3), .late(0.3)), answering: [[true, true, true]]),
            Condition(name: "two are late, one after the other, the largest model in between", rounds: three(.well, .late(0.4), .late(0.7)), answering: [[true, true, true]]),
            Condition(name: "Ollama drips and never ends", rounds: three(.drips, .well, .well), early: true, answering: [[false, true, true]]),
            Condition(name: "nothing is loaded, and LM Studio hangs", rounds: Array(repeating: Round(.well, .hangs, .refuses, [ollamaIdle, lmStudio, llama]), count: 3), early: true),
            Condition(name: "LM Studio wants a token, and Ollama hangs", rounds: three(.hangs, .status(401), .well), early: true, answering: [[false, true, true]]),
            // Every way through the early look, in and out.
            Condition(name: "Ollama answers, hangs, dies and comes back, while LM Studio hangs, answers and hangs", rounds: [
                Round(.well, .hangs, .well), Round(.hangs, .well, .well), Round(.refuses, .well, .well), Round(.well, .hangs, .well, [ollamaOther, lmStudio, llamaRouter]), Round(.well, .well, .well),
            ], early: true, answering: [[true, false, true], [false, true, true], [false, true, true], [true, false, true], [true, true, true]]),
            Condition(name: "the page is closed during the first round and opened later", rounds: [Round(.well, .hangs, .well), Round(.well, .well, .well)], early: true, answering: [[true, false, true], [true, true, true]], closes: true),
            Condition(name: "another model is loaded during the early look", rounds: [Round(.well, .hangs, .well), Round(.well, .hangs, .well, [ollamaOther, lmStudio, llama])], early: true, turns: ollamaOther),
            Condition(name: "everything is unloaded during the early look", rounds: [Round(.well, .well, .hangs), Round(.well, .well, .hangs, [ollamaIdle, lmStudio, llama])], early: true, turns: ollamaIdle),
            Condition(name: "an answer from the round before comes during the next", rounds: [Round(.well, .late(1.8), .well), Round(.well, .late(0.5), .well, [ollamaOther, lmStudioOlder, llama])], early: true, answering: [[true, false, true], [true, true, true]]),
            // Long enough for a silent address to be left alone and tried again, and for the list on disk to be due.
            Condition(name: "twelve rounds, with one that hangs in the first", rounds: [Round(.well, .hangs, .well)] + Array(repeating: Round(.well, .well, .well), count: 11), processes: [.ollama, .llamaCpp], early: true),
        ]
        // Each runner's recorded answers, sent badly, while the other two are well.
        let recorded: [(name: String, place: Int, book: Book)] = [
            ("Ollama's", 0, ollama), ("Ollama's older", 0, ollamaOther), ("Ollama's with fields missing", 0, ollamaSparse),
            ("LM Studio's", 1, lmStudio), ("LM Studio's older", 1, lmStudioOlder), ("LM Studio's plain", 1, lmStudioPlain),
            ("llama.cpp's", 2, llama), ("llama.cpp's with no model of its own", 2, llamaRouter), ("MLX's", 2, mlx),
        ]
        let ways: [(name: String, manner: StandIn.Manner, read: Bool)] = [
            ("slowly", .late(0.35), true), ("in pieces", .pieces, true), ("cut short", .cut, false), ("as an error", .status(500), false), ("as something else", .garbage, false), ("not at all, the line dropped", .hangsUp, false),
        ]
        for one in recorded {
            for way in ways {
                var manners = [StandIn.Manner.well, .well, .well], books = [ollama, lmStudio, llama], answering = [true, true, true]
                (manners[one.place], books[one.place], answering[one.place]) = (way.manner, one.book, way.read)
                all.append(Condition(name: "\(one.name) answer sent \(way.name)", rounds: [Round(manners[0], manners[1], manners[2], books)], answering: [answering], isMLX: one.book == mlx))
            }
        }
        return all
    }

    static func run() async -> [Result] {
        // The first request a program makes takes far longer than the rest, which is not what is being tested.
        let first = StandIn(.ollama)
        if await first.set(.well, ollama) { _ = await RunnerReader.ollama(base: first.base, installed: true, version: true) }
        first.stop()
        // Eight at a time: all at once they would be the busy Mac themselves.
        var waiting = Array(conditions.enumerated())[...]
        return await withTaskGroup(of: (Int, Result).self) { group in
            func next() {
                if let (index, condition) = waiting.popFirst() { group.addTask { (index, await run(condition)) } }
            }
            for _ in 0..<8 { next() }
            var all: [Int: Result] = [:]
            for await (index, result) in group {
                all[index] = result
                next()
            }
            return all.sorted { $0.key < $1.key }.map(\.value)
        }
    }

    private static func run(_ condition: Condition) async -> Result {
        let servers = [StandIn(.ollama), StandIn(.lmStudio), StandIn(condition.isMLX ? .mlx : .llamaCpp)]
        defer { servers.forEach { $0.stop() } }
        // Every one listens first, so that even one that refuses has a port of its own.
        for server in servers {
            guard await server.set(.well, [:]) else { return ("rounds: \(condition.name)", false, "a stand-in could not listen on 127.0.0.1") }
        }
        var endpoints = RunnerEndpoints(ollama: servers[0].base, lmStudio: servers[1].base, local: servers[2].base)
        if condition.isMLX { (endpoints.localKind, endpoints.localModel) = (.mlx, "thistle-community/Juniper-14B-4bit") }
        let page = RunnersModel(endpoints: endpoints), whole = RunnersModel(endpoints: endpoints, patience: nil)
        // No such processes: numbers past the highest macOS gives out.
        let names: [RunnerKind: String] = [.ollama: "ollama", .lmStudio: "LM Studio", .llamaCpp: "llama-server"]
        let processes = condition.processes.enumerated().map { index, kind in
            ProcessUsage(pid: 900_001 + Int32(index), ppid: 1, name: names[kind] ?? "", path: nil, cpu: 0.1, memory: 3_000_000_000, parentName: nil)
        }

        var wrong: [String] = [], shownAfter = ""
        func expect(_ ok: Bool, _ what: @autoclosure () -> String) { if !ok { wrong.append(what()) } }
        // What comes after a wrong round says nothing.
        for (index, round) in condition.rounds.enumerated() where wrong.isEmpty {
            let label = "round \(index + 1)"
            for (server, (manner, book)) in zip(servers, zip(round.manners, round.books)) {
                server.forget()
                expect(await server.set(manner, book), "\(label): \(server.kind.title) could not listen again")
            }
            let before = page.picture, wholeBefore = whole.picture, sidebar = page.sidebarValue, count = page.loadedCount
            page.refresh(among: processes)
            whole.refresh(among: processes)
            let started = Date()
            var steps: [RunnersModel.Picture] = [], turned = false, again = condition.closes ? 3 : 0
            while page.asking || whole.asking, Date().timeIntervalSince(started) < 20 {
                // Asked again while a round is under way, as the page does. The requests are counted below.
                if again < 3 {
                    again += 1
                    if page.asking { page.refresh(among: processes) }
                    if whole.asking { whole.refresh(among: processes) }
                }
                if page.asking {
                    if let now = page.picture, now != before, now != steps.last {
                        if steps.isEmpty { shownAfter = ", shown after \(Int(Date().timeIntervalSince(started) * 1000)) ms" }
                        steps.append(now)
                    }
                    // Speed pressed on whatever is there to press.
                    if index == 0, let model = page.picture?.loaded.first(where: \.model.generates) { page.measureSpeed(model.id) }
                    expect(page.speeds.isEmpty, "\(label): Speed ran on an early look")
                    expect(page.sidebarValue == sidebar && page.loadedCount == count, "\(label): the sidebar changed before the round was over")
                    expect(index > 0 || page.explainText(memory: nil) == nil, "\(label): Explain was told half")
                    expect(!whole.asking || whole.picture == wholeBefore, "\(label): the one that waits did not wait")
                }
                // Not before both have had the old answer.
                if let turns = condition.turns, !turned, index == 0, !steps.isEmpty, servers[0].requests["/api/ps"] == 2 { turned = await servers[0].set(.well, turns) }
                try? await Task.sleep(for: .milliseconds(4))
            }
            guard !page.asking, !whole.asking, let end = page.picture, let same = whole.picture else {
                wrong.append("\(label): it never ended")
                break
            }
            expect(condition.turns == nil || turned || index > 0, "\(label): the change never came")

            // Over: the same in everything that is shown, colours included, and in what was asked.
            expect(end == same, "\(label): settled on something else: \(end) and not \(same)")
            expect(page.readings == whole.readings && page.sidebarValue == whole.sidebarValue && page.loadedCount == whole.loadedCount, "\(label): settled differently underneath")
            expect(page.explainText(memory: nil) == whole.explainText(memory: nil) && page.explainText(memory: nil) != nil && !end.waiting && page.early == nil, "\(label): the early look did not end")
            if condition.answering.count > index || condition.answering.count == 1 {
                let expected = condition.answering[min(index, condition.answering.count - 1)]
                let answered = servers.map { server in page.readings?.contains { $0.base == server.base && $0.answered } == true }
                expect(answered == expected, "\(label): answered: \(answered) and not \(expected)")
            }
            for (server, manner) in zip(servers, round.manners) where manner != .hangsUp {
                // On a busy Mac a request to one that hangs can run out of time before it is even sent, and macOS
                // itself asks again, as often as it likes, when the other end hangs up.
                let unsent = manner == .hangs || manner == .drips, asked = server.requests
                expect(asked.values.allSatisfy { $0 == 2 || (unsent && $0 == 1) }, "\(label): \(server.kind.title) was not asked the same by both: \(asked)")
            }

            // Before that: one early look at most, in the first round only, that says no more than is known.
            expect(steps.count <= (index == 0 ? 1 : 0), "\(label): the page changed \(steps.count) times before the round was over")
            if index == 0, let early = condition.early { expect(steps.isEmpty != early, "\(label): \(steps.count) steps before the end") }
            for step in steps {
                expect(step.waiting && !step.runners.isEmpty && step.runners.allSatisfy { $0.answering != $0.waiting }, "\(label): called silent before the round was over: \(step.runners)")
                expect(Set(step.runners.map(\.kind)).isSuperset(of: condition.processes), "\(label): a runner whose processes are there is missing")
                expect(step.runners.contains(where: \.answering) && step.runners.filter(\.answering).allSatisfy(end.runners.contains), "\(label): a runner that had answered is missing or changed")
                expect(step.loaded.map(\.model) == end.loaded.map(\.model).filter(step.loaded.map(\.model).contains) && step.installed == end.installed.filter(step.installed.contains), "\(label): two that were shown changed places, or one went away")
            }
        }
        return ("rounds: \(condition.name)\(shownAfter)", wrong.isEmpty, wrong.prefix(4).joined(separator: "; "))
    }
}
