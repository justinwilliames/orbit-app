import SwiftUI

/// Launch notices share Needs you's readable surface, without turning guard queues into approvals.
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
                Label("Started: " + SessionTitle.plain(notice.title), systemImage: "checkmark.circle")
                Spacer()
                Button("Dismiss") { dismiss(notice.requestId) }
                    .buttonStyle(GhostButtonStyle())
            }.font(.caption).padding(10)
                .background(DesignTokens.success.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
        }
        ForEach(entries) { entry in
            VStack(alignment: .leading, spacing: 6) {
                Text(SessionTitle.plain(entry.request.title)).font(.headline)
                Text("From " + entry.parentLabel).font(.caption).foregroundStyle(DesignTokens.textSecondary)
                if !entry.firstLine.isEmpty {
                    Text("“" + entry.firstLine + "”").font(.callout).lineLimit(3)
                }
                Text(entry.result.reason ?? "Queued for a launch guard.")
                    .font(.caption).foregroundStyle(DesignTokens.warning)
                if entry.needsApproval {
                    Button("Allow") { approve(entry.id) }.buttonStyle(SecondaryButtonStyle())
                }
            }.padding(12).frame(maxWidth: .infinity, alignment: .leading)
                .background(DesignTokens.raised, in: RoundedRectangle(cornerRadius: 8))
        }
    }
}
