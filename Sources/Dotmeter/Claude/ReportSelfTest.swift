import Foundation

extension DebugTools {
    /// `--self-test report`: the order both clients send the report's fields in, and reading an answer in that order
    /// or any other, cut off anywhere. Nothing is sent.
    static func reportSelfTest() async {
        var failed = 0
        func check(_ name: String, _ ok: Bool, _ got: Any = "") {
            if !ok { failed += 1 }
            print("\(ok ? "ok  " : "FAIL") \(name)\(ok ? "" : " (got \(got))")")
        }
        defer { print(failed == 0 ? "all checks pass" : "\(failed) FAILED") }
        let order = AnalysisReport.schema["required"] as? [String] ?? []
        check("the order the schema asks for is the one the prompt does", AnalysisPrompt.system.contains("in this order so the app can render while you stream: \(order.joined(separator: ", "))."), order)

        // The requests both clients really make, caught inside the app. Nothing is sent unless that is seen to work.
        CaughtRequest.bodies = []
        URLProtocol.registerClass(CaughtRequest.self)
        defer { URLProtocol.unregisterClass(CaughtRequest.self) }
        _ = try? await URLSession.shared.data(from: URL(string: "http://dotmeter.invalid/")!)
        guard CaughtRequest.bodies.count == 1 else { check("requests are caught inside the app", false, CaughtRequest.bodies.count); return }
        let system = "be brief", awkward = "\"quoted\" \\ / a/b\tünï 🎛 \r\n\u{1}\u{7F}\u{2028} </end>"
        let turns = [ClaudeMessage(role: "user", content: awkward), ClaudeMessage(role: "assistant", content: ""), ClaudeMessage(role: "user", content: "why?")]
        let messages = turns.map { ["role": $0.role, "content": $0.content] }
        func canonical(_ value: Any) -> Data? { try? JSONSerialization.data(withJSONObject: value, options: .sortedKeys) }
        func parsed(_ data: Data) -> [String: Any] { (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:] }
        let fields = ["status", "verdict", "culprits", "name", "usage", "reason", "processes", "concern", "actions", "title", "detail", "quit", "thermal"]
        for provider in AIProvider.allCases {
            for format in [AnalysisReport.schema, nil] {
                CaughtRequest.bodies = []
                let client = AIClient(provider: provider, apiKey: "made-up", model: provider.defaultModel, effort: "low")
                do { for try await _ in client.stream(system: system, messages: turns, format: format) {} } catch {}
                let sent = CaughtRequest.bodies.first ?? Data(), text = String(decoding: sent, as: UTF8.self), body = parsed(sent)
                var wanted: [String: Any]
                switch provider {
                case .openai: wanted = OpenAIClient.body(model: client.model, effort: "low", system: system, messages: turns, format: format)
                case .anthropic:
                    wanted = ["model": client.model, "max_tokens": 4096, "stream": true, "system": system, "messages": messages, "output_config": ["effort": "low"]]
                    if let format { wanted["output_config"] = ["effort": "low", "format": ["type": "json_schema", "schema": format]] }
                    if ClaudeClient.supportsFallbacks(client.model) { wanted["fallbacks"] = "default" }
                }
                let what = "\(provider.company), \(format == nil ? "a question" : "a check-up")"
                check("\(what): the request says what it is meant to, whatever the order", canonical(body) == canonical(wanted), text)
                guard format != nil else { continue }
                let places = fields.map { text.range(of: "\"\($0)\":{")?.lowerBound }
                check("\(what): the fields in the order asked for, inside each app and step too", places.allSatisfy { $0 != nil } && places.compactMap { $0 } == places.compactMap { $0 }.sorted(), text)

                // Dictionaries of another size list the same keys in another order, as another launch does.
                func another(_ value: Any, room: Int) -> Any {
                    if let list = value as? [Any] { return list.map { another($0, room: room) } }
                    guard let object = value as? [String: Any] else { return value }
                    var copy = [String: Any](minimumCapacity: object.count * room)
                    for (key, value) in object { copy[key] = another(value, room: room) }
                    return copy
                }
                let others = (0..<8).compactMap { another(body, room: 1 << $0) as? [String: Any] }
                check("\(what): the same bytes from dictionaries in another order", others.allSatisfy { JSON.request($0) == sent })
                check("\(what): and they were in another order", Set(others.compactMap { try? JSONSerialization.data(withJSONObject: $0) }).count > 1)
            }
        }

        // The answer as it streams: in the order asked for and in every other, cut at every character.
        let apps: [[(String, String)]] = [
            [("name", #""Xcode""#), ("usage", #""310% CPU""#), ("reason", #""A \"build\", running: {all} [cores]""#), ("processes", #"["swift-frontend","XCBBuildService"]"#), ("concern", #""watch""#)],
            [("name", #""Photos""#), ("usage", #""6.4 GB""#), ("reason", #""Indexing""#), ("processes", "[]"), ("concern", #""none""#)],
        ]
        let steps: [[(String, String)]] = [
            [("title", #""Quit Photos""#), ("detail", #""It frees memory, at once""#), ("quit", #""Photos""#)],
            [("title", #""Nothing else""#), ("detail", #""All is well""#), ("quit", #""""#)],
        ]
        func object(_ pairs: [(String, String)]) -> String { "{" + pairs.map { "\"\($0.0)\":\($0.1)" }.joined(separator: ",") + "}" }
        func answer(_ order: [String], turned: Int) -> [(String, String)] {
            func list(_ objects: [[(String, String)]]) -> String { "[" + objects.map { object(Array($0[(turned % $0.count)...] + $0[..<(turned % $0.count)])) }.joined(separator: ",") + "]" }
            let values = ["status": #""busy""#, "verdict": #""Xcode is compiling, and it is normal.""#, "culprits": list(apps), "actions": list(steps), "thermal": #""Fans, low""#]
            return order.map { ($0, values[$0] ?? "null") }
        }
        /// What of the report can be seen, as text; a report that cannot be read yet is nothing.
        func seen(_ report: AnalysisReport?, _ field: String) -> String {
            guard let report else { return "" }
            switch field {
            case "status": return report.status?.rawValue ?? ""
            case "verdict": return report.verdict ?? ""
            case "culprits": return report.culprits.map { "\($0.name)|\($0.usage)|\($0.reason)|\($0.processes.joined(separator: "+"))|\($0.concern)" }.joined(separator: "\n")
            case "actions": return report.actions.map { "\($0.title)|\($0.detail)|\($0.quit)" }.joined(separator: "\n")
            default: return report.thermal ?? ""
            }
        }
        func orders(_ left: [String]) -> [[String]] { left.isEmpty ? [[]] : left.flatMap { first in orders(left.filter { $0 != first }).map { [first] + $0 } } }
        let whole = AnalysisReport.parse(object(answer(order, turned: 0)))
        check("a whole answer is read", whole?.status == .busy && whole?.culprits.count == 2 && whole?.culprits.first?.concern == .watch && whole?.actions.first?.quit == "Photos" && whole?.thermal == "Fans, low", seen(whole, "culprits"))
        var wrong: [String] = []
        var cuts = 0
        for order in orders(order) {
            for turned in 0..<5 {
                // Cut after each field: every field that has arrived is there whole, and nothing of the others.
                let fields = answer(order, turned: turned)
                for count in 0...fields.count {
                    for end in count == fields.count ? ["}"] : [",", ""] {
                        cuts += 1
                        let text = String(object(Array(fields[..<count])).dropLast()) + (count == 0 ? "" : end), report = AnalysisReport.parse(text)
                        // Heat alone is not shown as a report.
                        guard report != nil || fields[..<count].contains(where: { $0.0 != "thermal" }) else { continue }
                        for (place, field) in order.enumerated() where seen(report, field) != (place < count ? seen(whole, field) : "") { wrong.append("\(field) in \(text)") }
                    }
                }
            }
        }
        check("cut off after any field, in any of 120 orders, what has arrived is shown whole (\(cuts))", wrong.isEmpty && cuts > 0, wrong.prefix(3))

        // In the order asked for the verdict is read letter by letter, nothing that is on screen is taken back, and a
        // row's name is whole when it appears.
        let full = object(answer(order, turned: 0))
        let verdictStart = full.range(of: "\"verdict\":\"").map { full.distance(from: full.startIndex, to: $0.upperBound) } ?? 0
        var last: AnalysisReport?, reached: [String] = []
        wrong = []
        for length in 1...full.count {
            let report = AnalysisReport.parse(String(full.prefix(length)))
            for field in order where !seen(report, field).isEmpty && !reached.contains(field) { reached.append(field) }
            guard let whole else { break }
            let now = report ?? AnalysisReport()
            // A space at the very end is left for the letter after it.
            let written = String((whole.verdict ?? "").prefix(max(0, length - verdictStart))).trimmingCharacters(in: .whitespaces)
            if (now.verdict ?? "") != written { wrong.append("verdict at \(length): \(now.verdict ?? "nothing")") }
            if now.culprits.count < (last?.culprits.count ?? 0) || now.culprits.map(\.id) != whole.culprits.prefix(now.culprits.count).map(\.id) { wrong.append("apps at \(length)") }
            if now.actions.count < (last?.actions.count ?? 0) || now.actions.map(\.id) != whole.actions.prefix(now.actions.count).map(\.id) { wrong.append("steps at \(length)") }
            last = report
        }
        check("in the order asked for, the verdict comes letter by letter and nothing is taken back", wrong.isEmpty && reached == order, "\(wrong.prefix(5)), \(reached)")
    }

    /// Stands in for the network in a self-test: keeps the body of every request and fails it.
    private final class CaughtRequest: URLProtocol {
        nonisolated(unsafe) static var bodies: [Data] = []
        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
        override func stopLoading() {}
        override func startLoading() {
            var body = request.httpBody ?? Data()
            if let stream = request.httpBodyStream {
                stream.open()
                var buffer = [UInt8](repeating: 0, count: 65_536)
                while case let count = stream.read(&buffer, maxLength: buffer.count), count > 0 { body.append(contentsOf: buffer[..<count]) }
                stream.close()
            }
            Self.bodies.append(body)
            client?.urlProtocol(self, didFailWithError: URLError(.cancelled))
        }
    }
}
