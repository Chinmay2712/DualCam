import DualCore
import SwiftUI

struct SettingsSheet: View {
    @ObservedObject var model: CameraModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Picker("Resolution", selection: binding(\.resolution)) {
                        Text("4K").tag(MainResolution.uhd4K)
                        Text("1080p HD").tag(MainResolution.hd1080)
                    }
                    Picker("Frame rate", selection: binding(\.fps)) {
                        ForEach(model.info?.fpsOptions ?? [30], id: \.self) { Text("\($0) fps").tag($0) }
                    }
                    Toggle("HDR video (HLG)", isOn: binding(\.hdr))
                        .disabled(model.info?.hdrAvailable == false)
                    Picker("Stabilization", selection: binding(\.stabilization)) {
                        ForEach(StabilizationChoice.allCases, id: \.self) { Text($0.label).tag($0) }
                    }
                } header: {
                    Text("Recording")
                } footer: {
                    Text("Frame rates and HDR that your camera can't do with the current settings fall back automatically. Cinematic and Enhanced stabilization crop in a little more for a steadier picture.")
                }

                Section {
                    Picker("Sensor area", selection: binding(\.sensor)) {
                        Text("Standard 16:9").tag(SensorMode.standard)
                        Text("Full sensor 4:3").tag(SensorMode.fullSensor)
                    }
                    .disabled(model.info?.fullSensorAvailable == false && model.settings.sensor == .standard)
                } header: {
                    Text("Horizontal quality")
                } footer: {
                    Text("Standard records exactly what the Camera app records: vertical in full 4K, horizontal cut from the middle as 1080p. Full sensor uses the whole 4:3 sensor so the horizontal video gets a taller cut (up to 1440p). It may limit frame rate, HDR or stabilization.")
                }

                Section {
                    Picker("Format", selection: binding(\.hevc)) {
                        Text("High Efficiency (HEVC)").tag(true)
                        Text("Most Compatible (H.264)").tag(false)
                    }
                    .disabled(model.settings.hdr)
                    Toggle("Grid", isOn: $model.gridOn)
                } footer: {
                    Text(model.settings.hdr ? "HDR video is always HEVC." : "")
                }

                if let info = model.info {
                    Section("Now recording") {
                        row("Camera frame", info.formatSize.description)
                        // Buffer-space sizes: main is wide, second is tall; an
                        // upright phone turns both a quarter.
                        let m = info.plan.mainOutput, s = info.plan.secondOutput
                        if model.hold.isLandscape {
                            row("Horizontal (main)", "\(m.width)×\(m.height)")
                            row("Vertical", "\(s.width)×\(s.height)")
                        } else {
                            row("Vertical (main)", "\(m.height)×\(m.width)")
                            row("Horizontal", "\(s.height)×\(s.width)")
                        }
                        row("Colour", info.hdr ? "HDR · HLG BT.2020 · 10-bit" : "SDR · BT.709")
                        row("Stabilization", info.stabilization)
                        row("Horizontal preview", model.windowSource.rawValue)
                    }
                }
            }
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
            .disabled(model.isRecording || model.isStarting)
        }
        .preferredColorScheme(.dark)
    }

    private func binding<T: Equatable>(_ key: WritableKeyPath<CaptureSettings, T>) -> Binding<T> {
        Binding(get: { model.settings[keyPath: key] },
                set: { v in model.change { $0[keyPath: key] = v } })
    }

    private func row(_ title: String, _ value: String) -> some View {
        HStack {
            Text(title)
            Spacer()
            Text(value).foregroundStyle(.secondary).monospacedDigit()
        }
    }
}
