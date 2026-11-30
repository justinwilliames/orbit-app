enum SpeechSurface: Equatable {
    case strip
    case floatingHead

    static func current(windowIsKey: Bool, appIsActive: Bool, windowVisible: Bool) -> Self {
        windowIsKey && appIsActive && windowVisible ? .strip : .floatingHead
    }

    func handoff(to next: Self, isPlaying: Bool) -> Self? {
        isPlaying && self != next ? next : nil
    }
}
