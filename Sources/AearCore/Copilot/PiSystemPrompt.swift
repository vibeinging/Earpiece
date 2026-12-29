import Foundation

/// Mirrors upstream `earendil-works/pi` (`packages/coding-agent/src/core/system-prompt.ts`)
/// system prompt structure and section ordering (`preamble`, `<tools>`, `<rules>`,
/// `<addendum>`, `<project_context>`, `<model>`, `<cwd>`).
public enum PiSystemPrompt {
    public struct ModelIdentity: Equatable, Sendable {
        public var id: String
        public var name: String
        public var provider: String

        public init(id: String, name: String, provider: String) {
            self.id = id
            self.name = name
            self.provider = provider
        }
    }

    public struct ContextFile: Equatable, Sendable {
        public var path: String
        public var content: String

        public init(path: String, content: String) {
            self.path = path
            self.content = content
        }
    }

    public struct Options: Equatable, Sendable {
        public var customPrompt: String?
        public var selectedTools: [String]
        public var toolSnippets: [String: String]
        public var toolGuidelines: [String: [String]]
        public var promptGuidelines: [String]
        public var appendSystemPrompt: String
        public var model: ModelIdentity?
        public var cwd: String
        public var contextFiles: [ContextFile]

        public init(
            customPrompt: String? = nil,
            selectedTools: [String] = [],
            toolSnippets: [String: String] = [:],
            toolGuidelines: [String: [String]] = [:],
            promptGuidelines: [String] = [],
            appendSystemPrompt: String = "",
            model: ModelIdentity? = nil,
            cwd: String = ".",
            contextFiles: [ContextFile] = []
        ) {
            self.customPrompt = customPrompt
            self.selectedTools = selectedTools
            self.toolSnippets = toolSnippets
            self.toolGuidelines = toolGuidelines
            self.promptGuidelines = promptGuidelines
            self.appendSystemPrompt = appendSystemPrompt
            self.model = model
            self.cwd = cwd
            self.contextFiles = contextFiles
        }
    }

    public static let defaultPreamble =
        "You are a coding assistant running inside pi, a coding agent harness. Help users inspect files, run commands, and modify code."

    /// Builds ordered prompt sections keyed by name, matching `buildSystemPromptSections` in pi.
    public static func buildSections(_ options: Options) -> [(name: String, text: String)] {
        var rawSections: [(name: String, content: String)] = []

        if let custom = options.customPrompt, !custom.isEmpty {
            rawSections.append(("preamble", custom))
        } else {
            rawSections.append(("preamble", defaultPreamble))

            let visibleTools = options.selectedTools.filter { name in
                guard let snippet = options.toolSnippets[name] else { return false }
                return !snippet.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            }
            let toolsList = visibleTools.isEmpty
                ? "(none)"
                : visibleTools.map { "- \($0): \(options.toolSnippets[$0]!)" }.joined(separator: "\n")
            rawSections.append(("tools", "\(toolsList)\n\nAdditional tools may be available."))
            rawSections.append(("rules", buildRules(options)))
        }

        let addendum = options.appendSystemPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
        if !addendum.isEmpty {
            rawSections.append(("addendum", addendum))
        }

        if !options.contextFiles.isEmpty {
            rawSections.append(("project_context", renderProjectContext(options.contextFiles)))
        }

        if let model = options.model {
            rawSections.append(("model", renderModel(model)))
        }

        let normalizedCwd = options.cwd.replacingOccurrences(of: "\\", with: "/")
        rawSections.append(("cwd", normalizedCwd.isEmpty ? "." : normalizedCwd))

        return rawSections.map { entry in
            if entry.name == "preamble" {
                return (entry.name, entry.content)
            }
            return (entry.name, "<\(entry.name)>\n\(entry.content)\n</\(entry.name)>")
        }
    }

    /// Renders the final system prompt string exactly as pi replays its system message sections.
    public static func build(_ options: Options) -> String {
        buildSections(options).map(\.text).joined(separator: "\n\n")
    }

    /// Convenience helper building options directly from registered `PiAgentTool` instances.
    public static func build(
        tools: [any PiAgentTool],
        promptGuidelines: [String] = [],
        appendSystemPrompt: String = "",
        model: ModelIdentity? = nil,
        cwd: String = ".",
        contextFiles: [ContextFile] = []
    ) -> String {
        var snippets: [String: String] = [:]
        var guidelines: [String: [String]] = [:]
        var names: [String] = []
        for tool in tools {
            names.append(tool.name)
            snippets[tool.name] = tool.promptSnippet
            guidelines[tool.name] = tool.promptGuidelines
        }
        return build(Options(
            selectedTools: names,
            toolSnippets: snippets,
            toolGuidelines: guidelines,
            promptGuidelines: promptGuidelines,
            appendSystemPrompt: appendSystemPrompt,
            model: model,
            cwd: cwd,
            contextFiles: contextFiles
        ))
    }

    private static func buildRules(_ options: Options) -> String {
        var rules: [String] = []
        var seen = Set<String>()
        func addRule(_ rule: String) {
            let normalized = rule.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !normalized.isEmpty, seen.insert(normalized).inserted else { return }
            rules.append(normalized)
        }

        for name in options.selectedTools {
            for rule in options.toolGuidelines[name] ?? [] {
                addRule(rule)
            }
        }
        for rule in options.promptGuidelines {
            addRule(rule)
        }
        addRule("Be concise in your responses")
        addRule("Show file paths clearly when working with files")
        return rules.map { "- \($0)" }.joined(separator: "\n")
    }

    private static func renderProjectContext(_ files: [ContextFile]) -> String {
        var parts = ["Project-specific instructions and guidelines:"]
        for file in files {
            parts.append("<project_instructions path=\"\(file.path)\">\n\(file.content)\n</project_instructions>")
        }
        return parts.joined(separator: "\n\n")
    }

    private static func renderModel(_ model: ModelIdentity) -> String {
        let details = model.name == model.id
            ? "provider: \(model.provider)"
            : "id: \(model.id), provider: \(model.provider)"
        return "You are powered by the model \(model.name) (\(details))."
    }
}
