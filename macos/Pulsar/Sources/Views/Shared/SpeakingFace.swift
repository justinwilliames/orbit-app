import SwiftUI

/// Whose face talks. One face per place, or none: the agent or seat the line came from, or failing
/// that the first of those who share the face. Nothing here runs while nobody speaks.
enum SpeakingFace {
    @MainActor static func id(_ playback: PlaybackState, rows: [LiveSession], isSeat: (LiveSession) -> Bool) -> String? {
        guard playback.speechAnimationActive, let category = playback.audibleCategory else { return nil }
        return id(category: category, sessionRef: playback.sessionRef, rows: rows, isSeat: isSeat)
    }
    static func id(category: String, sessionRef: String?, rows: [LiveSession], isSeat: (LiveSession) -> Bool) -> String? {
        if category == "pulsar" { return rows.filter(isSeat).map(\.id).min() ?? MapGeometry.pulsarID }
        let faces = rows.filter { !isSeat($0) && ($0.isAgent ? $0.castCategory : $0.castSeat ?? "") == category }
        let byID = Dictionary(rows.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        func spokeHere(_ row: LiveSession) -> Bool {
            guard let sessionRef else { return false }
            var step: LiveSession? = row, seen = Set<String>()
            while let at = step, seen.insert(at.id).inserted {
                if [at.id, at.cliSessionId].contains(sessionRef) || at.id == "local_" + sessionRef || at.id.hasPrefix(sessionRef + "/") || at.id.hasPrefix("local_" + sessionRef + "/") { return true }
                step = at.parentId.flatMap { byID[$0] }
            }
            return false
        }
        return faces.min { a, b in
            (spokeHere(a) ? 0 : 1, a.startedAt, a.id) < (spokeHere(b) ? 0 : 1, b.startedAt, b.id)
        }?.id
    }
}

/// The speaker's portrait, on its own so a sample redraws one face and nothing round it.
struct TalkingPortrait: View {
    let viewModel: DashboardViewModel
    let category: String
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    var body: some View {
        let frames = PortraitView.loadFrames(droneName: category)
        let mouth = MouthFrames(amplitude: reduceMotion ? 0 : viewModel.lipSync.amplitude)
        if frames.count == 5 {
            ZStack {
                Image(nsImage: frames[mouth.lower]).resizable().scaledToFill()
                if mouth.upper != mouth.lower, mouth.blend > 0 { Image(nsImage: frames[mouth.upper]).resizable().scaledToFill().opacity(mouth.blend) }
            }
        }
    }
}

/// A row's face in the Agents panel: the one who speaks talks, the rest are still.
struct AgentRowFace: View {
    let viewModel: DashboardViewModel
    let row: LiveSession
    let category: String
    let size: CGFloat
    let visible: Bool
    /// Read only when a line starts or ends.
    @ObservedObject var sessions: LiveSessionStore
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private var speaking: Bool {
        guard visible, viewModel.playback.speechAnimationActive else { return false }
        return SpeakingFace.id(viewModel.playback, rows: sessions.snapshot.live, isSeat: { $0.recoverySeat?.lowercased() == "orchestrator" || (!$0.isAgent && $0.castCategory == "pulsar") }) == row.id
    }
    var body: some View {
        if speaking, !reduceMotion {
            FaceView(category: category, size: size, amplitude: viewModel.lipSync.amplitude, portraitManager: viewModel.portraitManager, animated: true)
        } else {
            FaceView(category: category, size: size)
        }
    }
}
