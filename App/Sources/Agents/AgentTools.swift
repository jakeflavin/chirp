import ChirpCore
import Foundation

/// What each tool does, through the same controllers the app's own screens use.
extension AgentCenter {
    func perform(_ tool: AgentTool, arguments a: JSON, call: AgentCall) async throws -> ToolResult {
        guard let app = AppDelegate.app, let perch = PerchController.shared else { throw AgentRefusal("Chirp is still starting. Try again in a moment.") }
        let library = Library(store: app.store)
        if tool.asksEachTime {
            let what = tool.name == "start_recording" ? "wants to start recording from the microphone." : "wants to read aloud."
            guard await ask(lead: call.agent, text: what + " Allow?") else {
                throw AgentRefusal("The person didn’t allow it.", outcome: "not allowed")
            }
        }
        switch tool.name {
        case "search": return try await search(a, library: library, call: call)
        case "list_items": return try listItems(a, library: library, call: call)
        case "get_item": return try getItem(a, library: library, call: call)
        case "get_transcript": return try getTranscript(a, library: library, call: call)
        case "list_folders": return try listFolders(library: library, call: call)
        case "get_status": return status(perch: perch, call: call)
        case "transcribe_file": return try await transcribe(a, library: library, perch: perch, call: call)
        case "summarize": return try await summarize(a, library: library, perch: perch, call: call)
        case "check_writing": return try await checkWriting(a, perch: perch, call: call)
        case "rephrase": return try await rephrase(a, perch: perch, call: call)
        case "get_job": return try getJob(a, call: call)
        case "cancel_job": return try cancelJobTool(a, call: call)
        case "create_note": return try createNote(a, library: library, app: app, call: call)
        case "append_to_note": return try appendToNote(a, library: library, app: app, call: call)
        case "file_item": return try fileItem(a, library: library, app: app, call: call)
        case "add_dictionary_word": return try addWord(a, app: app, call: call)
        case "start_recording": return try startRecording(a, perch: perch, call: call)
        case "stop_recording": return try await stopRecording(perch: perch, call: call)
        case "read_aloud": return try readAloud(a, library: library, perch: perch, call: call)
        case "stop_reading": return stopReading(perch: perch, call: call)
        case "show_on_perch": return try showOnPerch(a, perch: perch, call: call)
        default: throw AgentRefusal("Unknown tool.")
        }
    }

    // MARK: Helpers

    /// The item, if agents may see its kind. One that may not be seen reads as not there at all.
    private func visibleItem(_ a: JSON, library: Library, key: String = "id") throws -> SavedItem {
        guard let id = a[key]?.int, let item = try library.item(Int64(id)), access.allows(item.kind) else {
            throw AgentRefusal("There’s no item with that id. Use search or list_items to find one.", outcome: "not found")
        }
        return item
    }

    private func kindsAsked(_ a: JSON) -> [AgentKind]? {
        a["kinds"]?.array.map { $0.compactMap { $0.string.flatMap(AgentKind.init(rawValue:)) } }
    }

    private func date(_ a: JSON, _ key: String) throws -> Date? {
        guard let text = a[key]?.string else { return nil }
        if let full = try? Date(text, strategy: .iso8601) { return full }
        // A day alone is that day's start on this Mac's clock.
        let day = DateFormatter()
        day.locale = Locale(identifier: "en_US_POSIX")
        day.timeZone = .current
        day.dateFormat = "yyyy-MM-dd"
        if let only = day.date(from: text) { return only }
        throw AgentRefusal("\(key) must be an ISO 8601 date, for example 2026-12-01.", outcome: "bad date")
    }

    private func summary(of item: SavedItem) -> JSON {
        var row: [String: JSON] = [
            "id": .int(Int(item.id ?? 0)), "kind": .string(AgentKind.of(item.kind).itemName),
            "title": .string(item.title), "created": .date(item.createdAt),
        ]
        if item.duration > 0 { row["duration_seconds"] = .int(Int(item.duration.rounded())) }
        if let folder = item.folderID { row["folder_id"] = .int(Int(folder)) }
        if item.starred { row["starred"] = true }
        return .object(row)
    }

