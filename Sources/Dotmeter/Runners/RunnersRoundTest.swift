import Foundation
import Network

/// A made-up runner on 127.0.0.1, on a port of its own, that can be told how to behave from one round to the next.
private final class StandIn: @unchecked Sendable {
    enum Manner: Equatable {
        case well, hangs, refuses, drips, drops, garbage, hangsUp, stranger
        case late(Double)
    }

    let kind: RunnerKind
    private let queue = DispatchQueue(label: "models.stand-in")
    private var listener: NWListener?
    private var connections: [NWConnection] = []
    private var manner = Manner.well
    private var loaded: [(name: String, gigabytes: Double)] = []
    private var asked: [String: Int] = [:]
    private(set) var port = 0

    init(_ kind: RunnerKind) { self.kind = kind }

    var base: URL { RunnerEndpoints.local(port: port) }

    func start() async -> Bool {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        parameters.acceptLocalOnly = true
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

    /// How it behaves from now on. One that refuses stops listening for good.
    func set(_ manner: Manner, loaded: [(name: String, gigabytes: Double)]) {
        if manner == .refuses { stop() }
        queue.sync { (self.manner, self.loaded) = (manner, loaded) }
    }

    /// Which paths were asked for since the last time, and how often.
    func takeAsked() -> [String: Int] {
        queue.sync {
            defer { asked = [:] }
            return asked
        }
    }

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
        let body = manner == .garbage ? Data("<html>hello { ".utf8) : body(path)
        var head = "HTTP/1.1 \(body == nil || manner == .stranger ? "404 Not Found" : "200 OK")\r\nContent-Type: application/json\r\n"
        let sent = manner == .stranger ? Data() : body ?? Data()
        head += "Content-Length: \(sent.count)\r\n\r\n"
        let whole = Data(head.utf8) + sent
        func send(_ data: Data, then: @escaping () -> Void = {}) { connection.send(content: data, completion: .contentProcessed { _ in then() }) }
        switch manner {
        case .well, .garbage, .stranger, .refuses: send(whole)
        case .hangs: break
        case .hangsUp: connection.cancel()
        case .late(let seconds): queue.asyncAfter(deadline: .now() + seconds) { send(whole) }
        case .drops: send(whole.prefix(head.utf8.count + sent.count / 2)) { connection.cancel() }
        case .drips:
            // Something every tenth of a second, for longer than an answer may take altogether.
            let step = max(1, sent.count / 60)
            for index in 0..<60 {
                queue.asyncAfter(deadline: .now() + Double(index) * 0.1) {
                    send(index == 0 ? Data(head.utf8) + sent.prefix(step) : Data(sent.dropFirst(index * step).prefix(step)))
                }
            }
        }
    }

    private func body(_ path: String) -> Data? {
        func size(_ gigabytes: Double) -> Int { Int(gigabytes * 1e9) }
        let onDisk = loaded + [("\(kind.rawValue)-shelf-a", 9), ("\(kind.rawValue)-shelf-b", 2)]
        let answer: [String: Any]
        switch (kind, path) {
        case (.ollama, "/api/ps"): answer = ["models": loaded.map { ["name": $0.name, "size": size($0.gigabytes), "size_vram": size($0.gigabytes)] }]
        case (.ollama, "/api/tags"): answer = ["models": onDisk.map { ["name": $0.name, "size": size($0.gigabytes)] }]
        case (.ollama, "/api/version"): answer = ["version": "0.12.6"]
        case (.lmStudio, "/api/v1/models"):
            let names = Set(loaded.map(\.name))
            answer = ["models": onDisk.map { ["key": $0.name, "size_bytes": size($0.gigabytes), "loaded_instances": names.contains($0.name) ? [["id": $0.name]] : []] as [String: Any] }]
        case (.llamaCpp, "/v1/models"):
            let names = Set(loaded.map(\.name))
            answer = ["data": onDisk.map { ["id": $0.name, "owned_by": "llamacpp", "status": ["value": names.contains($0.name) ? "loaded" : "unloaded"], "meta": ["size": size($0.gigabytes)]] as [String: Any] }]
        case (.llamaCpp, "/props"): answer = ["build_info": "b6123-0a1b2c3d", "default_generation_settings": ["n_ctx": 8192]]
        default: return nil
        }
        return try? JSONSerialization.data(withJSONObject: answer, options: [.sortedKeys])
    }
}

