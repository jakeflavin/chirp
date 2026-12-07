import Foundation

/// One tool Chirp offers an agent.
public struct AgentTool: Equatable, Sendable {
    public enum Group: String, Sendable {
        /// Reads the library; changes nothing.
        case read
        /// Runs Chirp's models on what the agent gives it.
        case models
        /// Adds to or changes the library. Each change can be undone from the activity list.
        case write
        /// Uses the microphone, the speakers or the perch: the person is asked each time.
        case live
    }

    public var name: String
    public var title: String
    public var description: String
    public var group: Group
    public var inputSchema: JSON
    /// Offered only while at least one of these features is on. Empty: always offered.
    public var needs: Set<Feature>

    public init(name: String, title: String, description: String, group: Group, inputSchema: JSON, needs: Set<Feature> = []) {
        self.name = name
        self.title = title
        self.description = description
        self.group = group
        self.inputSchema = inputSchema
        self.needs = needs
    }

    /// Asks the person on the perch before each call.
    public var asksEachTime: Bool { group == .live && name != "show_on_perch" && !name.hasPrefix("stop_") }

    var json: JSON {
        [
            "name": .string(name),
            "title": .string(title),
            "description": .string(description),
            "inputSchema": inputSchema,
            "annotations": [
                "title": .string(title),
                "readOnlyHint": .bool(group == .read || name == "get_job"),
                "destructiveHint": .bool(false),
                "idempotentHint": .bool(group == .read),
                "openWorldHint": .bool(false),
            ],
        ]
    }
}

/// Every tool, and which are offered for the features that are on.
public enum AgentCatalog {
    public static func available(features: FeatureSet) -> [AgentTool] {
        all.filter { $0.needs.isEmpty || !$0.needs.isDisjoint(with: features.on) }
    }

    public static func named(_ name: String) -> AgentTool? { all.first { $0.name == name } }

    // MARK: Schema pieces

    static func object(_ properties: [String: JSON], required: [String] = []) -> JSON {
        var schema: [String: JSON] = ["type": "object", "properties": .object(properties), "additionalProperties": false]
        if !required.isEmpty { schema["required"] = .array(required.map { .string($0) }) }
        return .object(schema)
    }

    static func string(_ description: String) -> JSON { ["type": "string", "description": .string(description)] }
    static func integer(_ description: String, minimum: Int = 0) -> JSON {
        ["type": "integer", "minimum": .int(minimum), "description": .string(description)]
    }
    static func boolean(_ description: String) -> JSON { ["type": "boolean", "description": .string(description)] }
    static func choice(_ values: [String], _ description: String) -> JSON {
        ["type": "string", "enum": .array(values.map { .string($0) }), "description": .string(description)]
    }

    static let kinds: JSON = [
        "type": "array",
        "items": ["type": "string", "enum": .array(AgentKind.allCases.map { .string($0.rawValue) })],
        "description": "Only these kinds. Leave out for every kind the person shares with agents.",
    ]
    static let itemID = integer("The item's id, from search or list_items.", minimum: 1)
    static let cursor = string("Where to go on from: the next_cursor a previous call returned.")
    static let dateFrom = string("Only items from this date on (ISO 8601, for example 2026-12-01).")
    static let dateTo = string("Only items before this date (ISO 8601).")
    static let path = string("An absolute path to a file on this Mac that the person can read.")
    static let source: JSON = [
        "type": "object",
        "description": "What to work on: exactly one of text, item_id or path.",
        "properties": [
            "text": ["type": "string", "description": "The text itself."],
            "item_id": ["type": "integer", "minimum": 1, "description": "A library item, from search or list_items."],
            "path": ["type": "string", "description": "An absolute path to a document (PDF, Word, text, web archive) or a sound or video file."],
        ],
        "additionalProperties": false,
    ]

    // MARK: The tools