    private static func clock(_ seconds: Double) -> String {
        let s = Int(seconds.rounded(.down))
        return s >= 3600 ? String(format: "%d:%02d:%02d", s / 3600, (s % 3600) / 60, s % 60) : String(format: "%d:%02d", s / 60, s % 60)
    }

    private static func line(_ segment: TranscriptSegment) -> String {
        "[\(clock(segment.start))] \(segment.speaker): \(segment.text)"
    }

    private static func words(_ text: String) -> Int { text.split(whereSeparator: \.isWhitespace).count }

    // MARK: Read

    private func search(_ a: JSON, library: Library, call: AgentCall) async throws -> ToolResult {
        guard let query = a["query"]?.string, !query.trimmingCharacters(in: .whitespaces).isEmpty else { throw AgentRefusal("query is needed.") }
        let limit = min(max(a["limit"]?.int ?? 10, 1), 50)
        let kinds = access.itemKinds(asked: kindsAsked(a))
        let from = try date(a, "from"), to = try date(a, "to")
        let folder = a["folder_id"]?.int.map(Int64.init)
        let found = await AppDelegate.search?.find(query, kinds: kinds, limit: 60) ?? []
        let kept = found.filter { result in
            access.allows(result.item.kind)
                && (folder == nil || result.item.folderID == folder)
                && (from == nil || result.item.createdAt >= from!)
                && (to == nil || result.item.createdAt < to!)
        }.prefix(limit)
        let results: [JSON] = kept.map { result in
            var row = summary(of: result.item).object ?? [:]
            row["passage"] = .string(result.snippet.replacingOccurrences(of: "«", with: "").replacingOccurrences(of: "»", with: ""))
            return .object(row)
        }
        log(call, "search", "\(results.count) result\(results.count == 1 ? "" : "s")")
        return .data(["results": .array(results), "count": .int(results.count)])
    }

    private func listItems(_ a: JSON, library: Library, call: AgentCall) throws -> ToolResult {
        let kinds = access.itemKinds(asked: kindsAsked(a))
        guard !kinds.isEmpty else { return .data(["items": [], "count": 0]) }
        let from = try date(a, "from"), to = try date(a, "to")
        let starred = a["starred"]?.bool ?? false
        let all = try library.items(kinds: kinds, folderID: a["folder_id"]?.int.map(Int64.init), limit: 100_000).filter {
            (from == nil || $0.createdAt >= from!) && (to == nil || $0.createdAt < to!) && (!starred || $0.starred)
        }
        let page = AgentPaging.slice(all, cursor: a["cursor"]?.string, limit: min(max(a["limit"]?.int ?? 25, 1), 100))
        log(call, "list_items", "\(page.items.count) item\(page.items.count == 1 ? "" : "s")")
        var out: [String: JSON] = ["items": .array(page.items.map(summary(of:))), "count": .int(page.items.count), "total": .int(all.count)]
        if let next = page.next { out["next_cursor"] = .string(next) }
        return .data(.object(out))
    }

