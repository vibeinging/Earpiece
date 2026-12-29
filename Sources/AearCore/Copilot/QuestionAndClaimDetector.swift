import Foundation

public enum CopilotTriggerKind: Equatable, Sendable {
    case mentionedMe
    case none, peerQuestion, technicalOrHistoryClaim, longMonologueInterjection, manualQuery(String)
}

public enum QuestionAndClaimDetector {
    public static func evaluate(
        latestTurn: CopilotTurn, recentTurns: [CopilotTurn], nowMS: Int64,
        workspaceHitScore: Double = 0
    ) -> CopilotTriggerKind {
        guard latestTurn.isFinal, latestTurn.role != .me else { return .none }
        let text = latestTurn.text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !text.isEmpty else { return .none }
        if latestTurn.mentionsMe { return .mentionedMe }
        let questions = ["?", "？", "吗", "怎么", "如何", "为什么", "能否", "是否", "是不是",
                         "什么", "多少", "哪儿", "哪里", "哪个", "能不能", "请问", "你觉得", "你看呢"]
        let starters = ["how ", "what ", "when ", "why ", "which ", "who ", "where ", "can ",
                        "could ", "would ", "should ", "do you ", "does ", "are we ", "is it "]
        if questions.contains(where: text.contains) || starters.contains(where: text.hasPrefix) {
            return .peerQuestion
        }
        let claims = ["上次", "之前", "当时", "约定", "承诺", "已经", "支持", "实现了", "接口", "数据库",
                      "代码", "版本", "性能", "延迟", "上线", "last time", "previously", "agreed",
                      "already", "supports", "implemented", "latency", "api ", "database"]
        if workspaceHitScore >= 3 || claims.contains(where: text.contains) { return .technicalOrHistoryClaim }

        var start = latestTurn.startMS
        var count = 1
        for turn in recentTurns.reversed() where turn.id != latestTurn.id {
            guard turn.role == latestTurn.role, turn.isFinal, turn.startMS <= start,
                  start - turn.startMS <= 30_000 else { break }
            start = turn.startMS
            count += 1
        }
        if text.count >= 240 || (nowMS >= start + 45_000 && count >= 3) { return .longMonologueInterjection }
        return .none
    }
}
