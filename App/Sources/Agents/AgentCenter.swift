import ChirpCore
import Foundation
import Observation

/// Agents (Settings › Agents): AI agents on this Mac using Chirp through its MCP server. Holds the switch,
/// what agents may see, the agents the person allowed, the activity list and agents' long jobs, and runs
/// each tool call: approval first, then the tool, then a line in the activity list (never its content).
@MainActor
@Observable
final class AgentCenter {
    static let shared = AgentCenter()

    static let onKey = "agents.on"

    /// The MCP server is listening. Off until the person turns it on.
    var isOn: Bool = UserDefaults.standard.bool(forKey: AgentCenter.onKey) {
        didSet {
            guard isOn != oldValue else { return }
            UserDefaults.standard.set(isOn, forKey: Self.onKey)
            Log.write("agents", isOn ? "agents switched on" : "agents switched off")
            applySwitch()
            if !isOn { endEverything() }
        }
    }

    /// The kinds of item agents may see.
    private(set) var access = AgentAccess(read: { UserDefaults.standard.object(forKey: $0) as? Bool })

    func setShared(_ kind: AgentKind, _ shared: Bool) {
        UserDefaults.standard.set(shared, forKey: kind.settingsKey)
        access = AgentAccess(read: { UserDefaults.standard.object(forKey: $0) as? Bool })
    }

    /// Agents the person allowed, newest first.
    private(set) var approvals: [AgentApproval] = []
    /// What agents did, newest first. Counts only.
    private(set) var activity: [AgentActivity] = []
    /// Agents' transcriptions and summaries, by id.
    private(set) var jobs: [String: AgentJob] = [:]
    @ObservationIgnored var jobTasks: [String: Task<Void, Never>] = [:]
    /// What a finished job returns, kept so its pages can be fetched (`get_job` with a cursor).
    @ObservationIgnored var jobText: [String: (head: JSON, text: String)] = [:]
    /// Calls running now, for the perch's and Settings' "in use" line.
    private(set) var callsRunning = 0
    /// The recording an agent started, so only that agent's stop_recording stops it.
    var recordingAgent: String?

    private var app: AppModel?
    /// The data folder: `--data-dir` in a test copy, Application Support otherwise.
    private(set) var folder = ChirpStore.supportDirectory

    private init() {}

    /// At launch, once every controller exists.
    func start(app: AppModel) {
        self.app = app
        let args = ProcessInfo.processInfo.arguments
        if let i = args.firstIndex(of: "--data-dir"), i + 1 < args.count { folder = URL(fileURLWithPath: args[i + 1]) }
        load()
        AgentServer.shared.setTools(AgentCatalog.available(features: Features.shared.set))
        Features.shared.whenChanged { _, new in
            AgentServer.shared.setTools(AgentCatalog.available(features: new))
        }
        applySwitch()
        registerTestLinks()
    }

    var socketURL: URL { folder.appendingPathComponent("agent.sock") }
    private var storeURL: URL { folder.appendingPathComponent("agents.json") }

    /// The line an agent's settings take, for the Copy buttons in Settings.
    var relayPath: String { Bundle.main.bundleURL.appendingPathComponent("Contents/MacOS/chirp-mcp").path }

    private func applySwitch() {
        AgentServer.shared.setRunning(isOn, path: socketURL.path)
    }

    /// Switched off: questions are taken back, jobs stop, and a recording an agent started stops.
    private func endEverything() {
        if let perch = PerchController.shared, perch.agentQuestion != nil {
            let answer = perch.agentAnswer
            perch.agentQuestion = nil
            perch.agentAnswer = nil
            answer?(false)
        }
        for id in jobs.keys { cancelJob(id) }
    }

    // MARK: Saved state

    private struct Saved: Codable {
        var approvals: [AgentApproval]
        var activity: [AgentActivity]
    }

    private func load() {
        guard let data = try? Data(contentsOf: storeURL), let saved = try? JSONDecoder().decode(Saved.self, from: data) else { return }
        approvals = saved.approvals
        activity = AgentActivity.pruned(saved.activity, now: .now)
    }

    private func save() {
        let saved = Saved(approvals: approvals, activity: activity)
        guard let data = try? JSONEncoder().encode(saved) else { return }
        try? data.write(to: storeURL, options: [.atomic])
        chmod(storeURL.path, 0o600)
    }

    func remove(_ approval: AgentApproval) {
        approvals.removeAll { $0.id == approval.id }
        save()
    }

    func clearActivity() {
        activity = []
        save()
    }

