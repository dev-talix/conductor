import AppKit
import SwiftUI

/// What Conductor records when diagnostics are turned on, and where it goes. Both local recording
/// and uploads are opt-in by default; logs contain numbers only and never a camera picture.
struct DataSettingsView: View {
    @ObservedObject var preferences: Preferences
    let installID: String
    /// Whether this build carries an upload server.
    let uploads: Bool
    let showLogs: () -> Void
    let uploadNow: () -> Void
    @State private var copied = false

    var body: some View {
        Form {
            Section("Diagnostics") {
                Text("Conductor can record a numerical log of hand and head landmarks while tracking runs, to help diagnose issues or improve tracking. Recording is off by default. No camera image or video ever leaves the camera.")
                    .fixedSize(horizontal: false, vertical: true)
                Toggle("Record diagnostic logs on this Mac", isOn: Binding(
                    get: { preferences.settings.recordLogs || preferences.settings.uploadLogs },
                    set: { enabled in
                        preferences.settings.recordLogs = enabled
                        if !enabled { preferences.settings.uploadLogs = false }
                    }
                ))
                Toggle("Send logs to the developer", isOn: Binding(
                    get: { preferences.settings.uploadLogs },
                    set: { enabled in
                        preferences.settings.uploadLogs = enabled
                        if enabled { preferences.settings.recordLogs = true }
                    }
                ))
                .disabled(!uploads)
                Caption(uploads
                    ? "Both options are off by default. Turning on uploads also records logs locally, sends finished logs when tracking stops and once an hour while running, and keeps local logs for a week or 1 GB."
                    : "This build has no upload server. Turn on local recording only when diagnosing tracking issues; logs stay on this Mac for a week or 1 GB.")
            }
            Section("What diagnostic logs contain") {
                VStack(alignment: .leading, spacing: 6) {
                    bullet("The 21 points found on each hand, and how sure Vision is of each one")
                    bullet("The measurements the hand signs are read from: pinch distances, raised fingers, hand size")
                    bullet("Head angles and eye positions, which tell which display you're looking at")
                    bullet("What Conductor did: where the cursor went, clicks, scrolls, mode changes")
                    bullet("Your display layout, camera and Mac models, macOS version, and these settings")
                }
                Caption("Never recorded: camera images or video, anything you type, the apps you use, your name or account, or anything that identifies you or this Mac.")
            }
            Section("Files & install ID") {
                LabeledContent("Install ID") {
                    HStack {
                        Text(installID)
                            .font(.system(.body, design: .monospaced))
                            .textSelection(.enabled)
                        Button(copied ? "Copied" : "Copy", action: copy)
                    }
                }
                Caption("A random ID made the first time Conductor ran, and the only thing a recording is filed under. Quote it when reporting a problem so the recordings from this Mac can be found.")
                HStack {
                    Button("Show Logs", action: showLogs)
                    Button("Upload Now", action: uploadNow).disabled(!uploads || !preferences.settings.uploadLogs)
                    Spacer()
                }
            }
        }
        .formStyle(.grouped)
    }

    private func bullet(_ text: String) -> some View {
        HStack(alignment: .top, spacing: 6) {
            Text("•")
            Text(text).fixedSize(horizontal: false, vertical: true)
        }
    }

    private func copy() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(installID, forType: .string)
        copied = true
    }
}