/// `--self-test models`, the part about rounds: made-up runners that are slow, stuck or broken, asked at the same
/// moment by the model as the page uses it and by one that shows nothing until everybody has answered or timed out.
/// When a round is over the two must agree. Until then the page may only be told more, never less.
@MainActor
enum RunnersRoundTest {
    typealias Result = (name: String, ok: Bool, got: Any)

    private struct Round {
        var manners: [StandIn.Manner]
        /// What Ollama, LM Studio and llama.cpp have loaded.
        var loaded: [[(name: String, gigabytes: Double)]] = [[("harbor:70b", 40), ("tidepool:8b", 5)], [("quince-27b", 15)], [("juniper-14b", 8)]]
    }

    private struct Condition {
        var name: String
        var rounds: [Round]
        var processes: [RunnerKind] = [.ollama, .lmStudio, .llamaCpp]
        /// What the page must do before the first round is over: show something, show nothing, or either (one that is
        /// merely late can still be in time to be shown with the rest, when the Mac is busy).
        var early: Bool?
        /// Models come to light while others are shown or still stand. They take their places by size, as any newly
        /// loaded model does, and the colours that are left, so which colour is whose depends on who spoke first.
        var brings = false

        init(_ name: String, _ manners: StandIn.Manner..., processes: [RunnerKind] = [.ollama, .lmStudio, .llamaCpp], early: Bool?, brings: Bool = false) {
            self.init(name, rounds: Array(repeating: Round(manners: manners), count: 3), processes: processes, early: early, brings: brings)
        }

        init(_ name: String, rounds: [Round], processes: [RunnerKind] = [.ollama, .lmStudio, .llamaCpp], early: Bool?, brings: Bool = false) {
            (self.name, self.rounds, self.processes, self.early, self.brings) = (name, rounds, processes, early, brings)
        }
    }

    private static var conditions: [Condition] {
        var moved = Round(manners: [.hangs, .well, .well])
        moved.loaded[1] = [("quince-27b", 15), ("sorrel-14b", 11)]
        var quietDesk = Round(manners: [.well, .hangs, .refuses])
        quietDesk.loaded[0] = []
        return [
            Condition("all answer", .well, .well, .well, early: nil),
            Condition("Ollama hangs", .hangs, .well, .well, early: true),
            Condition("LM Studio hangs", .well, .hangs, .well, early: true),
            Condition("the local server hangs", .well, .well, .hangs, early: true),
            Condition("something that is no runner hangs on the local port", .well, .refuses, .hangs, processes: [.ollama], early: true),
            Condition("one hangs and nobody else is there", .refuses, .refuses, .hangs, processes: [], early: false),
            Condition("all are 0.3 s late", .late(0.3), .late(0.3), .late(0.3), early: nil),
            Condition("Ollama is 0.8 s late, with the largest model", .late(0.8), .well, .well, early: nil, brings: true),
            Condition("LM Studio is 0.8 s late", .well, .late(0.8), .well, early: nil, brings: true),
            Condition("the local server is 0.8 s late", .well, .well, .late(0.8), early: nil, brings: true),
            Condition("two are late, one after the other", .well, .late(0.5), .late(0.9), early: nil, brings: true),
            Condition("LM Studio refuses", .well, .refuses, .well, early: nil),
            Condition("Ollama refuses and has no process", .refuses, .well, .well, processes: [.lmStudio, .llamaCpp], early: nil),
            Condition("all refuse", .refuses, .refuses, .refuses, early: false),
            Condition("Ollama drips its answer", .drips, .well, .well, early: true),
            Condition("the local server drips its answer", .well, .well, .drips, early: true),
            Condition("Ollama drops half way", .drops, .well, .well, early: nil),
            Condition("LM Studio drops half way", .well, .drops, .well, early: nil),
            Condition("Ollama answers garbage and LM Studio hangs", .garbage, .hangs, .well, early: true),
            Condition("LM Studio answers garbage", .well, .garbage, .well, early: nil),
            Condition("a stranger on the local port, and Ollama hangs up", .hangsUp, .well, .stranger, early: nil),
            Condition("nothing is loaded, and LM Studio hangs", rounds: Array(repeating: quietDesk, count: 3), early: true),
            Condition("Ollama hangs in the second round, while LM Studio loads a model", rounds: [Round(manners: [.well, .well, .well]), moved, Round(manners: [.well, .well, .well])], early: nil, brings: true),
            // Long enough for a silent address to be left alone and tried again, and for the list on disk to be due.
            Condition("twelve rounds, with one that hangs in the first", rounds: [Round(manners: [.well, .hangs, .well])] + Array(repeating: Round(manners: [.well, .well, .well]), count: 11), processes: [.ollama, .llamaCpp], early: true),
        ]
    }

