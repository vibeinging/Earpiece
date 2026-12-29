import AearAudio
import AearCore
import AppKit
import ApplicationServices
import Darwin

@MainActor
final class MeetingWindowInspector {
    private let queue = DispatchQueue(label: "com.four.aear.meeting-window", qos: .utility)
    private var scan: Scan?

    static func isAccessibilityTrusted() -> Bool { AXIsProcessTrusted() }

    static func promptAccessibilityPermission() {
        let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        _ = AXIsProcessTrustedWithOptions([key: true] as CFDictionary)
    }

    func start(meeting: ActiveMeeting, excludedSelfNames: Set<String>,
               onUpdate: @escaping @MainActor (MeetingParticipantSnapshot) -> Void) {
        stop()
        let scan = Scan(queue: queue)
        self.scan = scan
        scan.timer.schedule(deadline: .now(), repeating: .milliseconds(1200), leeway: .milliseconds(80))
        scan.timer.setEventHandler { [weak scan] in
            guard let scan, !scan.timer.isCancelled else { return }
            let snapshot = scan.read(meeting, excluding: excludedSelfNames)
            DispatchQueue.main.async { [weak scan] in
                guard let scan, !scan.timer.isCancelled else { return }
                onUpdate(snapshot)
            }
        }
        scan.timer.resume()
    }

    #if EARPIECE_HUD_TESTS
    var isPolling: Bool { scan != nil }
    #endif

    func stop() {
        scan?.timer.cancel()
        scan = nil
    }

    // All mutable scan state belongs to the serial utility queue. Cancellation
    // also invalidates callbacks already waiting on the main queue.
    private final class Scan: @unchecked Sendable {
        let timer: DispatchSourceTimer
        private var manualAccessibility = Set<pid_t>()

        init(queue: DispatchQueue) {
            timer = DispatchSource.makeTimerSource(queue: queue)
        }

        private func targetPIDs(_ meeting: ActiveMeeting) -> Set<pid_t> {
            var pids = Set(MeetingDetector.processPIDs(for: meeting))
            // Audio helpers may not be registered as running GUI applications.
            let roots = Set(pids.compactMap { pid -> String? in
                var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)
                guard proc_pidpath(pid, &buffer, UInt32(buffer.count)) > 0 else { return nil }
                let path = String(cString: buffer)
                guard let range = path.range(of: ".app/", options: .caseInsensitive) else { return nil }
                return String(path[..<range.upperBound])
            })
            for app in NSWorkspace.shared.runningApplications where !app.isTerminated {
                let path = app.executableURL?.path ?? ""
                if MeetingApp.match(bundleID: app.bundleIdentifier ?? "", executablePath: path) == meeting.app ||
                    roots.contains(where: { path.hasPrefix($0) }) {
                    pids.insert(app.processIdentifier)
                }
            }
            return pids
        }

        static func acceptsTitle(_ title: String, app: MeetingApp) -> Bool {
            if [.tencentMeeting, .zoom, .faceTime].contains(app) { return true }
            return matchesCall(title, title: true)
        }

        // Word boundaries keep "callback", "Meetup" and "muted" out. Never
        // use arbitrary chat messages or document contents as control labels.
        static func matchesCall(_ text: String, title: Bool) -> Bool {
            let label = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !label.isEmpty else { return false }
            if title && label.range(of: #"(文档|聊天|会议纪要|会议记录|\.docx?\b|\.pdf\b|\b(notes|docs|chat|minutes)\b)"#,
                                    options: [.regularExpression, .caseInsensitive]) != nil { return false }
            let pattern = title
                ? #"(会议|通话|正在讲话|正在发言|\b(meeting|call|meet|talking|speaking)\b)"#
                : #"^(视频会议|会议|语音通话|视频通话|通话|正在讲话|正在发言|参会者|静音|解除静音|取消静音|离开会议|结束会议|挂断|meeting|call|meet|talking|speaking|mute|unmute|leave|hang up|end call|leave meeting)(?:$|[:：\s(（])"#
            return label.range(of: pattern, options: [.regularExpression, .caseInsensitive]) != nil
        }

