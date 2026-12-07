import AppKit
import ChirpCore
import SwiftUI

/// Settings › Agents: the switch for the MCP server, what agents can see, how to set an agent up, the agents
/// allowed, and what they did.
struct AgentsSettings: View {
    private var center: AgentCenter { AgentCenter.shared }
    @State private var copied: String?

    var body: some View {
        @Bindable var center = center
        Form {
            SettingsSection("AI agents") {
                Toggle(isOn: $center.isOn) {
                    Text("Let AI agents use Chirp")
                    Text("Agents on this Mac, such as Claude Code, can search your library and use Chirp’s models. An agent may send what it reads to its own AI service, outside your Mac")
                }
                .accessibilityIdentifier("agents.on")
                if center.callsRunning > 0 {
                    LabeledContent("Right now", value: center.callsRunning == 1 ? "An agent is using Chirp" : "\(center.callsRunning) agent requests")
                }
            }
            SettingsSection("What agents can see") {
                ForEach(AgentKind.allCases) { kind in
                    Toggle(kind.title, isOn: Binding(get: { center.access.shared.contains(kind) }, set: { center.setShared(kind, $0) }))
                }
            }
            if center.isOn {
                SettingsSection("Set up an agent") {
                    copyRow(
                        "Claude Code", help: "Run this in Terminal",
                        text: "claude mcp add chirp -- \"\(center.relayPath)\"")
                    copyRow(
                        "Other agents", help: "Add this to the agent’s MCP settings",
                        text: #"{ "mcpServers": { "chirp": { "command": ""# + center.relayPath + #"" } } }"#)
                }
            }
            SettingsSection("Allowed agents") {
                if center.approvals.isEmpty {
                    Text("None yet. An agent asks on the perch the first time it uses Chirp").foregroundStyle(.secondary)
                } else {
                    ForEach(center.approvals) { approval in
                        LabeledContent {
                            Button("Remove") { center.remove(approval) }
                        } label: {
                            Text(approval.name)
                            Text("In \(AgentApproval.shortName(of: approval.program)) · since \(approval.allowedAt.formatted(date: .abbreviated, time: .omitted))")
                        }
                    }
                }
            }
            SettingsSection("Activity") {
                if center.activity.isEmpty {
                    Text("Nothing yet. What agents do is listed here for 30 days, without what was searched for or read").foregroundStyle(.secondary)
                } else {
                    ForEach(center.activity.prefix(50)) { entry in
                        LabeledContent {
                            if entry.undo != nil { Button("Undo") { center.undo(entry) } }
                        } label: {
                            Text("\(entry.agent) · \(entry.tool.replacingOccurrences(of: "_", with: " "))")
                            Text("\(entry.outcome) · \(entry.date.formatted(date: .abbreviated, time: .shortened))")
                        }
                    }
                    Button("Clear Activity") { center.clearActivity() }
                }
            }
        }
    }

    private func copyRow(_ title: String, help: String, text: String) -> some View {
        LabeledContent {
            Button(copied == title ? "Copied" : "Copy") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(text, forType: .string)
                copied = title
            }
        } label: {
            Text(title)
            Text(help + ": " + text).textSelection(.enabled).lineLimit(3)
        }
    }
}
