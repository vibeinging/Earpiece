import Foundation

public struct CopilotWorkspaceProfile: Codable, Equatable, Sendable, Identifiable {
    public var id: String
    public var name: String
    public var folderPaths: [String]
    public var pinnedMeetingKeys: [String]
    public var sessionGoal: String
    public var updatedMS: Int64
    public var cloudDocSubscriptionIDs: [String]
    public var pinnedCloudDocURLs: [String]
    public var meetingInviteText: String
    public var preparedCheatSheet: String
    public var preparedGlossary: [String]
    public var preparedSynonyms: [String: [String]]
    public var preparedUpdatedMS: Int64?

    public init(
        id: String = "wp_\(UUID().uuidString.prefix(8).lowercased())",
        name: String,
        folderPaths: [String] = [],
        pinnedMeetingKeys: [String] = [],
        sessionGoal: String = "",
        updatedMS: Int64 = DayTime.nowMS(),
        cloudDocSubscriptionIDs: [String] = [],
        pinnedCloudDocURLs: [String] = [],
        meetingInviteText: String = "",
        preparedCheatSheet: String = "",
        preparedGlossary: [String] = [],
        preparedSynonyms: [String: [String]] = [:],
        preparedUpdatedMS: Int64? = nil
    ) {
        self.id = id
        self.name = name
        self.folderPaths = folderPaths
        self.pinnedMeetingKeys = pinnedMeetingKeys
        self.sessionGoal = sessionGoal
        self.updatedMS = updatedMS
        self.cloudDocSubscriptionIDs = cloudDocSubscriptionIDs
        self.pinnedCloudDocURLs = pinnedCloudDocURLs
        self.meetingInviteText = meetingInviteText
        self.preparedCheatSheet = preparedCheatSheet
        self.preparedGlossary = preparedGlossary
        self.preparedSynonyms = preparedSynonyms
        self.preparedUpdatedMS = preparedUpdatedMS
    }

    private enum CodingKeys: String, CodingKey {
        case id, name, folderPaths, pinnedMeetingKeys, sessionGoal, updatedMS
        case cloudDocSubscriptionIDs, pinnedCloudDocURLs, meetingInviteText
        case preparedCheatSheet, preparedGlossary, preparedSynonyms, preparedUpdatedMS
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        name = try c.decode(String.self, forKey: .name)
        folderPaths = (try? c.decodeIfPresent([String].self, forKey: .folderPaths)) ?? []
        pinnedMeetingKeys = (try? c.decodeIfPresent([String].self, forKey: .pinnedMeetingKeys)) ?? []
        sessionGoal = (try? c.decodeIfPresent(String.self, forKey: .sessionGoal)) ?? ""
        updatedMS = (try? c.decodeIfPresent(Int64.self, forKey: .updatedMS)) ?? DayTime.nowMS()
        cloudDocSubscriptionIDs = (try? c.decodeIfPresent([String].self, forKey: .cloudDocSubscriptionIDs)) ?? []
        pinnedCloudDocURLs = (try? c.decodeIfPresent([String].self, forKey: .pinnedCloudDocURLs)) ?? []
        meetingInviteText = (try? c.decodeIfPresent(String.self, forKey: .meetingInviteText)) ?? ""
        preparedCheatSheet = (try? c.decodeIfPresent(String.self, forKey: .preparedCheatSheet)) ?? ""
        preparedGlossary = (try? c.decodeIfPresent([String].self, forKey: .preparedGlossary)) ?? []
        preparedSynonyms = (try? c.decodeIfPresent([String: [String]].self, forKey: .preparedSynonyms)) ?? [:]
        preparedUpdatedMS = try? c.decodeIfPresent(Int64.self, forKey: .preparedUpdatedMS)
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
    public var oralToCodeSynonyms: [String: [String]]
    public var preparedCheatSheet: String