        static func confirmsControl(_ text: String, role: String?) -> Bool {
            // Chat toolbars often offer to *start* a call. A dial button
            // alone is not evidence of a call already in progress.
            let label = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if role == kAXStaticTextRole {
                return label.range(of: #"^(正在讲话|正在发言|Talking|Speaking)\s*[:：]"#,
                                   options: [.regularExpression, .caseInsensitive]) != nil
            }
            guard role == kAXButtonRole || role == kAXCheckBoxRole || role == kAXMenuButtonRole ||
                  role == kAXRadioButtonRole || role == kAXWindowRole else { return false }
            if role != kAXWindowRole && ["视频会议", "会议", "语音通话", "视频通话", "通话", "call", "meet", "meeting"]
                .contains(label.lowercased()) { return false }
            return matchesCall(label, title: false)
        }

        func read(_ meeting: ActiveMeeting, excluding names: Set<String>) -> MeetingParticipantSnapshot {
            let pids = targetPIDs(meeting)
            let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements],
                                                      kCGNullWindowID) as? [[String: Any]] ?? []
            var titles = [String]()
            var visible = Set<pid_t>()
            for window in windows {
                guard let pid = window[kCGWindowOwnerPID as String] as? pid_t, pids.contains(pid),
                      let layer = window[kCGWindowLayer as String] as? Int, (0..<20).contains(layer) else { continue }
                visible.insert(pid)
                if let title = window[kCGWindowName as String] as? String, !title.isEmpty,
                   Self.acceptsTitle(title, app: meeting.app) {
                    titles.append(title)
                }
            }
            let trusted = AXIsProcessTrusted()
            var texts = [String]()
            if trusted {
                let deadline = DispatchTime.now() + .milliseconds(1000)
                var remaining = 400
                for pid in visible.sorted() + pids.subtracting(visible).sorted() {
                    guard remaining > 0, !timer.isCancelled, DispatchTime.now() < deadline else { break }
                    let app = AXUIElementCreateApplication(pid)
                    AXUIElementSetMessagingTimeout(app, 0.20)
                    if [.feishu, .teams, .slack, .discord, .otherCall].contains(meeting.app),
                       manualAccessibility.insert(pid).inserted {
                        AXUIElementSetAttributeValue(app, "AXManualAccessibility" as CFString, kCFBooleanTrue)
                    }
                    collect(app, kind: meeting.app, deadline: deadline, remaining: &remaining, titles: &titles, texts: &texts)
                }
            }
            let parsed = MeetingAXTextParser.parse(
                appName: meeting.app.displayName,
                isOneOnOneCallApp: [.weChat, .weCom, .faceTime, .qq].contains(meeting.app),
                windowTitles: titles, axTexts: texts, excludedSelfNames: names
            )
            return MeetingParticipantSnapshot(
                meetingTitle: parsed.meetingTitle, appDisplayName: meeting.app.displayName,
                activeSpeakerName: parsed.activeSpeaker,
                activeSpeakerUpdatedMS: parsed.activeSpeaker == nil ? nil : DayTime.nowMS(),
                participants: parsed.participants, accessibilityAuthorized: trusted
            )
        }

        private func elements(_ node: AXUIElement, _ attribute: String, limit: Int) -> [AXUIElement] {
            guard limit > 0 else { return [] }
            var values: CFArray?
            guard AXUIElementCopyAttributeValues(node, attribute as CFString, 0, limit, &values) == .success
            else { return [] }
            return values as? [AXUIElement] ?? []
        }

        static func nodeBudget(remaining: Int, confirmed: Bool, visited: Int) -> Int {
            let unconfirmedBudget = 45
            return confirmed ? remaining : min(remaining, max(0, unconfirmedBudget - visited))
        }

        static func isRosterContainer(role: String?, title: String?, description: String?) -> Bool {
            guard let role, [kAXListRole, kAXTableRole, kAXOutlineRole, kAXGroupRole, kAXScrollAreaRole]
                .contains(role) else { return false }
            return [title, description].compactMap { $0 }.contains(where: isRosterHeading)
        }

        private static func isRosterHeading(_ text: String) -> Bool {
            text.range(of: #"^(?:参会[人者]|成员|participants|attendees)(?:$|[\s(（:：\[])"#,
                       options: [.regularExpression, .caseInsensitive]) != nil
        }

        static func rosterEntry(_ text: String, role: String?) -> String? {
            guard ![kAXButtonRole, kAXMenuButtonRole, kAXCheckBoxRole, kAXRadioButtonRole].contains(role ?? ""),
                  !isRosterHeading(text), (2...32).contains(text.count),
                  text.range(of: #"[:：\r\n]|^(?:邀请|移除|更多|举手|开启视频|关闭视频|invite|remove|more|raise hand)$"#,
                             options: [.regularExpression, .caseInsensitive]) == nil,
                  !matchesCall(text, title: false) else { return nil }
            return "参会人：\(text)"
        }

        static func appendCandidate(_ text: String, role: String?, inRoster: Bool, to candidates: inout [String]) {
            if !inRoster || confirmsControl(text, role: role) {
                candidates.append(text)
            } else if let entry = rosterEntry(text, role: role) {
                // A roster prefix between a split status label and its name
                // would tell the parser to treat the name only as an attendee.
                if let previous = candidates.last,
                   previous.range(of: #"^(正在讲话|正在发言|当前发言|发言人|主讲人|talking|speaking|active speaker)\s*[:：]$"#,
                                  options: [.regularExpression, .caseInsensitive]) != nil {
                    candidates.append(text)
                }
                candidates.append(entry)
            }
        }

        private struct Node {
            let element: AXUIElement
            let rosterLevels: Int
        }

        private func collect(_ app: AXUIElement, kind: MeetingApp, deadline: DispatchTime,
                             remaining: inout Int, titles: inout [String], texts: inout [String]) {
            let attributes = [kAXTitleAttribute, kAXValueAttribute, kAXDescriptionAttribute, kAXRoleAttribute] as CFArray
            typealias Window = (element: AXUIElement, title: String, confirmed: Bool)
            var calls = [Window]()
            var probes = [Window]()
            for window in elements(app, kAXWindowsAttribute, limit: remaining) {
                guard !timer.isCancelled, DispatchTime.now() < deadline else { break }
                var value: CFTypeRef?
                AXUIElementCopyAttributeValue(window, kAXTitleAttribute as CFString, &value)
                let title = value as? String ?? ""
                if Self.acceptsTitle(title, app: kind) { calls.append((window, title, true)) }
                else { probes.append((window, title, false)) }
            }

            for window in calls + probes {
                var level = [Node(element: window.element, rosterLevels: 0)]
                var confirmed = window.confirmed
                let initial = remaining
                var candidates = [String]()
                for depth in 0...10 {
                    var parents = [Node]()
                    for node in level {
                        guard Self.nodeBudget(remaining: remaining, confirmed: confirmed, visited: initial - remaining) > 0,
                              !timer.isCancelled, DispatchTime.now() < deadline else { break }
                        remaining -= 1
                        var values: CFArray?
                        var childLevels = max(0, node.rosterLevels - 1)
                        if AXUIElementCopyMultipleAttributeValues(node.element, attributes, [], &values) == .success,
                           let fields = values as? [Any], fields.count == 4 {
                            let role = fields[3] as? String
                            let title = fields[0] as? String
                            let description = fields[2] as? String
                            if depth > 0 && [title, description].compactMap({ $0 }).contains(where: {
                                $0.range(of: #"^(?:聊天|消息|chat|messages)(?:$|[\s(（:：\[])"#,
                                         options: [.regularExpression, .caseInsensitive]) != nil
                            }) { continue }
                            let roster = Self.isRosterContainer(role: role, title: title, description: description)
                            if roster { childLevels = 4 }
                            var labels = Set<String>()
                            for (field, value) in fields.prefix(3).enumerated() {
                                guard !(depth == 0 && field == 0), let raw = value as? String,
                                      (1...160).contains(raw.prefix(161).count) else { continue }
                                let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                                guard !text.isEmpty, labels.insert(text).inserted else { continue }
                                if !confirmed && depth <= 3 && Self.confirmsControl(text, role: role) {
                                    confirmed = true
                                }
                                if roster && Self.isRosterHeading(text) { continue }
                                Self.appendCandidate(text, role: role, inRoster: node.rosterLevels > 0, to: &candidates)
                                if role == kAXStaticTextRole && Self.confirmsControl(text, role: role) { break }
                            }
                        }
                        parents.append(Node(element: node.element, rosterLevels: childLevels))
                    }
                    let budget = Self.nodeBudget(remaining: remaining, confirmed: confirmed, visited: initial - remaining)
                    guard depth < 10, depth < 3 || confirmed, budget > 0 else { break }
                    // Keep each parent's children together in AX order. A split
                    // speaker label must immediately precede its sibling name.
                    var next = [Node]()
                    for parent in parents {
                        guard next.count < budget, !timer.isCancelled, DispatchTime.now() < deadline else { break }
                        let children = elements(parent.element, kAXChildrenAttribute, limit: budget - next.count)
                        next += children.map { Node(element: $0, rosterLevels: parent.rosterLevels) }
                    }
                    if next.isEmpty { break }
                    level = next
                }
                if confirmed {
                    if (1...160).contains(window.title.prefix(161).count) { titles.append(window.title) }
                    texts += candidates
                }
                if remaining == 0 || timer.isCancelled || DispatchTime.now() >= deadline { break }
            }
        }
    }
}