    private func getItem(_ a: JSON, library: Library, call: AgentCall) throws -> ToolResult {
        let item = try visibleItem(a, library: library)
        guard let id = item.id else { throw AgentRefusal("That item isn’t saved.") }
        var out = summary(of: item).object ?? [:]
        out["updated"] = .date(item.updatedAt)
        let long: String
        switch item.kind {
        case .meeting, .voiceNote:
            if item.kind == .meeting {
                out["notes"] = .string(item.body)
                if !item.rawText.isEmpty { out["own_notes"] = .string(item.rawText) }
                if let people = item.source, !people.isEmpty { out["invited"] = .array(people.split(separator: ",").map { .string($0.trimmingCharacters(in: .whitespaces)) }) }
                let todos = Self.todos(in: item.body)
                if !todos.isEmpty { out["todos"] = .array(todos) }
            } else {
                out["note"] = .string((try library.note(itemID: id))?.markdown ?? item.body)
            }
            if let app = item.appBundleID, !app.isEmpty { out["app"] = .string(app) }
            if !item.summary.isEmpty { out["summary"] = .string(item.summary) }
            let segments = (a["include_transcript"]?.bool ?? true) ? try library.segments(itemID: id) : []
            long = segments.map(Self.line).joined(separator: "\n")
            if !segments.isEmpty { out["speakers"] = .array(Array(Set(segments.map(\.speaker))).sorted().map { .string($0) }) }
        case .document, .note:
            if let extra = try library.documentExtra(itemID: id) {
                if !extra.format.isEmpty { out["format"] = .string(extra.format) }
                if extra.pages > 0 { out["pages"] = .int(extra.pages) }
            }
            if let source = item.source, !source.isEmpty { out["source"] = .string(source) }
            if !item.summary.isEmpty { out["summary"] = .string(item.summary) }
            long = item.body
        case .dictation:
            if let app = item.appBundleID, !app.isEmpty { out["app"] = .string(app) }
            long = item.body
        }
        let page = AgentPaging.page(of: long, cursor: a["cursor"]?.string)
        out[item.kind == .meeting || item.kind == .voiceNote ? "transcript" : "text"] = .string(page.text)
        out["total_characters"] = .int(page.total)
        if let next = page.next { out["next_cursor"] = .string(next) }
        log(call, "get_item", "\(AgentKind.of(item.kind).itemName), \(Self.words(page.text)) words")
        return .data(.object(out))
    }

    /// The to-dos in a meeting's notes, done or not.
    private static func todos(in markdown: String) -> [JSON] {
        markdown.split(separator: "\n").compactMap { raw in
            let line = raw.trimmingCharacters(in: .whitespaces)
            for (mark, done) in [("- [ ] ", false), ("- [x] ", true), ("- [X] ", true), ("* [ ] ", false), ("* [x] ", true)] where line.hasPrefix(mark) {
                return ["text": .string(String(line.dropFirst(mark.count))), "done": .bool(done)]
            }
            return nil
        }
    }

    private func getTranscript(_ a: JSON, library: Library, call: AgentCall) throws -> ToolResult {
        let item = try visibleItem(a, library: library)
        guard item.kind == .meeting || item.kind == .voiceNote || item.kind == .document, let id = item.id else {
            throw AgentRefusal("That item has no transcript.")
        }
        let from = a["from_seconds"]?.double ?? 0, to = a["to_seconds"]?.double ?? .infinity
        let speaker = a["speaker"]?.string
        let lines = try library.segments(itemID: id).filter { $0.end >= from && $0.start <= to && (speaker == nil || $0.speaker == speaker) }
        let page = AgentPaging.slice(lines, cursor: a["cursor"]?.string, limit: AgentPaging.pageLines)
        let rows: [JSON] = page.items.map {
            ["speaker": .string($0.speaker), "start": .double(($0.start * 10).rounded() / 10), "end": .double(($0.end * 10).rounded() / 10), "text": .string($0.text)]
        }
        log(call, "get_transcript", "\(rows.count) line\(rows.count == 1 ? "" : "s")")
        var out: [String: JSON] = ["id": .int(Int(id)), "lines": .array(rows), "total_lines": .int(lines.count)]
        if let next = page.next { out["next_cursor"] = .string(next) }
        return .data(.object(out))
    }

    private func listFolders(library: Library, call: AgentCall) throws -> ToolResult {
        let counts = try library.folderCounts(kinds: access.itemKinds(asked: nil))
        let folders: [JSON] = try library.folders().compactMap { folder in
            guard let id = folder.id else { return nil }
            return ["id": .int(Int(id)), "name": .string(folder.name), "items": .int(counts[id] ?? 0)]
        }
        log(call, "list_folders", "\(folders.count) folder\(folders.count == 1 ? "" : "s")")
        return .data(["folders": .array(folders)])
    }

