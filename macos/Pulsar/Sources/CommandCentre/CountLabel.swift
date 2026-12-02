import Foundation

func plural(_ n: Int, _ singular: String, _ plural: String? = nil) -> String {
    "\(n) " + (n == 1 ? singular : (plural ?? singular + "s"))
}

enum CountLabel {
    static func work(sessions: Int, agents: Int) -> String {
        plural(sessions, "session") + " · " + plural(agents, "agent")
    }
}