    func log(_ call: AgentCall, _ tool: String, _ outcome: String, undo: AgentUndo? = nil) {
        activity.insert(AgentActivity(date: .now, agent: call.agent, tool: tool, outcome: outcome, undo: undo), at: 0)
        activity = AgentActivity.pruned(activity, now: .now)
        save()
    }

    /// Takes back what an agent wrote.
    func undo(_ entry: AgentActivity) {
        guard let undo = entry.undo, let app else { return }
        let library = Library(store: app.store)
        switch undo {
        case .deleteItem(let id):
            if let item = try? library.item(id) { PerchController.shared?.recorder.delete(item) }
        case .restoreNote(let id, let markdown):
            _ = try? library.saveNote(id: id, markdown: markdown)
        case .restorePlace(let id, let folder, let starred):
            try? library.setFolder(id: id, folder)
            try? library.setPinned(id: id, starred)
        case .removeWord(let id):
            if let entry = (try? app.engine.dictionary(includeDisabled: true))?.first(where: { $0.id == id }) { try? app.engine.delete(entry) }
        }
        app.libraryVersion += 1
        if let i = activity.firstIndex(where: { $0.id == entry.id }) {
            activity[i].undo = nil
            activity[i].outcome += ", undone"
        }
        save()
        Log.write("agents", "an agent's change was undone")
    }

    // MARK: Asking the person

    /// Questions wait their turn: one is on the perch at a time.
    private var asking = false