#if EARPIECE_HUD_TESTS
extension MeetingWindowInspector {
    static func testPollingLifecycle() async throws {
        precondition(Scan.nodeBudget(remaining: 355, confirmed: false, visited: 45) == 0)
        precondition(Scan.nodeBudget(remaining: 355, confirmed: false, visited: 0) == 45)
        precondition(Scan.nodeBudget(remaining: 355, confirmed: true, visited: 45) == 355)
        precondition(Scan.nodeBudget(remaining: 7, confirmed: false, visited: 1) == 7)
        for role in [kAXListRole, kAXTableRole, kAXOutlineRole, kAXGroupRole, kAXScrollAreaRole] {
            precondition(Scan.isRosterContainer(role: role, title: "参会者（4）", description: nil))
            precondition(Scan.isRosterContainer(role: role, title: nil, description: "PARTICIPANTS [2]"))
            precondition(!Scan.isRosterContainer(role: role, title: "成员聊天", description: "Chat"))
        }
        precondition(!Scan.isRosterContainer(role: kAXButtonRole, title: "成员", description: nil))
        precondition(Scan.rosterEntry("张三", role: kAXStaticTextRole) == "参会人：张三")
        precondition(Scan.rosterEntry("静音", role: kAXStaticTextRole) == nil)
        precondition(Scan.rosterEntry("邀请", role: kAXButtonRole) == nil)
        for app in MeetingApp.allCases where ![.tencentMeeting, .zoom, .faceTime].contains(app) {
            for title in ["张三", "研发群聊天", "会议纪要 - 飞书文档", "Meeting notes", "Callback"] {
                precondition(!Scan.acceptsTitle(title, app: app))
            }
            precondition(Scan.acceptsTitle("张三 · 语音通话", app: app))
            precondition(Scan.acceptsTitle("Google Meet - Review", app: app))
        }
        precondition(Scan.acceptsTitle("项目评审", app: .zoom))
        precondition(Scan.confirmsControl("解除静音", role: kAXButtonRole))
        precondition(Scan.confirmsControl("正在讲话：张三", role: kAXStaticTextRole))
        precondition(!Scan.confirmsControl("语音通话", role: kAXButtonRole))
        precondition(!Scan.confirmsControl("会议", role: kAXTextAreaRole))
        precondition(!Scan.matchesCall("给张三打个通话", title: false))
        var siblingTexts = [String]()
        for text in ["正在讲话：", "张三", "李四"] {
            Scan.appendCandidate(text, role: kAXStaticTextRole, inRoster: true, to: &siblingTexts)
        }
        let parsed = MeetingAXTextParser.parse(appName: nil, isOneOnOneCallApp: false,
                                               windowTitles: [], axTexts: siblingTexts)
        precondition(parsed.activeSpeaker == "张三" && parsed.participants == ["张三", "李四"])
        // No process IDs and no matching app bundle for the generic fallback.
        let inspector = MeetingWindowInspector()
        defer { inspector.stop() }
        let meeting = ActiveMeeting(app: .otherCall, processObjectIDs: [])
        var updates = 0
        inspector.start(meeting: meeting, excludedSelfNames: []) { _ in
            preconditionFailure("A replaced scan must not publish a stale snapshot")
        }
        inspector.start(meeting: meeting, excludedSelfNames: []) { snapshot in
            precondition(snapshot.appDisplayName == meeting.app.displayName)
            precondition(snapshot.activeSpeakerName == nil && snapshot.participants.isEmpty)
            updates += 1
        }
        for _ in 0..<80 where updates < 2 { try await Task.sleep(for: .milliseconds(50)) }
        precondition(updates >= 2)
        inspector.stop()
        let stoppedAt = updates
        try await Task.sleep(for: .milliseconds(1400))
        precondition(updates == stoppedAt)
    }
}
#endif
