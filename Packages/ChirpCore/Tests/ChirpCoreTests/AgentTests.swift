import Foundation
import Testing
@testable import ChirpCore

/// The MCP server agents use: the protocol, the tools offered, what agents may see, and paging.
@Suite struct AgentTests {
    static let tools = AgentCatalog.available(features: .all)

    static func request(_ method: String, id: JSON = 1, params: JSON = [:]) -> JSON {
        ["jsonrpc": "2.0", "id": id, "method": .string(method), "params": params]
    }

    // MARK: The protocol

    @Test func everySupportedVersionIsAgreedAndAnUnknownOneFallsBack() {
        for version in ["2025-03-26", "2025-06-18", "2025-11-25"] {
            var session = MCPSession(appVersion: "0.4.0")
            let action = session.handle(Self.request("initialize", params: ["protocolVersion": .string(version), "clientInfo": ["name": "Claude Code"]]), tools: Self.tools)
            guard case .reply(let reply) = action else { Issue.record("no reply"); return }
            #expect(reply["result"]?["protocolVersion"]?.string == version)
            #expect(reply["result"]?["serverInfo"]?["name"]?.string == "chirp")
            #expect(session.agentName == "Claude Code")
        }
        var session = MCPSession(appVersion: "0.4.0")
        guard case .reply(let reply) = session.handle(Self.request("initialize", params: ["protocolVersion": "2024-11-05"]), tools: Self.tools) else { return }
        #expect(reply["result"]?["protocolVersion"]?.string == "2025-11-25")
    }

    @Test func discoverAnswersAndAnUnsupportedVersionIsRefused() {
        var session = MCPSession(appVersion: "0.4.0")
        guard case .reply(let reply) = session.handle(Self.request("server/discover"), tools: Self.tools) else { Issue.record("no reply"); return }
        #expect(reply["result"]?["supportedVersions"]?.array?.contains("2026-07-28") == true)
        let old = Self.request("tools/list", params: ["_meta": ["io.modelcontextprotocol/protocolVersion": "1999-01-01"]])
        guard case .reply(let refused) = session.handle(old, tools: Self.tools) else { return }
        #expect(refused["error"]?["code"]?.int == -32022)
    }

    @Test func notificationsGetNoReplyAndCancelledIsPassedOn() {
        var session = MCPSession(appVersion: "0.4.0")
        #expect(session.handle(["jsonrpc": "2.0", "method": "notifications/initialized"], tools: Self.tools) == .none)
        let cancel: JSON = ["jsonrpc": "2.0", "method": "notifications/cancelled", "params": ["requestId": 7]]
        #expect(session.handle(cancel, tools: Self.tools) == .cancel(requestID: 7))
        // A response to something we never asked is ignored.
        #expect(session.handle(["jsonrpc": "2.0", "id": 3, "result": [:]], tools: Self.tools) == .none)
    }

    @Test func aToolCallCarriesItsArgumentsAndProgressToken() {
        var session = MCPSession(appVersion: "0.4.0")
        let call = Self.request("tools/call", id: 9, params: [
            "name": "search", "arguments": ["query": "budget"], "_meta": ["progressToken": "p1"],
        ])
        #expect(session.handle(call, tools: Self.tools) == .callTool(id: 9, name: "search", arguments: ["query": "budget"], agent: "An agent", progress: "p1"))
        // Unknown, or arguments that are not an object: refused without running anything.
        guard case .reply(let unknown) = session.handle(Self.request("tools/call", params: ["name": "delete_everything"]), tools: Self.tools) else { return }
        #expect(unknown["error"]?["code"]?.int == -32602)
        guard case .reply(let bad) = session.handle(Self.request("tools/call", params: ["name": "search", "arguments": "x"]), tools: Self.tools) else { return }
        #expect(bad["error"]?["code"]?.int == -32602)
    }

    @Test func aResultCarriesStructuredDataAndAnErrorDoesNot() {
        let ok = MCPSession.reply(id: 1, result: .data(["count": 2]))
        #expect(ok["result"]?["structuredContent"]?["count"]?.int == 2)
        #expect(ok["result"]?["content"]?.array?.first?["text"]?.string == #"{"count":2}"#)
        let failed = MCPSession.reply(id: 1, result: .error("Nope"))
        #expect(failed["result"]?["isError"]?.bool == true)
        #expect(failed["result"]?["structuredContent"] == nil)
        let progress = MCPSession.progress(token: "t", done: 30, total: 120, message: "Transcribing")
        #expect(progress["params"]?["total"]?.double == 120)
        #expect(progress["id"] == nil)
    }

    @Test func linesHaveNoNewlinesAndRoundTrip() {
        let value: JSON = ["text": "two\nlines", "n": 1.5, "list": [true, nil, 3]]
        let line = value.line()
        #expect(!line.contains("\n"))
        #expect(JSON.parse(line) == value)
        #expect(JSON.double(10).int == 10)
        #expect(JSON.double(10.5).int == nil)
    }

    // MARK: Tools offered

    @Test func toolsFollowTheFeatureSwitches() {
        let names = Set(Self.tools.map(\.name))
        #expect(names.count == AgentCatalog.all.count)
        let noSummaries = AgentCatalog.available(features: FeatureSet(on: Set(Feature.allCases).subtracting([.summarize])))
        #expect(!noSummaries.contains { $0.name == "summarize" })
        #expect(noSummaries.contains { $0.name == "search" })
        // Transcribing needs Meetings or Notes; with neither it is gone, with one it stays.
        #expect(!AgentCatalog.available(features: FeatureSet(on: [.dictate])).contains { $0.name == "transcribe_file" })
        #expect(AgentCatalog.available(features: FeatureSet(on: [.notes])).contains { $0.name == "transcribe_file" })
        // With every feature off, reading the library still works.
        let none = Set(AgentCatalog.available(features: .none).map(\.name))
        #expect(none.isSuperset(of: ["search", "list_items", "get_item", "get_status"]))
    }

