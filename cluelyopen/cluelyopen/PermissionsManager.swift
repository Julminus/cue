//
//  PermissionsManager.swift
//  cluelyopen
//
//  Checks and helps request the macOS permissions Cue needs: Screen Recording
//  (meeting audio + screen OCR/screenshot), Microphone (your own voice during
//  Listen) and Accessibility (global hotkeys). Everything stays local; these
//  just gate OS capabilities.
//

import AppKit
import AVFoundation
import CoreGraphics
import ApplicationServices

final class PermissionsManager {
    /// Screen Recording — required for system-audio capture and screen reading.
    var hasScreenRecording: Bool { CGPreflightScreenCaptureAccess() }

    /// Accessibility — required for global hotkeys.
    var hasAccessibility: Bool { AXIsProcessTrusted() }

    /// Microphone — lets Listen transcribe the user's own voice.
    var hasMicrophone: Bool { AVCaptureDevice.authorizationStatus(for: .audio) == .authorized }

    /// Prompt for Screen Recording (shows the system dialog on first call).
    func requestScreenRecording() {
        CGRequestScreenCaptureAccess()
    }

    /// Prompt for Accessibility (shows the system dialog).
    func requestAccessibility() {
        let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(opts)
    }

    /// Prompt for the microphone. macOS only shows its dialog the first time;
    /// after a refusal the user has to flip the switch in System Settings.
    func requestMicrophone() {
        if AVCaptureDevice.authorizationStatus(for: .audio) == .notDetermined {
            AVCaptureDevice.requestAccess(for: .audio) { _ in }
        } else {
            openMicrophoneSettings()
        }
    }

    func openScreenRecordingSettings() {
        open("x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")
    }

    func openAccessibilitySettings() {
        open("x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")
    }

    func openMicrophoneSettings() {
        open("x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone")
    }

    private func open(_ urlString: String) {
        if let url = URL(string: urlString) { NSWorkspace.shared.open(url) }
    }
}