    public static let all: [AgentTool] = [
        // Read
        AgentTool(
            name: "search", title: "Search Chirp",
            description: "Searches the person's Chirp library by keyword and by meaning: meetings, notes, documents and dictations they share with agents. Returns matches with id, kind, title, date and a short passage. Use get_item for the whole thing.",
            group: .read,
            inputSchema: object([
                "query": string("What to look for, in plain words."),
                "kinds": kinds,
                "folder_id": integer("Only items in this folder, from list_folders.", minimum: 1),
                "from": dateFrom, "to": dateTo,
                "limit": integer("At most this many results (1 to 50, default 10).", minimum: 1),
            ], required: ["query"])),
        AgentTool(
            name: "list_items", title: "List Chirp items",
            description: "Lists the person's Chirp items newest first, by kind, folder, date or pinned. Returns id, kind, title, date and length, a page at a time.",
            group: .read,
            inputSchema: object([
                "kinds": kinds,
                "folder_id": integer("Only items in this folder, from list_folders.", minimum: 1),
                "from": dateFrom, "to": dateTo,
                "starred": boolean("Only pinned items."),
                "limit": integer("Items per page (1 to 100, default 25).", minimum: 1),
                "cursor": cursor,
            ])),
        AgentTool(
            name: "get_item", title: "Get a Chirp item",
            description: "Gets one item. A meeting: title, date, length, people invited, call app, the person's notes, summary, to-dos and the transcript with speakers and times. A note: its Markdown. A document: its text and summary. A dictation: its text. Long text comes a page at a time: pass next_cursor back to go on.",
            group: .read,
            inputSchema: object([
                "id": itemID,
                "include_transcript": boolean("For a recording: include the transcript (default true)."),
                "cursor": cursor,
            ], required: ["id"])),
        AgentTool(
            name: "get_transcript", title: "Get a transcript",
            description: "Gets a meeting's or voice note's transcript, line by line with speaker and time, optionally only part of it or one speaker.",
            group: .read,
            inputSchema: object([
                "id": itemID,
                "speaker": string("Only lines from this speaker, as the transcript names them."),
                "from_seconds": integer("Start this many seconds into the recording."),
                "to_seconds": integer("Stop this many seconds into the recording."),
                "cursor": cursor,
            ], required: ["id"])),
        AgentTool(
            name: "list_folders", title: "List folders",
            description: "Lists the person's Chirp folders with their ids and how many items each holds.",
            group: .read, inputSchema: object([:])),
        AgentTool(
            name: "get_status", title: "Chirp status",
            description: "Says what Chirp is doing now (idle, dictating, recording, reading aloud, working), which models are on this Mac and loaded, which features are on, and what kinds the person shares with agents.",
            group: .read, inputSchema: object([:])),

        // Models
        AgentTool(
            name: "transcribe_file", title: "Transcribe a file",
            description: "Turns speech in a sound or video file on this Mac into text with Chirp's speech model, on the Mac, with times and the speakers told apart. Set save to keep it in the library. Long files return a job: check it with get_job.",
            group: .models,
            inputSchema: object([
                "path": path,
                "save": boolean("Also keep it in the person's library as a transcribed document. Default false."),
                "title": string("A title when saving."),
            ], required: ["path"]),
            needs: [.meetings, .notes]),
        AgentTool(
            name: "summarize", title: "Summarize",
            description: "Summarizes text, a library item or a document file with Chirp's own model on the Mac, the same way Chirp's Summarize does: main points first, each checked against the source. Long sources return a job: check it with get_job.",
            group: .models,
            inputSchema: object(["source": source], required: ["source"]),
            needs: [.summarize]),
        AgentTool(
            name: "check_writing", title: "Check writing",
            description: "Checks text for spelling, grammar and style the way Chirp's writing checks do, and returns each issue with where it is, why, and the suggested fix. Changes nothing.",
            group: .models,
            inputSchema: object(["text": string("The text to check (up to about 20,000 characters).")], required: ["text"]),
            needs: [.write]),
        AgentTool(
            name: "rephrase", title: "Fix, shorten or rephrase",
            description: "Runs Chirp's Fix, Shorten or Rephrase on the person's text with its own model on the Mac. It only reworks what it is given and never adds new content.",
            group: .models,
            inputSchema: object([
                "text": string("The text to rework (a sentence to a few paragraphs)."),
                "style": choice(["fix", "shorten", "rephrase"], "fix: correct mistakes only. shorten: say it in fewer words. rephrase: say it more clearly."),
            ], required: ["text", "style"]),
            needs: [.write]),
        AgentTool(
            name: "get_job", title: "Check a job",
            description: "Says how a job from transcribe_file or summarize is going, and returns its result when it is done. Pass next_cursor from a long result to get its next page.",
            group: .models,
            inputSchema: object(["job": string("The job id a call returned."), "cursor": cursor], required: ["job"])),
        AgentTool(
            name: "cancel_job", title: "Cancel a job",
            description: "Stops a job from transcribe_file or summarize that is still running.",
            group: .models,
            inputSchema: object(["job": string("The job id a call returned.")], required: ["job"])),

        // Write
        AgentTool(
            name: "create_note", title: "Create a note",
            description: "Makes a new note in the person's Chirp library from Markdown. It is marked as made by an agent, and the person can undo it from Chirp.",
            group: .write,
            inputSchema: object([
                "markdown": string("The note, in Markdown. The first line becomes its title unless title is given."),
                "title": string("A title."),
                "folder_id": integer("Put it in this folder, from list_folders.", minimum: 1),
            ], required: ["markdown"]),
            needs: [.notes]),
        AgentTool(
            name: "append_to_note", title: "Add to a note",
            description: "Adds Markdown to the end of one of the person's notes. The person can undo it from Chirp.",
            group: .write,
            inputSchema: object([
                "id": itemID,
                "markdown": string("What to add, in Markdown."),
            ], required: ["id", "markdown"]),
            needs: [.notes]),
        AgentTool(
            name: "file_item", title: "File or pin an item",
            description: "Moves an item to a folder (or out of any folder), or pins or unpins it.",
            group: .write,
            inputSchema: object([
                "id": itemID,
                "folder_id": ["type": ["integer", "null"], "minimum": 1, "description": "The folder to move it to, from list_folders; null to take it out of its folder."],
                "starred": boolean("Pin (true) or unpin (false)."),
            ], required: ["id"])),
        AgentTool(
            name: "add_dictionary_word", title: "Add a word",
            description: "Adds a word or name to Chirp's dictionary so dictation and spelling get it right, and optionally how it is said aloud.",
            group: .write,
            inputSchema: object([
                "word": string("The word or name, spelled the way the person writes it."),
                "say_as": string("How to say it when reading aloud, written as it sounds (for example \"win\" for Nguyen)."),
            ], required: ["word"]),
            needs: [.dictate, .write, .read]),

        // Live
        AgentTool(
            name: "start_recording", title: "Start recording",
            description: "Starts recording from the microphone as a voice note or a meeting. The person is asked on screen to Allow it first and may say no. Stop it with stop_recording.",
            group: .live,
            inputSchema: object([
                "kind": choice(["voiceNote", "meeting"], "voiceNote: just the microphone. meeting: the microphone and the call's sound."),
                "title": string("A title for the recording."),
            ], required: ["kind"]),
            needs: [.meetings, .notes]),
        AgentTool(
            name: "stop_recording", title: "Stop recording",
            description: "Stops the recording this agent started and returns the saved item's id when it is saved.",
            group: .live, inputSchema: object([:]),
            needs: [.meetings, .notes]),
        AgentTool(
            name: "read_aloud", title: "Read aloud",
            description: "Reads text or a library item aloud on this Mac in Chirp's voice. The person is asked on screen to Allow it first.",
            group: .live,
            inputSchema: object(["source": source], required: ["source"]),
            needs: [.read]),
        AgentTool(
            name: "stop_reading", title: "Stop reading",
            description: "Stops Chirp reading aloud.",
            group: .live, inputSchema: object([:]),
            needs: [.read]),
        AgentTool(
            name: "show_on_perch", title: "Show a message",
            description: "Shows a short line on Chirp's perch, the small bar at the edge of the person's screen, the way Chirp's own messages appear. Use it sparingly, to say a long job is done.",
            group: .live,
            inputSchema: object(["text": string("One short sentence, at most 120 characters.")], required: ["text"])),
    ]
}