    private func status(perch: PerchController, call: AgentCall) -> ToolResult {
        let doing: String = switch perch.liveMode {
        case .dictating: "dictating"
        case .meeting: "recording"
        case .finishing: "finishing a recording"
        case .reading: "reading aloud"
        case .working: "working"
        case .rest: "idle"
        }
        var models: [String: JSON] = [:]
        for kind in ModelKind.allCases {
            let state: String = switch AppDelegate.models?.state(kind) ?? .notDownloaded {
            case .notDownloaded: "not downloaded"
            case .downloading: "downloading"
            case .onDisk: "on this Mac"
            case .loading: "loading"
            case .loaded: "loaded"
            case .failed: "failed"
            }
            models[kind.rawValue] = .string(state)
        }
        log(call, "get_status", doing)
        return .data([
            "doing": .string(doing),
            "features_on": .array(Features.shared.set.on.map(\.rawValue).sorted().map { .string($0) }),
            "shared_with_agents": .array(access.shared.map(\.rawValue).sorted().map { .string($0) }),
            "models": .object(models),
            "app_version": .string(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""),
        ])
    }

    // MARK: Models

    /// A file an agent named: it must exist, be a file, and be readable by the person.
    private func file(_ a: JSON, key: String = "path") throws -> URL {
        guard let path = a[key]?.string, path.hasPrefix("/") else { throw AgentRefusal("\(key) must be an absolute path.") }
        let url = URL(fileURLWithPath: path).standardizedFileURL
        var directory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &directory), !directory.boolValue,
            FileManager.default.isReadableFile(atPath: url.path)
        else { throw AgentRefusal("There’s no readable file at that path.", outcome: "no file") }
        return url
    }

    private func transcribe(_ a: JSON, library: Library, perch: PerchController, call: AgentCall) async throws -> ToolResult {
        let url = try file(a)
        guard let dictation = AppDelegate.dictation else { throw AgentRefusal("Chirp is still starting.") }
        let keep = a["save"]?.bool ?? false
        let title = a["title"]?.string
        return await runJob("transcribe_file", call: call) { [weak self] jobID, report in
            guard let self else { throw CancellationError() }
            let job = Jobs.shared.add("a file for \(call.agent)", title: title ?? url.deletingPathExtension().lastPathComponent)
            defer { Jobs.shared.done(job) }
            var saved: Int64?
            report(0, nil, "Waiting for Chirp to be free")
            let finished = await withTaskCancellationHandler {
                await dictation.transcribe(
                    file: url, title: title, job: job,
                    onStep: { step in
                        // "Transcribing · part 3 of 12"
                        let numbers = step.split(whereSeparator: { !$0.isNumber }).compactMap { Double($0) }
                        report(numbers.count == 2 ? numbers[0] : 0, numbers.count == 2 ? numbers[1] : nil, step)
                    },
                    onSaved: { saved = $0 })
            } onCancel: {
                Task { @MainActor in
                    if Jobs.shared.line.isRunning(job) { dictation.cancelImport() } else { Jobs.shared.cancel(job) }
                }
            }
            try Task.checkCancellation()
            guard finished, let id = saved, let item = try library.item(id) else {
                throw AgentRefusal("No speech was found in that file, or it couldn’t be read.", outcome: "no speech")
            }
            let lines = try library.segments(itemID: id)
            let text = lines.map(Self.line).joined(separator: "\n")
            var head: [String: JSON] = ["duration_seconds": .int(Int(item.duration.rounded())), "lines": .int(lines.count)]
            if keep {
                head["item_id"] = .int(Int(id))
                self.log(call, "transcribe_file", "saved, \(Self.words(text)) words", undo: .deleteItem(id))
            } else {
                // Not kept: it was saved only to be transcribed the way the Library's Add does.
                perch.reader.delete(item)
                self.log(call, "transcribe_file", "\(Self.words(text)) words")
            }
            return self.page(head: head, text: text, key: "transcript", job: jobID)
        }
    }

    /// The first page of a long result, keeping the rest for `get_job` with a cursor.
    private func page(head: [String: JSON], text: String, key: String, job: String, cursor: String? = nil) -> ToolResult {
        let page = AgentPaging.page(of: text, cursor: cursor)
        var out = head
        out[key] = .string(page.text)
        out["total_characters"] = .int(page.total)
        if let next = page.next {
            // The rest is kept with the job, for get_job with this cursor.
            jobText[job] = (.object(head), text)
            out["job"] = .string(job)
            out["next_cursor"] = .string(next)
        }
        return .data(.object(out))
    }

    private func sourceText(_ a: JSON, library: Library) throws -> (title: String, text: String) {
        guard let source = a["source"]?.object else { throw AgentRefusal("source is needed: text, item_id or path.") }
        let given = [source["text"] != nil, source["item_id"] != nil, source["path"] != nil].filter { $0 }.count
        guard given == 1 else { throw AgentRefusal("Give exactly one of text, item_id or path in source.") }
        if let text = source["text"]?.string {
            guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw AgentRefusal("The text is empty.") }
            return ("Text from an agent", text)
        }
        if source["item_id"] != nil {
            let item = try visibleItem(.object(source), library: library, key: "item_id")
            if item.kind == .meeting || item.kind == .voiceNote, let id = item.id {
                let lines = try library.segments(itemID: id)
                if !lines.isEmpty { return (item.title, lines.map { "\($0.speaker): \($0.text)" }.joined(separator: "\n")) }
            }
            return (item.title, item.body)
        }
        let url = try file(.object(source))
        let imported = try DocumentImporter.importFile(url)
        return (imported.title, imported.text)
    }

    private func summarize(_ a: JSON, library: Library, perch: PerchController, call: AgentCall) async throws -> ToolResult {
        let source = try sourceText(a, library: library)
        return await runJob("summarize", call: call) { [weak self] _, report in
            guard let self else { throw CancellationError() }
            report(0, nil, "Summarizing")
            let summary = try await perch.reader.summarizeForAgent(source.text) { part, of in
                report(Double(part), Double(of), "Summarizing part \(part) of \(of)")
            }
            self.log(call, "summarize", "\(Self.words(source.text)) words in, \(Self.words(summary)) out")
            return .data(["summary": .string(summary)])
        }
    }

    private func checkWriting(_ a: JSON, perch: PerchController, call: AgentCall) async throws -> ToolResult {
        guard let text = a["text"]?.string, !text.isEmpty else { throw AgentRefusal("text is needed.") }
        guard text.count <= 20_000 else { throw AgentRefusal("That’s too long to check at once: send it in parts of up to 20,000 characters.") }
        let checker = perch.selection.assistant.checker
        let issues = await checker.check(text)
        let rows: [JSON] = issues.map { issue in
            [
                "start": .int(issue.start), "end": .int(issue.end), "text": .string(issue.flagged(in: text)),
                "kind": .string(issue.category.rawValue), "message": .string(issue.message),
                "suggestions": .array(issue.suggestions.prefix(3).map { .string($0.text) }),
            ]
        }
        log(call, "check_writing", "\(rows.count) issue\(rows.count == 1 ? "" : "s")")
        return .data(["issues": .array(rows), "count": .int(rows.count), "offsets": "UTF-16 code units"])
    }

    private func rephrase(_ a: JSON, perch: PerchController, call: AgentCall) async throws -> ToolResult {
        guard let text = a["text"]?.string, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw AgentRefusal("text is needed.") }
        guard text.count <= 6_000 else { throw AgentRefusal("That’s too long: send up to about 6,000 characters at a time.") }
        let task: WritingTask = switch a["style"]?.string {
        case "fix": .fix
        case "shorten": .shorten
        case "rephrase": .rephrase(.neutral)
        default: throw AgentRefusal("style must be fix, shorten or rephrase.")
        }
        let checked = try await perch.selection.assistant.rewriteChecked(task, text: text)
        guard let result = checked.text else {
            log(call, "rephrase", "not offered")
            return .error(RewriteCheck.message(task: task, problems: checked.problems))
        }
        log(call, "rephrase", "\(Self.words(text)) words")
        return .data(["text": .string(result)])
    }

    private func getJob(_ a: JSON, call: AgentCall) throws -> ToolResult {
        guard let id = a["job"]?.string, let job = jobs[id] else { throw AgentRefusal("There’s no job with that id. Jobs are kept for two hours.", outcome: "no job") }
        if let cursor = a["cursor"]?.string, let kept = jobText[id] {
            let key = job.tool == "transcribe_file" ? "transcript" : "text"
            return page(head: kept.head.object ?? [:], text: kept.text, key: key, job: id, cursor: cursor)
        }
        guard job.isFinished, let result = job.result else { return .data(job.status) }
        return result
    }

    private func cancelJobTool(_ a: JSON, call: AgentCall) throws -> ToolResult {
        guard let id = a["job"]?.string, let job = jobs[id], job.agent == call.agent else { throw AgentRefusal("There’s no job with that id.", outcome: "no job") }
        cancelJob(id)
        log(call, "cancel_job", "cancelled")
        return .data(["job": .string(id), "state": "cancelled"])
    }

    // MARK: Write

    private func createNote(_ a: JSON, library: Library, app: AppModel, call: AgentCall) throws -> ToolResult {
        guard let markdown = a["markdown"]?.string, !markdown.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw AgentRefusal("markdown is needed.") }
        guard access.shared.contains(.notes) else { throw AgentRefusal("The person doesn’t share notes with agents, so a note can’t be made.") }
        var item = try library.saveNote(id: nil, markdown: markdown)
        if let title = a["title"]?.string, !title.isEmpty { item.title = title }
        // Marked as made by an agent: shown with the note, and how Undo finds it.
        item.source = "Made by \(call.agent)"
        item = try library.save(item)
        guard let id = item.id else { throw AgentRefusal("The note couldn’t be saved.") }
        if let folder = a["folder_id"]?.int { try library.setFolder(id: id, Int64(folder)) }
        app.libraryVersion += 1
        log(call, "create_note", "\(Self.words(markdown)) words", undo: .deleteItem(id))
        return .data(["id": .int(Int(id)), "title": .string(item.title)])
    }

    private func appendToNote(_ a: JSON, library: Library, app: AppModel, call: AgentCall) throws -> ToolResult {
        let item = try visibleItem(a, library: library)
        guard item.kind == .voiceNote, let id = item.id else { throw AgentRefusal("That item isn’t a note.") }
        guard let added = a["markdown"]?.string, !added.isEmpty else { throw AgentRefusal("markdown is needed.") }
        let before = try library.note(itemID: id)?.markdown ?? item.body
        let joined = before.trimmingCharacters(in: .newlines) + "\n\n" + added
        try library.saveNote(id: id, markdown: joined)
        app.libraryVersion += 1
        log(call, "append_to_note", "\(Self.words(added)) words", undo: .restoreNote(id, markdown: before))
        return .data(["id": .int(Int(id))])
    }

    private func fileItem(_ a: JSON, library: Library, app: AppModel, call: AgentCall) throws -> ToolResult {
        let item = try visibleItem(a, library: library)
        guard let id = item.id else { throw AgentRefusal("That item isn’t saved.") }
        if let folder = a["folder_id"] {
            if case .null = folder {
                try library.setFolder(id: id, nil)
            } else if let wanted = folder.int, try library.folders().contains(where: { $0.id == Int64(wanted) }) {
                try library.setFolder(id: id, Int64(wanted))
            } else {
                throw AgentRefusal("There’s no folder with that id. Use list_folders.")
            }
        }
        if let starred = a["starred"]?.bool { try library.setPinned(id: id, starred) }
        app.libraryVersion += 1
        log(call, "file_item", "moved or pinned", undo: .restorePlace(id, folder: item.folderID, starred: item.starred))
        return .data(["id": .int(Int(id))])
    }

    private func addWord(_ a: JSON, app: AppModel, call: AgentCall) throws -> ToolResult {
        guard let word = a["word"]?.string?.trimmingCharacters(in: .whitespacesAndNewlines), !word.isEmpty, word.count <= 60 else {
            throw AgentRefusal("word is needed, up to 60 characters.")
        }
        let had = try app.engine.dictionary(includeDisabled: true).contains { $0.term.caseInsensitiveCompare(word) == .orderedSame }
        let sayAs = a["say_as"]?.string.flatMap { $0.isEmpty ? nil : $0 }
        let entry = try app.engine.addWord(word, pronunciation: sayAs)
        log(call, "add_dictionary_word", had ? "updated a word" : "added a word", undo: had ? nil : entry.id.map { .removeWord($0) })
        return .data(["word": .string(entry.term)])
    }

    // MARK: Live

    private func startRecording(_ a: JSON, perch: PerchController, call: AgentCall) throws -> ToolResult {
        let kind: RecordingKind = a["kind"]?.string == "meeting" ? .meeting : .voiceNote
        guard Features.on(kind == .meeting ? .meetings : .notes) else { throw AgentRefusal("That kind of recording is switched off in Chirp.") }
        guard perch.recorder.phase == .idle, perch.dictation.phase == .idle else { throw AgentRefusal("Chirp is already recording or listening.", outcome: "busy") }
        perch.recorder.start(kind, title: a["title"]?.string ?? "")
        recordingAgent = call.agent
        log(call, "start_recording", kind == .meeting ? "meeting" : "voice note")
        return .data(["recording": true, "kind": .string(kind == .meeting ? "meeting" : "voiceNote")])
    }

    private func stopRecording(perch: PerchController, call: AgentCall) async throws -> ToolResult {
        guard perch.recorder.phase == .recording else { throw AgentRefusal("Nothing is being recorded.") }
        guard recordingAgent == call.agent else { throw AgentRefusal("This recording wasn’t started by this agent, so it can only be stopped in Chirp.", outcome: "not its recording") }
        let before = perch.recorder.lastSavedID
        perch.recorder.stop()
        recordingAgent = nil
        // Finishing (writing the sound, the last of the transcript) takes seconds; notes are written after.
        let deadline = Date().addingTimeInterval(600)
        while perch.recorder.phase != .idle, Date() < deadline {
            try await Task.sleep(for: .milliseconds(250))
        }
        let saved = perch.recorder.lastSavedID
        log(call, "stop_recording", saved != before ? "saved" : "nothing saved")
        guard let saved, saved != before else { return .data(["saved": false]) }
        return .data(["saved": true, "item_id": .int(Int(saved))])
    }

    private func readAloud(_ a: JSON, library: Library, perch: PerchController, call: AgentCall) throws -> ToolResult {
        guard let source = a["source"]?.object else { throw AgentRefusal("source is needed.") }
        if source["item_id"] != nil {
            let item = try visibleItem(.object(source), library: library, key: "item_id")
            perch.reader.open(item)
            perch.reader.play()
        } else {
            let found = try sourceText(a, library: library)
            perch.reader.readOnce(try DocumentImporter.importText(found.text, title: found.title))
        }
        log(call, "read_aloud", "reading")
        return .data(["reading": true])
    }

    private func stopReading(perch: PerchController, call: AgentCall) -> ToolResult {
        perch.reader.stop()
        log(call, "stop_reading", "stopped")
        return .data(["reading": false])
    }

    private func showOnPerch(_ a: JSON, perch: PerchController, call: AgentCall) throws -> ToolResult {
        guard let text = a["text"]?.string?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { throw AgentRefusal("text is needed.") }
        perch.say("\(call.agent): \(text.prefix(120))", seconds: PerchController.noticeSeconds)
        log(call, "show_on_perch", "shown")
        return .data(["shown": true])
    }
}
