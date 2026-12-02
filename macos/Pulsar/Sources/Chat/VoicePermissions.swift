import AppKit
import AVFoundation
import Speech

enum VoicePermission: Equatable { case notDetermined, denied, granted }

@MainActor
protocol VoicePermissionProviding: AnyObject {
    var microphone: VoicePermission { get }
    var speech: VoicePermission { get }
    func requestMicrophone() async
    func requestSpeech() async
    func openSettings(forSpeech: Bool)
}

@MainActor
final class SystemVoicePermissions: VoicePermissionProviding {
    var microphone: VoicePermission {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: return .granted
        case .notDetermined: return .notDetermined
        default: return .denied
        }
    }
    var speech: VoicePermission {
        switch SFSpeechRecognizer.authorizationStatus() {
        case .authorized: return .granted
        case .notDetermined: return .notDetermined
        default: return .denied
        }
    }
    func requestMicrophone() async {
        NSLog("[VoiceInput] requesting microphone permission")
        let allowed = await AVCaptureDevice.requestAccess(for: .audio)
        NSLog("[VoiceInput] microphone granted=%d", allowed)
    }
    func requestSpeech() async {
        NSLog("[VoiceInput] requesting speech-recognition permission")
        let status = await withCheckedContinuation { continuation in
            SFSpeechRecognizer.requestAuthorization { continuation.resume(returning: $0) }
        }
        NSLog("[VoiceInput] speech authorization=%ld", status.rawValue)
    }
    func openSettings(forSpeech: Bool) {
        let pane = forSpeech ? "Privacy_SpeechRecognition" : "Privacy_Microphone"
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?" + pane) {
            NSWorkspace.shared.open(url)
        }
    }
}
