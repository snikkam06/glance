import Speech
import ApplicationServices
import AVFoundation
import Foundation

public enum Access: String, CaseIterable, Sendable {
    case screen, accessibility, microphone
}

@MainActor public enum Permissions {
    public static func check(_ kind: Access, request: Bool) async -> Bool {
        switch kind {
        case .screen:
            if request && !CGPreflightScreenCaptureAccess() { _ = CGRequestScreenCaptureAccess() }
            return CGPreflightScreenCaptureAccess()
        case .accessibility:
            if request && !AXIsProcessTrusted() {
                let prompt = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
                _ = AXIsProcessTrustedWithOptions([prompt: true] as CFDictionary)
            }
            return AXIsProcessTrusted() && CGPreflightPostEventAccess()
        case .microphone:
            if request && AVCaptureDevice.authorizationStatus(for: .audio) == .notDetermined {
                _ = await AVCaptureDevice.requestAccess(for: .audio)
            }
            if request && AVCaptureDevice.authorizationStatus(for: .audio) == .authorized &&
                SFSpeechRecognizer.authorizationStatus() == .notDetermined {
                await withCheckedContinuation { continuation in
                    SFSpeechRecognizer.requestAuthorization { _ in continuation.resume() }
                }
            }
            return mayUseMicrophone
        }
    }

    /// Looks without asking, from any thread.
    public nonisolated static var mayUseMicrophone: Bool {
        AVCaptureDevice.authorizationStatus(for: .audio) == .authorized &&
            SFSpeechRecognizer.authorizationStatus() == .authorized
    }

    /// macOS tells a microphone that was refused from one never asked for, without asking.
    public nonisolated static var isMicrophoneRefused: Bool {
        [.denied, .restricted].contains(AVCaptureDevice.authorizationStatus(for: .audio)) ||
            [.denied, .restricted].contains(SFSpeechRecognizer.authorizationStatus())
    }

    public static func settingsURL(for kind: Access, microphoneGranted: Bool = AVCaptureDevice.authorizationStatus(for: .audio) == .authorized) -> URL {
        let pane: String
        switch kind {
        case .screen: pane = "ScreenCapture"
        case .accessibility: pane = "Accessibility"
        case .microphone: pane = microphoneGranted ? "SpeechRecognition" : "Microphone"
        }
        return URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_" + pane)!
    }
}
