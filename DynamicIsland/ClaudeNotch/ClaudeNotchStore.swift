/*
 * Atoll (DynamicIsland) — Claude notch bridge
 * SPDX-License-Identifier: GPL-3.0-or-later
 *
 * Turns Claude Code hook events into notch state:
 *   live status, approve/deny cards, done alerts, keep-awake, usage warning.
 */

import AppKit
import Combine
import Defaults
import Foundation
import IOKit.pwr_mgt

enum NotchAgent: String {
    case claude, codex

    var name: String { self == .codex ? "Codex" : "Claude" }

    /// The agent's own apps, in the order the notch tries to open them.
    var appBundleIDs: [String] {
        switch self {
        case .claude: return ["com.anthropic.claudefordesktop", "com.apple.Terminal"]
        case .codex: return ["com.openai.codex", "com.apple.Terminal"]
        }
    }
}

struct ClaudeApproval: Identifiable, Equatable {
    let id = UUID()
    let agent: NotchAgent
    let project: String
    let tool: String
    let detail: String
    /// False when the card cannot show the whole request (long, multi-line, or
    /// containing invisible/bidirectional characters). Then the notch offers
    /// only Deny and Ask in app, so nothing is approved unseen.
    let canApproveHere: Bool
    let receivedAt = Date()

    static func == (lhs: ClaudeApproval, rhs: ClaudeApproval) -> Bool { lhs.id == rhs.id }
}

struct ClaudeBanner: Identifiable, Equatable {
    enum Kind { case status, done, waiting, warning }
    let id = UUID()
    let kind: Kind
    var agent: NotchAgent = .claude
    let title: String
    let subtitle: String
}

@MainActor
final class ClaudeNotchStore: ObservableObject {
    static let shared = ClaudeNotchStore()

    @Published private(set) var approvals: [ClaudeApproval] = []
    @Published private(set) var banner: ClaudeBanner?
    @Published private(set) var workingCount = 0

    private struct Session {
        var project: String
        var working = false
        var lastEvent = Date()
        var plan: [String] = []
        var currentStep: Int?
    }

    private var sessions: [String: Session] = [:]
    private var replies: [UUID: (String?) -> Void] = [:]
    private var bannerTask: Task<Void, Never>?
    private var sleepAssertion: IOPMAssertionID = 0
    private var hasAssertion = false
    private var watchdog: Timer?
    private var cancellables: Set<AnyCancellable> = []
    private var warnedWindows: Set<String> = []

    /// Apps where Claude shows its own approval prompt. When one of them is in
    /// front, the user is already looking at that prompt, so the notch stays out
    /// of the way and lets Claude Code ask as usual.
    static let codingAppBundleIDs: Set<String> = [
        "com.anthropic.claudefordesktop",
        "com.openai.codex", // ChatGPT app, home of Codex
        "com.apple.Terminal",
        "com.googlecode.iterm2",
        "dev.warp.Warp-Stable",
        "com.mitchellh.ghostty",
        "com.microsoft.VSCode",
        "com.todesktop.230313mzl4w4u92", // Cursor
        "com.apple.dt.Xcode"
    ]

    private static let approvalTimeout: TimeInterval = 100
    private static let staleSessionInterval: TimeInterval = 20 * 60