    static func run() async -> [Result] {
        // The first request a program makes takes far longer than the rest, which is not what is being tested.
        let first = StandIn(.ollama)
        if await first.start() { _ = await RunnerReader.ollama(base: first.base, installed: true, version: true) }
        first.stop()
        // Eight at a time: all at once they would be the busy Mac themselves.
        var waiting = Array(conditions.enumerated())[...]
        return await withTaskGroup(of: (Int, [Result]).self) { group in
            func next() {
                if let (index, condition) = waiting.popFirst() { group.addTask { (index, await run(condition)) } }
            }
            for _ in 0..<8 { next() }
            var all: [Int: [Result]] = [:]
            for await (index, results) in group {
                all[index] = results
                next()
            }
            return all.sorted { $0.key < $1.key }.flatMap(\.value)
        }
    }

    private static func run(_ condition: Condition) async -> [Result] {
        let servers = [StandIn(.ollama), StandIn(.lmStudio), StandIn(.llamaCpp)]
        defer { servers.forEach { $0.stop() } }
        for server in servers {
            guard await server.start() else { return [("rounds: \(condition.name): a stand-in could not listen on 127.0.0.1", false, "")] }
        }
        let endpoints = RunnerEndpoints(ollama: servers[0].base, lmStudio: servers[1].base, local: servers[2].base)
        let page = RunnersModel(endpoints: endpoints), whole = RunnersModel(endpoints: endpoints, patience: nil)
        // No such processes: numbers past the highest macOS gives out.
        let names: [RunnerKind: String] = [.ollama: "ollama", .lmStudio: "LM Studio", .llamaCpp: "llama-server"]
        let processes = condition.processes.enumerated().map { index, kind in
            ProcessUsage(pid: 900_001 + Int32(index), ppid: 1, name: names[kind] ?? "", path: nil, cpu: 0.1, memory: 3_000_000_000, parentName: nil)
        }

        var wrong: [String] = []
        func expect(_ ok: Bool, _ what: String) { if !ok { wrong.append(what) } }
        var shownEarly = 0.0
        // On a very busy Mac even the ones that are well can answer far apart, which is then the same thing.
        var apart = condition.brings
        for (index, round) in condition.rounds.enumerated() {
            let label = "round \(index + 1)"
            for (server, (manner, loaded)) in zip(servers, zip(round.manners, round.loaded)) { server.set(manner, loaded: loaded) }
            let before = page.picture, wholeBefore = whole.picture, sidebar = page.sidebarValue
            page.refresh(among: processes)
            whole.refresh(among: processes)
            let started = Date()
            var steps: [RunnersModel.Picture] = []
            while page.asking || whole.asking, Date().timeIntervalSince(started) < 20 {
                // A second call while a round is under way must not start another: the requests are counted below.
                if page.asking { page.refresh(among: processes) }
                if whole.asking { whole.refresh(among: processes) }
                if page.asking {
                    let now = page.picture
                    if let now, now != steps.last, index == 0 || now != before {
                        if index == 0, steps.isEmpty { shownEarly = Date().timeIntervalSince(started) }
                        steps.append(now)
                    }
                    expect(page.sidebarValue == sidebar, "\(label): the sidebar changed before the round was over")
                    expect(!whole.asking || whole.picture == wholeBefore, "\(label): the one that waits did not wait")
                }
                try? await Task.sleep(for: .milliseconds(4))
            }
            guard !page.asking, !whole.asking, let end = page.picture, let same = whole.picture else {
                wrong.append("\(label): it never ended")
                break
            }

            // Over: the two agree, in everything that is shown and in what was asked.
            func answering(_ picture: RunnersModel.Picture) -> Int { picture.runners.filter(\.answering).count }
            if index == 0, steps.contains(where: { answering($0) < answering(end) }) { apart = true }
            var plain = end, reference = same
            if apart {
                for place in plain.loaded.indices { plain.loaded[place].tone = 0 }
                for place in reference.loaded.indices { reference.loaded[place].tone = 0 }
                expect(Set(end.loaded.map(\.tone)).count == end.loaded.count, "\(label): two models share a colour")
            }
            expect(plain == reference, "\(label): settled on something else: \(plain) and not \(reference)")
            expect(page.readings == whole.readings && page.sidebarValue == whole.sidebarValue && page.loadedCount == whole.loadedCount && !page.waiting, "\(label): settled differently underneath")
            for (server, manner) in zip(servers, round.manners) {
                let asked = server.takeAsked()
                // On a busy Mac a request to one that hangs can run out of time before it is even sent, and macOS
                // itself asks again when the other end hangs up.
                let unsent = manner == .hangs || manner == .drips
                expect(asked.values.allSatisfy { $0 == 2 || (unsent && $0 == 1) || (manner == .hangsUp && $0 % 2 == 0) }, "\(label): \(server.kind.title) was not asked the same by both: \(asked)")
            }

            // Not over yet: told more, never less.
            if index == 0, let early = condition.early { expect(steps.isEmpty != early, "\(label): \(steps.count) steps before the end") }
            for step in steps {
                expect(!step.runners.isEmpty, "\(label): no runner found, while one was still being waited for")
                expect(step.waiting == (index == 0) && !end.waiting, "\(label): waiting is \(step.waiting)")
                if index == 0 {
                    expect(step.runners.allSatisfy { $0.answering || $0.waiting }, "\(label): called silent before the round was over: \(step.runners)")
                    expect(Set(step.runners.map(\.kind)).isSuperset(of: condition.processes), "\(label): a runner whose processes are there is missing")
                } else {
                    let was = before?.runners ?? []
                    expect(was.allSatisfy { old in step.runners.contains { $0.id == old.id && $0.answering == old.answering } } && step.runners.allSatisfy { !$0.waiting }, "\(label): a runner changed its state before the round was over")
                    // A model may only go when its own runner has said so.
                    let gone = (before?.loaded ?? []).filter { old in !step.loaded.contains { $0.id == old.id } }
                    expect(gone.allSatisfy { old in end.runners.contains { $0.kind == old.model.runner && $0.answering } && !end.loaded.contains { $0.id == old.id } }, "\(label): models gone before the round was over: \(gone.map(\.id))")
                }
                if index == 0, !apart { expect(step.loaded == end.loaded && step.installed == end.installed, "\(label): a model moved") }
            }
            let line = [before].compactMap { $0 } + steps + [end]
            for (one, next) in zip(line, line.dropFirst()) {
                for old in one.loaded { if let new = next.loaded.first(where: { $0.id == old.id }) { expect(new.tone == old.tone, "\(label): \(old.id) changed colour") } }
                expect(inOrder(one.loaded.map(\.id), next.loaded.map(\.id)) && inOrder(one.installed.map(\.id), next.installed.map(\.id)) && inOrder(one.runners.map(\.id), next.runners.map(\.id)), "\(label): two that were shown changed places")
            }
            if index == 1, condition.rounds[1].manners[0] == .hangs, condition.rounds[0].manners[0] == .well {
                expect(steps.contains { step in step.loaded.contains { $0.model.name == "sorrel-14b" } && step.loaded.contains { $0.model.name == "harbor:70b" } }, "\(label): one that hangs held up what another had to say")
            }
            // What comes after a wrong round says nothing.
            if !wrong.isEmpty { break }
        }
        let early = shownEarly > 0 ? ", shown after \(Int(shownEarly * 1000)) ms" : ""
        return [("rounds: \(condition.name)\(early)", wrong.isEmpty, wrong.prefix(4).joined(separator: "; "))]
    }

    /// Whether those in both lists come in the same order in both.
    private static func inOrder(_ one: [String], _ other: [String]) -> Bool {
        let both = Set(one).intersection(other)
        return one.filter(both.contains) == other.filter(both.contains)
    }
}