    @Test func everyToolIsWellFormed() {
        for tool in AgentCatalog.all {
            #expect(tool.inputSchema["type"]?.string == "object", "\(tool.name)")
            #expect(tool.name.allSatisfy { $0.isLowercase || $0 == "_" }, "\(tool.name)")
            #expect(!tool.description.isEmpty && tool.description.count < 600, "\(tool.name)")
            let listed = tool.json
            #expect(listed["annotations"]?["readOnlyHint"]?.bool == (tool.group == .read || tool.name == "get_job"))
            #expect(listed["annotations"]?["destructiveHint"]?.bool == false)
            for required in tool.inputSchema["required"]?.array ?? [] {
                #expect(tool.inputSchema["properties"]?[required.string ?? ""] != nil, "\(tool.name) requires \(required)")
            }
        }
    }

    @Test func onlyMicrophoneAndSpeakerToolsAskEachTime() {
        let asking = Set(AgentCatalog.all.filter(\.asksEachTime).map(\.name))
        #expect(asking == ["start_recording", "read_aloud"])
    }

    // MARK: What agents may see

    @Test func dictationsAreHiddenUntilSharedAndKindsMap() {
        let fresh = AgentAccess(read: { _ in nil })
        #expect(fresh.shared == [.meetings, .notes, .documents])
        #expect(!fresh.allows(.dictation))
        #expect(fresh.allows(.note))
        #expect(AgentKind.of(.note) == .documents)
        #expect(Set(fresh.itemKinds(asked: nil)) == [.meeting, .voiceNote, .document, .note])
        // Asking for a hidden kind gets nothing for it.
        #expect(fresh.itemKinds(asked: [.dictations]).isEmpty)
        #expect(fresh.itemKinds(asked: [.meetings, .dictations]) == [.meeting])
        let saved = AgentAccess(read: { $0 == AgentKind.dictations.settingsKey ? true : $0 == AgentKind.meetings.settingsKey ? false : nil })
        #expect(saved.shared == [.notes, .documents, .dictations])
    }

    @Test func anApprovalIsNamedAfterItsApp() {
        #expect(AgentApproval.shortName(of: "/Applications/Claude.app/Contents/MacOS/Claude") == "Claude")
        #expect(AgentApproval.shortName(of: "/opt/homebrew/bin/node") == "node")
        #expect(AgentApproval.shortName(of: "") == "an unknown program")
        let a = AgentApproval(name: "claude-code", program: "/bin/zsh", allowedAt: .now)
        let b = AgentApproval(name: "claude-code", program: "/Applications/Cursor.app/Contents/MacOS/Cursor", allowedAt: .now)
        #expect(a.id != b.id)
    }

    @Test func activityKeepsThirtyDaysAndTheNewest() {
        let now = Date()
        let entries = (0..<40).map { AgentActivity(date: now.addingTimeInterval(-Double($0) * 86_400), agent: "a", tool: "search", outcome: "3 results") }
        let kept = AgentActivity.pruned(entries, now: now)
        #expect(kept.count == 31)
        #expect(kept.first?.date == now)
        #expect(AgentActivity.pruned(entries, now: now, limit: 5).count == 5)
    }

    // MARK: Paging

    @Test func aShortTextIsOnePage() {
        let page = AgentPaging.page(of: "Hello there.", cursor: nil)
        #expect(page.text == "Hello there.")
        #expect(page.next == nil)
    }

    @Test func aLongTextBreaksAtParagraphsAndEveryCharacterIsSentOnce() {
        let paragraph = String(repeating: "word ", count: 40) + "end.\n\n"
        let text = String(repeating: paragraph, count: 200)
        var cursor: String?
        var joined = ""
        var pages = 0
        repeat {
            let page = AgentPaging.page(of: text, cursor: cursor, size: 2_000)
            joined += page.text
            if page.next != nil { #expect(page.text.hasSuffix("\n\n")) }
            cursor = page.next
            pages += 1
        } while cursor != nil && pages < 100
        #expect(joined == text)
        #expect(pages > 10)
        // A bad cursor starts from the beginning instead of failing.
        #expect(AgentPaging.page(of: "abc", cursor: "nonsense").text == "abc")
        #expect(AgentPaging.page(of: "abc", cursor: "99").text == "")
    }

    @Test func aListIsSlicedWithACursor() {
        let (first, next) = AgentPaging.slice(Array(0..<10), cursor: nil, limit: 4)
        #expect(first == [0, 1, 2, 3] && next == "4")
        let (last, end) = AgentPaging.slice(Array(0..<10), cursor: "8", limit: 4)
        #expect(last == [8, 9] && end == nil)
    }

    @Test func aJobSaysHowItIsGoing() {
        var job = AgentJob(id: AgentJob.newID(), tool: "transcribe_file", agent: "a", started: .now)
        #expect(job.id.hasPrefix("job-") && job.id.count == 12)
        job.state = .running
        job.done = 30
        job.total = 600
        #expect(job.status["state"]?.string == "running")
        #expect(job.status["total"]?.double == 600)
        #expect(!job.isFinished)
        job.state = .cancelled
        #expect(job.isFinished)
    }
}
