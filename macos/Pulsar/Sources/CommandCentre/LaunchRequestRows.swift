import SwiftUI

/// Launch status is evidence; only an explicit Orchestrator ask may request approval.
struct LaunchRequestRows: View {
    @ObservedObject private var service = SessionLauncherService.shared
    @WindowObservedObject private var sessions = LiveSessionStore.shared
    private var entries: [SessionLaunchQueueEntry] {
        service.entries.map { entry in
            var entry = entry
            let parent = entry.request.parent ?? entry.request.requested_by
            entry.parentTitle = sessions.snapshot.sessions.first { $0.id == parent || $0.cliSessionId == parent }?.displayTitle
            return entry
        }
    }
    var body: some View {
        LaunchRequestList(entries: entries, notices: service.notices,
            approve: { id in Task { await service.approve(id) } }, dismiss: service.dismissStarted)
    }
}

struct LaunchRequestList: View {
    var entries: [SessionLaunchQueueEntry]
    var notices: [LaunchedSession]
    var approve: (String) -> Void
    var dismiss: (String) -> Void
    var body: some View {
        ForEach(notices, id: \.requestId) { notice in
            HStack {
                Label("Started: " + UserFacingText.line(SessionTitle.plain(notice.title), fallback: "Session started"), systemImage: "checkmark.circle")
                Spacer()
                EventButton(id: "LaunchRequestRows.dismiss", surface: "missions", "Dismiss") { dismiss(notice.requestId) }
                    .buttonStyle(GhostButtonStyle())
            }.font(.caption).padding(10)
                .background(DesignTokens.success.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
        }
        ForEach(entries) { entry in
            VStack(alignment: .leading, spacing: 6) {
                Text(UserFacingText.line(SessionTitle.plain(entry.request.title))).font(.headline)
                Text("From " + UserFacingText.line(entry.parentLabel)).font(.caption).foregroundStyle(DesignTokens.textSecondary)
                if !entry.firstLine.isEmpty {
                    Text(UserFacingText.line("“" + entry.firstLine + "”")).font(.callout).lineLimit(3)
                }
                Text(UserFacingText.line(entry.result.reason ?? "Queued for a launch guard."))
                    .font(.caption).foregroundStyle(DesignTokens.warning)
                if entry.needsApproval {
                    EventButton(id: "LaunchRequestRows.allow", surface: "missions", "Allow") { approve(entry.id) }.buttonStyle(SecondaryButtonStyle())
                }
            }.padding(12).frame(maxWidth: .infinity, alignment: .leading)
                .background(DesignTokens.raised, in: RoundedRectangle(cornerRadius: 8))
        }
    }
}

/// Started notices live with Agents and never participate in the action inbox count.
struct LaunchFYINotices: View {
    @ObservedObject var service = SessionLauncherService.shared
    var body: some View {
        LaunchRequestList(entries: [], notices: service.notices, approve: { _ in }, dismiss: service.dismissStarted)
    }
}

/// A queued launch becomes actionable only inside a matching Orchestrator-pushed ask.
struct ExplicitLaunchApproval: View {
    let askID: String
    @ObservedObject var service = SessionLauncherService.shared
    var body: some View {
        if let entry = service.entries.first(where: { $0.id == askID && $0.needsApproval }) {
            EventButton(id: "LaunchRequestRows.allow_session_start", surface: "missions", "Allow session start") { Task { await service.approve(entry.id) } }
                .buttonStyle(SecondaryButtonStyle())
        }
    }
}