    /// Asks on the perch and waits for the answer. No answer within a minute is Don't Allow.
    func ask(lead: String, text: String) async -> Bool {
        guard let perch = PerchController.shared else { return false }
        while asking {
            try? await Task.sleep(for: .milliseconds(200))
            if Task.isCancelled { return false }
        }
        asking = true
        defer { asking = false }
        let question = PerchController.AgentQuestion(lead: lead, text: text)
        let answer: Bool = await withCheckedContinuation { continuation in
            var answered = false
            perch.agentAnswer = { allowed in
                guard !answered else { return }
                answered = true
                continuation.resume(returning: allowed)
            }
            perch.agentQuestion = question
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(Self.questionSeconds))
                guard perch.agentQuestion?.id == question.id else { return }
                let answer = perch.agentAnswer
                perch.agentQuestion = nil
                perch.agentAnswer = nil
                answer?(false)
            }
        }
        return answer
    }

    /// How long a question waits for the person.
    static var questionSeconds: Double = 60

    /// The agent is allowed, asking the person the first time.
    private func approved(_ call: AgentCall) async -> Bool {
        if approvals.contains(where: { $0.name == call.agent && $0.program == call.program }) { return true }
        let app = AgentApproval.shortName(of: call.program)
        let lead = call.agent == app || app == "an unknown program" ? call.agent : "\(call.agent) in \(app)"
        guard await ask(lead: lead, text: "wants to use Chirp. Allow?") else { return false }
        approvals.insert(AgentApproval(name: call.agent, program: call.program, allowedAt: .now), at: 0)
        save()
        Log.write("agents", "an agent was allowed")
        return true
    }

    // MARK: Running a call

    /// Runs one tool call: approval, the per-call question for the microphone and speakers, the tool, a line
    /// in the activity list.
    func run(_ name: String, arguments: JSON, call: AgentCall) async -> ToolResult {
        guard isOn else { return .error("Agents are switched off in Chirp’s Settings › Agents.") }
        guard let tool = AgentCatalog.named(name), AgentCatalog.available(features: Features.shared.set).contains(tool) else {
            return .error("That isn’t available: its feature is switched off in Chirp.")
        }
        guard await approved(call) else {
            log(call, name, "not allowed")
            return .error("The person didn’t allow this agent to use Chirp.")
        }
        callsRunning += 1
        defer { callsRunning -= 1 }
        do {
            let result = try await perform(tool, arguments: arguments, call: call)
            return result
        } catch let refused as AgentRefusal {
            log(call, name, refused.outcome)
            return .error(refused.message)
        } catch is CancellationError {
            log(call, name, "cancelled")
            return .error("Cancelled.")
        } catch {
            log(call, name, "failed")
            Log.write("agents", "\(name) failed: \(type(of: error))")
            return .error("Chirp couldn’t do that: \(error.localizedDescription)")
        }
    }

    // MARK: Jobs

    /// Runs `work` as a job. Waits up to `AgentJob.answerWithin` for it; if it is done the result comes back
    /// in the call, otherwise the job's id does. Progress goes to the agent while it waits, if it asked.
    func runJob(
        _ tool: String, call: AgentCall,
        work: @escaping @MainActor (_ job: String, _ report: @escaping @MainActor (Double, Double?, String?) -> Void) async throws -> ToolResult
    ) async -> ToolResult {
        let id = AgentJob.newID()
        jobs[id] = AgentJob(id: id, tool: tool, agent: call.agent, started: .now)
        var handedOver = false
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            self.jobs[id]?.state = .running
            do {
                let result = try await work(id) { done, total, message in
                    self.jobs[id]?.done = done
                    self.jobs[id]?.total = total
                    self.jobs[id]?.message = message
                    if !handedOver { call.progress(done, total, message) }
                }
                self.jobs[id]?.result = result
                self.jobs[id]?.state = result.isError ? .failed : .done
            } catch is CancellationError {
                self.jobs[id]?.state = .cancelled
                self.jobs[id]?.result = .error("The job was cancelled.")
            } catch let refused as AgentRefusal {
                self.jobs[id]?.state = .failed
                self.jobs[id]?.result = .error(refused.message)
            } catch {
                self.jobs[id]?.state = .failed
                self.jobs[id]?.result = .error("Chirp couldn’t do that: \(error.localizedDescription)")
            }
            self.jobTasks[id] = nil
            self.forgetOldJobs()
        }
        jobTasks[id] = task
        let deadline = Date().addingTimeInterval(AgentJob.answerWithin)
        while Date() < deadline, jobs[id]?.isFinished == false {
            if Task.isCancelled {
                // The agent cancelled the call before it was handed a job: the work stops too.
                cancelJob(id)
                return .error("Cancelled.")
            }
            try? await Task.sleep(for: .milliseconds(150))
        }
        if let job = jobs[id], job.isFinished, let result = job.result { return result }
        handedOver = true
        return .data(jobs[id]?.status ?? ["job": .string(id)])
    }

    func cancelJob(_ id: String) {
        jobTasks[id]?.cancel()
        if var job = jobs[id], !job.isFinished {
            job.state = .cancelled
            jobs[id] = job
        }
    }

    private func forgetOldJobs() {
        let cutoff = Date().addingTimeInterval(-AgentJob.keep)
        for (id, job) in jobs where job.isFinished && job.started < cutoff {
            jobs[id] = nil
            jobText[id] = nil
        }
    }

    // MARK: Test links

    private func registerTestLinks() {
        guard LinkHandler.debugEnabled else { return }
        // `agents?on=1&kinds=meetings,notes&wait=2`: the switch, the kinds shared, and how long a question waits.
        LinkHandler.commands["agents"] = { [weak self] q in
            guard let self else { return }
            if let kinds = q["kinds"] {
                let wanted = Set(kinds.split(separator: ",").compactMap { AgentKind(rawValue: String($0)) })
                for kind in AgentKind.allCases { self.setShared(kind, wanted.contains(kind)) }
            }
            if let wait = q["wait"].flatMap(Double.init) { Self.questionSeconds = wait }
            if q["forget"] == "1" {
                self.approvals = []
                self.save()
            }
            if let on = q["on"] { self.isOn = on == "1" }
        }
        // Answers the question on the perch, as the person would.
        LinkHandler.commands["agent-answer"] = { q in
            guard let perch = PerchController.shared, perch.agentQuestion != nil else { return }
            perch.pressSayingButton(q["allow"] == "1" ? 0 : 1)
        }
        // Undo on the newest line that has one, as the person would press it in Settings.
        LinkHandler.commands["agent-undo"] = { [weak self] _ in
            guard let self, let entry = self.activity.first(where: { $0.undo != nil }) else { return }
            self.undo(entry)
        }
        LinkHandler.stateProviders["agents"] = { [weak self] in
            guard let self else { return [:] }
            return [
                "on": self.isOn, "socket": self.socketURL.path, "shared": self.access.shared.map(\.rawValue).sorted(),
                "approvals": self.approvals.map(\.name), "question": PerchController.shared?.agentQuestion?.lead ?? "",
                "activity": self.activity.map { "\($0.tool): \($0.outcome)" }, "jobs": self.jobs.values.map { "\($0.tool) \($0.state.rawValue)" },
                "recordingAgent": self.recordingAgent ?? "",
            ] as [String: Any]
        }
    }
}

/// A tool said no, with words for the agent and a short outcome for the activity list.
struct AgentRefusal: Error {
    var message: String
    var outcome: String

    init(_ message: String, outcome: String = "refused") {
        self.message = message
        self.outcome = outcome
    }
}