    private init() {
        NSWorkspace.shared.notificationCenter
            .publisher(for: NSWorkspace.didActivateApplicationNotification)
            .receive(on: RunLoop.main)
            .sink { [weak self] note in
                let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
                if let id = app?.bundleIdentifier, Self.codingAppBundleIDs.contains(id) {
                    self?.handBackAllApprovals()
                }
            }
            .store(in: &cancellables)

        LLMUsageManager.shared.$results
            .receive(on: RunLoop.main)
            .sink { [weak self] results in self?.checkUsage(results) }
            .store(in: &cancellables)

        watchdog = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.expireStaleSessions() }
        }
    }

    // MARK: - Events

    func receive(event: [String: Any], agent: NotchAgent = .claude, reply: @escaping (String?) -> Void) {
        let name = event["hook_event_name"] as? String ?? event["type"] as? String ?? ""
        let sessionID = agent.rawValue + ":" + (event["session_id"] as? String ?? "default")
        let project = Self.projectName(from: event["cwd"] as? String)

        switch name {
        case "SessionStart":
            sessions[sessionID] = Session(project: project)
            reply(nil)

        case "UserPromptSubmit":
            markWorking(sessionID, project: project, true)
            reply(nil)

        case "PreToolUse":
            markWorking(sessionID, project: project, true)
            let tool = event["tool_name"] as? String ?? "Tool"
            let input = event["tool_input"] as? [String: Any] ?? [:]
            // Only plan steps reach the notch, not every action.
            if let step = advancePlan(sessionID, tool: tool, input: input) {
                show(ClaudeBanner(kind: .status, agent: agent, title: project, subtitle: step), for: 6)
            }
            reply(nil)

        case "PermissionRequest":
            markWorking(sessionID, project: project, true)
            requestApproval(event: event, agent: agent, project: project, reply: reply)

        case "Notification":
            if (event["notification_type"] as? String) == "idle_prompt" {
                show(ClaudeBanner(kind: .waiting, agent: agent, title: "\(agent.name) is waiting for you", subtitle: project), for: 6)
                Self.playSound("Tink")
            }
            reply(nil)

        case "Stop":
            markWorking(sessionID, project: project, false)
            let message = event["last_assistant_message"] as? String ?? ""
            show(ClaudeBanner(kind: .done, agent: agent, title: "\(agent.name) finished · \(project)", subtitle: Self.summary(of: message)), for: 7)
            Self.playSound("Glass")
            if Defaults[.enableLLMUsageFeature] { LLMUsageManager.shared.refreshAll(force: true) }
            reply(nil)

        case "SessionEnd":
            sessions.removeValue(forKey: sessionID)
            updateKeepAwake()
            reply(nil)

        case "agent-turn-complete": // Codex `notify`
            let message = event["last-assistant-message"] as? String ?? ""
            show(ClaudeBanner(kind: .done, agent: .codex, title: "Codex finished", subtitle: Self.summary(of: message)), for: 7)
            Self.playSound("Glass")
            reply(nil)

        default:
            reply(nil)
        }
    }

    // MARK: - Plan steps

    /// Reads the agent's own task list (Claude Code's TodoWrite / Task tools,
    /// the Claude app's plan, Codex's update_plan) and returns a line such as
    /// "Step 2/5 · Write the tests" when the step in progress changes.
    private func advancePlan(_ sessionID: String, tool: String, input: [String: Any]) -> String? {
        guard var session = sessions[sessionID] else { return nil }
        let before = session.currentStep
        let oldPlan = session.plan

        func adopt(_ items: [[String: Any]], text: (([String: Any]) -> String?)) {
            session.plan = items.compactMap(text)
            session.currentStep = items.firstIndex { ($0["status"] as? String) == "in_progress" }
        }

        switch tool {
        case "TodoWrite":
            adopt(input["todos"] as? [[String: Any]] ?? []) { $0["activeForm"] as? String ?? $0["content"] as? String }
        case "update_plan": // Codex
            adopt(input["plan"] as? [[String: Any]] ?? []) { $0["step"] as? String }
        case "TaskCreate":
            if let subject = input["subject"] as? String { session.plan.append(subject) }
        case "TaskUpdate":
            if (input["status"] as? String) == "in_progress",
               let id = (input["taskId"] as? String).flatMap(Int.init) ?? (input["taskId"] as? Int),
               id >= 1, id <= session.plan.count {
                session.currentStep = id - 1
            }
        default:
            if tool.hasSuffix("update_plan") { // the Claude app's task list
                if let items = input["items"] as? [[String: Any]] {
                    adopt(items) { $0["content"] as? String }
                } else if (input["advance"] as? Bool) == true {
                    let next = (session.currentStep ?? -1) + 1
                    session.currentStep = next < session.plan.count ? next : nil
                } else if let start = input["start"] as? Int, start >= 1, start <= session.plan.count {
                    session.currentStep = start - 1
                }
            }
        }

        sessions[sessionID] = session
        guard let index = session.currentStep, index < session.plan.count else { return nil }
        let previous = before.flatMap { $0 < oldPlan.count ? oldPlan[$0] : nil }
        guard index != before || session.plan[index] != previous else { return nil }
        return "Step \(index + 1)/\(session.plan.count) · \(Self.visible(session.plan[index]))"
    }

    // MARK: - Approvals

    private func requestApproval(event: [String: Any], agent: NotchAgent, project: String, reply: @escaping (String?) -> Void) {
        if let front = NSWorkspace.shared.frontmostApplication?.bundleIdentifier,
           Self.codingAppBundleIDs.contains(front) {
            reply(nil) // user is looking at Claude's own prompt
            return
        }
        let tool = event["tool_name"] as? String ?? "Tool"
        let input = event["tool_input"] as? [String: Any] ?? [:]
        let full = Self.fullDetail(tool: tool, input: input)
        let approval = ClaudeApproval(
            agent: agent,
            project: project,
            tool: Self.friendlyToolName(tool),
            detail: Self.visible(full),
            canApproveHere: Self.isFullyVisible(full)
        )
        approvals.append(approval)
        replies[approval.id] = reply
        Self.playSound("Ping")

        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(Self.approvalTimeout * 1_000_000_000))
            self?.resolve(approval.id, with: nil)
        }
    }

    /// A card must have been on screen this long before Approve counts, so a
    /// click meant for something else cannot approve a card that just appeared.
    static let approveGuard: TimeInterval = 0.8

    func approve(_ approval: ClaudeApproval) {
        guard approval.canApproveHere,
              approvals.first?.id == approval.id,
              Date().timeIntervalSince(approval.receivedAt) >= Self.approveGuard else { return }
        resolve(approval.id, with: #"{"hookSpecificOutput":{"hookEventName":"PermissionRequest","decision":{"behavior":"allow"}}}"#)
    }

    func deny(_ approval: ClaudeApproval) {
        resolve(approval.id, with: #"{"hookSpecificOutput":{"hookEventName":"PermissionRequest","decision":{"behavior":"deny","message":"The user denied this from the Mac notch."}}}"#)
    }

    /// Lets Claude Code show its own prompt instead.
    func askInApp(_ approval: ClaudeApproval) {
        resolve(approval.id, with: nil)
    }

    private func handBackAllApprovals() {
        for approval in approvals { resolve(approval.id, with: nil) }
    }

    private func resolve(_ id: UUID, with answer: String?) {
        guard let reply = replies.removeValue(forKey: id) else { return }
        approvals.removeAll { $0.id == id }
        reply(answer)
    }

    // MARK: - Banners

    private func show(_ newBanner: ClaudeBanner, for seconds: TimeInterval) {
        // A status line never covers a more important alert.
        if newBanner.kind == .status, let current = banner, current.kind != .status { return }
        banner = newBanner
        bannerTask?.cancel()
        bannerTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            guard !Task.isCancelled, self?.banner?.id == newBanner.id else { return }
            self?.banner = nil
        }
    }

    func dismissBanner() {
        bannerTask?.cancel()
        banner = nil
    }

    // MARK: - Keep awake

    private func markWorking(_ sessionID: String, project: String, _ working: Bool) {
        var session = sessions[sessionID] ?? Session(project: project)
        session.working = working
        session.lastEvent = Date()
        sessions[sessionID] = session
        updateKeepAwake()
    }

    private func expireStaleSessions() {
        let now = Date()
        for (id, session) in sessions where session.working && now.timeIntervalSince(session.lastEvent) > Self.staleSessionInterval {
            sessions[id]?.working = false
        }
        updateKeepAwake()
    }

    private func updateKeepAwake() {
        workingCount = sessions.values.filter(\.working).count
        if workingCount > 0, !hasAssertion {
            let result = IOPMAssertionCreateWithName(
                kIOPMAssertPreventUserIdleSystemSleep as CFString,
                IOPMAssertionLevel(kIOPMAssertionLevelOn),
                "AI agent is working" as CFString,
                &sleepAssertion
            )
            hasAssertion = result == kIOReturnSuccess
        } else if workingCount == 0, hasAssertion {
            IOPMAssertionRelease(sleepAssertion)
            hasAssertion = false
        }
    }

    // MARK: - Usage warning

    private func checkUsage(_ results: [ProviderID: UsageResult]) {
        for (provider, agent) in [(ProviderID.claude, NotchAgent.claude), (.codex, .codex)] {
            guard case let .success(snapshot)? = results[provider] else { continue }
            checkUsage(snapshot, agent: agent)
        }
    }

    private func checkUsage(_ snapshot: UsageSnapshot, agent: NotchAgent) {
        let windows: [(String, UsageLimit?)] = [("5-hour", snapshot.sessionLimit), ("weekly", snapshot.weekLimit)]
        for (label, limit) in windows {
            guard let limit, limit.fraction >= 0.8 else { continue }
            let key = "\(agent.rawValue)-\(label)-\(limit.resetsAt?.timeIntervalSince1970 ?? 0)"
            guard !warnedWindows.contains(key) else { continue }
            warnedWindows.insert(key)
            var subtitle = "\(Int((limit.fraction * 100).rounded()))% of your \(label) limit used"
            if let reset = limit.resetsAt {
                let formatter = RelativeDateTimeFormatter()
                formatter.unitsStyle = .short
                subtitle += " · resets \(formatter.localizedString(for: reset, relativeTo: Date()))"
            }
            show(ClaudeBanner(kind: .warning, agent: agent, title: "\(agent.name) usage is high", subtitle: subtitle), for: 8)
            Self.playSound("Funk")
        }
    }

    // MARK: - Text helpers

    static func projectName(from cwd: String?) -> String {
        guard let cwd, !cwd.isEmpty else { return "Claude" }
        return URL(fileURLWithPath: cwd).lastPathComponent
    }

    static func friendlyToolName(_ tool: String) -> String {
        switch tool {
        case "Bash": return "Run a command"
        case "Edit", "MultiEdit", "Write", "NotebookEdit": return "Change a file"
        case "WebFetch": return "Open a web page"
        case "WebSearch": return "Search the web"
        default: return "Use \(tool)"
        }
    }

    /// The whole request, untrimmed: the command, the full file path, URL or query.
    static func fullDetail(tool: String, input: [String: Any]) -> String {
        if let command = input["command"] as? String { return command }
        if let path = input["file_path"] as? String ?? input["notebook_path"] as? String { return path }
        if let url = input["url"] as? String { return url }
        if let query = input["query"] as? String { return query }
        return tool
    }

    static let maxApprovableLength = 100

    /// Characters that could hide or reorder what the card shows.
    private static func isHiddenOrControl(_ scalar: Unicode.Scalar) -> Bool {
        if scalar.properties.generalCategory == .control || scalar.properties.generalCategory == .format { return true }
        return false
    }

    static func isFullyVisible(_ text: String) -> Bool {
        guard !text.isEmpty, text.count <= maxApprovableLength else { return false }
        return !text.unicodeScalars.contains(where: isHiddenOrControl)
    }

    /// What the card shows: invisible characters made visible, length capped.
    static func visible(_ text: String) -> String {
        let cleaned = String(String.UnicodeScalarView(text.unicodeScalars.map { isHiddenOrControl($0) ? "·" : $0 }))
        return cleaned.count > 160 ? String(cleaned.prefix(159)) + "…" : cleaned
    }

    static func describe(tool: String, input: [String: Any]) -> String {
        let file = (input["file_path"] as? String).map { URL(fileURLWithPath: $0).lastPathComponent }
        switch tool {
        case "Edit", "MultiEdit", "Write", "NotebookEdit": return "Editing \(file ?? "a file")"
        case "Read": return "Reading \(file ?? "a file")"
        case "Bash":
            let command = (input["command"] as? String ?? "").split(separator: "\n").first.map(String.init) ?? ""
            return "Running \(String(command.prefix(40)))"
        case "Grep", "Glob": return "Searching the code"
        case "WebFetch", "WebSearch": return "Looking it up online"
        case "Task", "Agent": return "Working with a helper"
        default: return "Using \(tool)"
        }
    }

    static func summary(of message: String) -> String {
        let firstLine = message
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .first { !$0.isEmpty } ?? "Ready for you"
        let cleaned = firstLine.replacingOccurrences(of: "**", with: "").replacingOccurrences(of: "#", with: "")
        return cleaned.count > 90 ? String(cleaned.prefix(89)) + "…" : cleaned
    }

    static func playSound(_ name: String) {
        NSSound(named: NSSound.Name(name))?.play()
    }
}
