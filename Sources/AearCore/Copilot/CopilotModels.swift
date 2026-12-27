import Foundation

public struct CopilotWorkspaceProfile: Codable, Equatable, Sendable, Identifiable {
    public var id: String
    public var name: String
    public var folderPaths: [String]
    public var pinnedMeetingKeys: [String]
    public var sessionGoal: String
    public var updatedMS: Int64

    public init(
        id: String = "wp_\(UUID().uuidString.prefix(8).lowercased())",
        name: String,
        folderPaths: [String] = [],
        pinnedMeetingKeys: [String] = [],
        sessionGoal: String = "",
        updatedMS: Int64 = DayTime.nowMS()
    ) {
        self.id = id
        self.name = name
        self.folderPaths = folderPaths
        self.pinnedMeetingKeys = pinnedMeetingKeys
        self.sessionGoal = sessionGoal
        self.updatedMS = updatedMS
    }
}

public struct WorkspaceChunk: Equatable, Sendable, Identifiable {
    public enum Kind: String, Codable, Equatable, Sendable { case code, doc, config }

    public var id: String
    public var rootPath: String
    public var relativePath: String
    public var absolutePath: String
    public var kind: Kind
    public var headingOrSymbol: String
    public var startLine: Int
    public var endLine: Int
    public var snippet: String
    public var symbols: Set<String>

    public init(
        id: String,
        rootPath: String,
        relativePath: String,
        absolutePath: String,
        kind: Kind,
        headingOrSymbol: String,
        startLine: Int,
        endLine: Int,
        snippet: String,
        symbols: Set<String> = []
    ) {
        self.id = id
        self.rootPath = rootPath
        self.relativePath = relativePath
        self.absolutePath = absolutePath
        self.kind = kind
        self.headingOrSymbol = headingOrSymbol
        self.startLine = startLine
        self.endLine = endLine
        self.snippet = snippet
        self.symbols = symbols
    }
}

public struct WorkspaceSearchHit: Equatable, Sendable, Identifiable {
    public var id: String { chunk.id }
    public var chunk: WorkspaceChunk
    public var score: Double
    public var matchedTerms: [String]
    public var citation: String

    public init(
        chunk: WorkspaceChunk,
        score: Double,
        matchedTerms: [String],
        citation: String
    ) {
        self.chunk = chunk
        self.score = score
        self.matchedTerms = matchedTerms
        self.citation = citation
    }
}

public struct HistoricalMeetingHit: Equatable, Sendable, Identifiable {
    public var id: String
    public var day: String
    public var conversationStartMS: Int64
    public var timeMS: Int64
    public var title: String
    public var snippet: String
    public var score: Double
    public var citation: String

    public init(
        id: String,
        day: String,
        conversationStartMS: Int64,
        timeMS: Int64,
        title: String,
        snippet: String,
        score: Double,
        citation: String
    ) {
        self.id = id
        self.day = day
        self.conversationStartMS = conversationStartMS
        self.timeMS = timeMS
        self.title = title
        self.snippet = snippet
        self.score = score
        self.citation = citation
    }
}

public struct WorkspaceBrief: Equatable, Sendable {
    public var profileID: String?
    public var profileName: String
    public var promptContext: String
    public var glossaryTerms: [String]
    public var indexedFileCount: Int
    public var indexedChunkCount: Int
    public var buildElapsedMS: Int64

    public init(
        profileID: String?,
        profileName: String,
        promptContext: String,
        glossaryTerms: [String],
        indexedFileCount: Int,
        indexedChunkCount: Int,
        buildElapsedMS: Int64
    ) {
        self.profileID = profileID
        self.profileName = profileName
        self.promptContext = promptContext
        self.glossaryTerms = glossaryTerms
        self.indexedFileCount = indexedFileCount
        self.indexedChunkCount = indexedChunkCount
        self.buildElapsedMS = buildElapsedMS
    }
}

public struct CopilotReplyOption: Equatable, Sendable, Identifiable {
    public var id: String { "\(stance)|\(primaryText.prefix(24))" }
    public var stance: String
    public var primaryText: String
    public var chineseHint: String?

    public init(
        stance: String,
        primaryText: String,
        chineseHint: String? = nil
    ) {
        self.stance = stance
        self.primaryText = primaryText
        self.chineseHint = chineseHint
    }
}

public struct CopilotEvidenceCard: Equatable, Sendable, Identifiable {
    public var id: String
    public var query: String
    public var conclusion: String
    public var citations: [String]
    public var isFactMismatchWarning: Bool
    public var updatedMS: Int64

    public init(
        id: String = UUID().uuidString,
        query: String,
        conclusion: String,
        citations: [String] = [],
        isFactMismatchWarning: Bool = false,
        updatedMS: Int64 = DayTime.nowMS()
    ) {
        self.id = id
        self.query = query
        self.conclusion = conclusion
        self.citations = citations
        self.isFactMismatchWarning = isFactMismatchWarning
        self.updatedMS = updatedMS
    }
}

public struct CopilotInsightSnapshot: Equatable, Sendable {
    public var focus: String
    public var subtext: String
    public var evidence: CopilotEvidenceCard?
    public var replies: [CopilotReplyOption]
    public var interjectionCue: String
    public var isStreaming: Bool
    public var lastUpdatedMS: Int64
    public var lastTriggerReason: String

    public init(
        focus: String = "",
        subtext: String = "",
        evidence: CopilotEvidenceCard? = nil,
        replies: [CopilotReplyOption] = [],
        interjectionCue: String = "",
        isStreaming: Bool = false,
        lastUpdatedMS: Int64 = 0,
        lastTriggerReason: String = ""
    ) {
        self.focus = focus
        self.subtext = subtext
        self.evidence = evidence
        self.replies = replies
        self.interjectionCue = interjectionCue
        self.isStreaming = isStreaming
        self.lastUpdatedMS = lastUpdatedMS
        self.lastTriggerReason = lastTriggerReason
    }
}

public struct CopilotTurn: Equatable, Sendable, Identifiable {
    public enum Role: String, Codable, Equatable, Sendable { case me, peer, mixed }

    public var id: String
    public var startMS: Int64
    public var role: Role
    public var text: String
    public var translatedText: String?
    public var isFinal: Bool

    public init(
        id: String = UUID().uuidString,
        startMS: Int64,
        role: Role,
        text: String,
        translatedText: String? = nil,
        isFinal: Bool = true
    ) {
        self.id = id
        self.startMS = startMS
        self.role = role
        self.text = text
        self.translatedText = translatedText
        self.isFinal = isFinal
    }
}

