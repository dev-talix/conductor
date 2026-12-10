import SwiftUI
import AVFoundation

struct CameraSettingsView: View {
    @ObservedObject var preferences: Preferences
    @State private var devices = CameraCapture.availableDevices()

    var body: some View {
        Form {
            Section("Camera") {
                CameraPicker("Use", preferences: preferences, devices: devices)
                Caption(summary)
                Picker("Resolution", selection: $preferences.settings.cameraResolution) {
                    ForEach(Settings.CameraResolution.allCases) { Text($0.title).tag($0) }
                }
                Caption("Standard 640×480 preserves a taller 4:3 vertical view on most webcams so a low wrist stays in frame. HD 1280×720 gives sharper fingertips when sitting further back.")
                Toggle("Prefer 60 fps when supported", isOn: $preferences.settings.preferHighFrameRate)
                Caption("Opt-in: lowers pointer and pinch latency on webcams and Continuity Cameras that support 60 fps, using more CPU. Auto-exposure can still slow down in dim rooms.")
            }
            Section("Hand tracking") {
                Toggle("Smooth hand joints before gesture recognition", isOn: $preferences.settings.preRecognitionSmoothing)
                Caption("Reduces single-frame finger jitter, carries briefly occluded fingertips for two frames, and stabilizes the knuckle pointer during pinches.")
                Toggle("Dynamic hand crop (ROI)", isOn: $preferences.settings.dynamicROICrop)
                Caption("Focuses Vision around your tracked hand with periodic full-frame scans for a second hand. Most helpful at HD 720p.")
            }
            Section("Power") {
                Toggle("Save power when no hand is around", isOn: $preferences.settings.powerSaving)
                Caption("After a minute without a hand in view, Conductor lowers capture frame rate when supported and checks for a hand only a few times a second. It goes back to full speed as soon as your hand appears.")
            }
            Section("Picture quality") {
                Caption("If the picture is too dark or Conductor keeps losing track of your hand, the preview and the menu say so. Light from in front of you works best; a bright window behind you makes your hand a silhouette.")
            }
        }
        .formStyle(.grouped)
        .onReceive(NotificationCenter.default.publisher(for: AVCaptureDevice.wasConnectedNotification)) { _ in
            devices = CameraCapture.availableDevices()
        }
        .onReceive(NotificationCenter.default.publisher(for: AVCaptureDevice.wasDisconnectedNotification)) { _ in
            devices = CameraCapture.availableDevices()
        }
    }

    private var summary: String {
        let current = CameraCapture.preferredDevice(id: preferences.settings.cameraDeviceID)?.localizedName ?? "no camera found"
        if preferences.settings.cameraDeviceID != nil, !devices.contains(where: { $0.uniqueID == preferences.settings.cameraDeviceID }) {
            return "The chosen camera isn't connected, so Conductor is using \(current)."
        }
        return preferences.settings.cameraDeviceID == nil ? "Automatic picks \(current)." : "Using \(current)."
    }
}

/// Automatic or one of the connected cameras. The caller owns the device list so it can refresh
/// it when cameras come and go.
struct CameraPicker: View {
    let title: String
    @ObservedObject var preferences: Preferences
    let devices: [AVCaptureDevice]

    init(_ title: String, preferences: Preferences, devices: [AVCaptureDevice]) {
        self.title = title
        self.preferences = preferences
        self.devices = devices
    }

    var body: some View {
        Picker(title, selection: $preferences.settings.cameraDeviceID) {
            Text("Automatic").tag(String?.none)
            ForEach(devices, id: \.uniqueID) { device in
                Text(device.localizedName).tag(Optional(device.uniqueID))
            }
        }
    }
}