    public init(
        profileID: String?,
        profileName: String,
        promptContext: String,
        glossaryTerms: [String],
        indexedFileCount: Int,
        indexedChunkCount: Int,
        buildElapsedMS: Int64,
        oralToCodeSynonyms: [String: [String]] = [:],
        preparedCheatSheet: String = ""
    ) {
        self.profileID = profileID
        self.profileName = profileName
        self.promptContext = promptContext
        self.glossaryTerms = glossaryTerms
        self.indexedFileCount = indexedFileCount
        self.indexedChunkCount = indexedChunkCount
        self.buildElapsedMS = buildElapsedMS
        self.oralToCodeSynonyms = oralToCodeSynonyms
        self.preparedCheatSheet = preparedCheatSheet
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
    public var activeSearchStatus: String = ""

    public init(
        focus: String = "",
        subtext: String = "",
        evidence: CopilotEvidenceCard? = nil,
        replies: [CopilotReplyOption] = [],
        interjectionCue: String = "",
        isStreaming: Bool = false,
        lastUpdatedMS: Int64 = 0,
        lastTriggerReason: String = "",
        activeSearchStatus: String = ""
    ) {
        self.focus = focus
        self.subtext = subtext
        self.evidence = evidence
        self.replies = replies
        self.interjectionCue = interjectionCue
        self.isStreaming = isStreaming
        self.lastUpdatedMS = lastUpdatedMS
        self.lastTriggerReason = lastTriggerReason
        self.activeSearchStatus = activeSearchStatus
    }
}

public struct CopilotTurn: Equatable, Sendable, Identifiable {
    public enum Role: String, Codable, Equatable, Sendable { case me, peer, mixed }

    public var id: String
    public var startMS: Int64
    public var endMS: Int64
    public var role: Role
    public var text: String
    public var draftTail: String?
    public var translatedText: String?
    public var isFinal: Bool
    public var speakerName: String?
    public var speakerOrigin: LiveParticipantSource?
    public var mentionsMe: Bool

    public init(
        id: String = UUID().uuidString,
        startMS: Int64,
        endMS: Int64? = nil,
        role: Role,
        text: String,
        draftTail: String? = nil,
        translatedText: String? = nil,
        isFinal: Bool = true,
        speakerName: String? = nil,
        speakerOrigin: LiveParticipantSource? = nil,
        mentionsMe: Bool = false
    ) {
        self.id = id
        self.startMS = startMS
        self.endMS = endMS ?? startMS
        self.role = role
        self.text = text
        self.draftTail = draftTail
        self.translatedText = translatedText
        self.isFinal = isFinal
        self.speakerName = speakerName
        self.speakerOrigin = speakerOrigin
        self.mentionsMe = mentionsMe
    }
}


public struct CopilotToolStep: Codable, Equatable, Sendable, Identifiable {
    public enum Status: String, Codable, Equatable, Sendable {
        case running
        case succeeded
        case error
    }

    public var id: String
    public var toolName: String
    public var argumentSummary: String
    public var resultSummary: String
    public var status: Status
    public var durationMS: Int64?

    public init(
        id: String = UUID().uuidString,
        toolName: String,
        argumentSummary: String = "",
        resultSummary: String = "",
        status: Status = .running,
        durationMS: Int64? = nil
    ) {
        self.id = id
        self.toolName = toolName
        self.argumentSummary = argumentSummary
        self.resultSummary = resultSummary
        self.status = status
        self.durationMS = durationMS
    }
}

public struct CopilotChatMessage: Equatable, Sendable, Identifiable {
    public enum Role: String, Codable, Equatable, Sendable {
        case user
        case assistant
    }

    public var id: String
    public var role: Role
    public var text: String
    public var citations: [String]
    public var retrievalQuery: String
    public var toolSteps: [CopilotToolStep]
    public var isStreaming: Bool
    public var createdMS: Int64

    public init(
        id: String = UUID().uuidString,
        role: Role,
        text: String,
        citations: [String] = [],
        retrievalQuery: String = "",
        toolSteps: [CopilotToolStep] = [],
        isStreaming: Bool = false,
        createdMS: Int64 = DayTime.nowMS()
    ) {
        self.id = id
        self.role = role
        self.text = text
        self.citations = citations
        self.retrievalQuery = retrievalQuery
        self.toolSteps = toolSteps
        self.isStreaming = isStreaming
        self.createdMS = createdMS
    }
}
