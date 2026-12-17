import DualCore
import SwiftUI

/// Pro camera controls: exposure compensation, shutter speed, ISO, white
/// balance, manual focus, aperture info and separate AE / AF locks. A row of
/// chips shows the current values (auto values come from the camera live);
/// tapping one opens its control underneath.
struct ProControlsBar: View {
    @ObservedObject var model: CameraModel

    private var caps: ManualCaps { model.info?.manual ?? ManualCaps() }

    var body: some View {
        VStack(spacing: 8) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    chip(.ev, "EV", String(format: "%+.1f", model.exposureBias),
                         manual: model.exposureBias != 0, enabled: !model.exposureIsManual)
                    chip(.shutter, "SHUTTER", shutterText, manual: model.manualShutter != nil, enabled: caps.exposure)
                    chip(.iso, "ISO", isoText, manual: model.manualISO != nil, enabled: caps.exposure)
                    chip(.wb, "WB", wbText, manual: model.manualKelvin != nil, enabled: caps.whiteBalance)
                    chip(.focus, "FOCUS", focusText, manual: model.manualFocus != nil, enabled: caps.focus)
                    chip(.aperture, "APERTURE", String(format: "ƒ%.2g", model.live?.aperture ?? caps.aperture),
                         manual: false, enabled: true)
                    lockChip("AE-L", on: model.aeLocked, enabled: !model.exposureIsManual) { model.toggleAELock() }
                    lockChip("AF-L", on: model.afLocked, enabled: true) { model.toggleAFLock() }
                }
                .padding(.horizontal, 12)
            }
            if let panel = model.proPanel {
                panelView(panel)
                    .padding(.horizontal, 16)
                    .transition(.opacity)
            }
        }
        .padding(.vertical, 8)
        .background(Color.black.opacity(0.55))
    }

    // MARK: Values

    private var shutterText: String {
        let s = model.manualShutter ?? model.live?.shutter ?? 0
        return ShutterSpeeds.label(seconds: s)
    }

    private var isoText: String {
        "\(Int((model.manualISO ?? model.live?.iso ?? 0).rounded()))"
    }

    private var wbText: String {
        if let k = model.manualKelvin { return "\(Int(k))K" }
        if let k = model.live?.kelvin { return "A \(Int((k / 100).rounded()) * 100)K" }
        return "AUTO"
    }

    private var focusText: String {
        if let f = model.manualFocus { return String(format: "MF %.2f", f) }
        return model.afLocked ? "AF-L" : "AF"
    }

    // MARK: Chips

    private func chip(_ control: CameraModel.ProControl, _ title: String, _ value: String,
                      manual: Bool, enabled: Bool) -> some View {
        let selected = model.proPanel == control
        return Button {
            withAnimation(.easeOut(duration: 0.15)) { model.proPanel = selected ? nil : control }
        } label: {
            VStack(spacing: 2) {
                Text(title).font(.system(size: 8, weight: .bold)).foregroundStyle(.white.opacity(0.6))
                Text(value).font(.system(size: 12, weight: .semibold).monospacedDigit())
                    .foregroundStyle(manual ? Color.yellow : Color.white)
            }
            .frame(minWidth: 54)
            .padding(.vertical, 5).padding(.horizontal, 6)
            .background(Color.white.opacity(selected ? 0.22 : 0.1), in: RoundedRectangle(cornerRadius: 8))
            .overlay(RoundedRectangle(cornerRadius: 8).stroke(selected ? Color.yellow : .clear, lineWidth: 1))
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .opacity(enabled ? 1 : 0.35)
    }

    private func lockChip(_ title: String, on: Bool, enabled: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 12, weight: .bold))
                .foregroundStyle(on ? Color.black : Color.white)
                .frame(minWidth: 46, minHeight: 34)
                .background(on ? Color.yellow : Color.white.opacity(0.1), in: RoundedRectangle(cornerRadius: 8))
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .opacity(enabled ? 1 : 0.35)
    }

    // MARK: Panels

    @ViewBuilder
    private func panelView(_ control: CameraModel.ProControl) -> some View {
        switch control {
        case .ev:
            let range = model.info?.exposureBiasRange ?? -2...2
            row(value: String(format: "%+.1f EV", model.exposureBias), autoTitle: "0",
                auto: model.exposureBias == 0 ? nil : { model.setExposure(0) }) {
                Slider(value: Binding(get: { Double(model.exposureBias) },
                                      set: { model.setExposure(Float(($0 * 10).rounded() / 10)) }),
                       in: Double(max(range.lowerBound, -3))...Double(min(range.upperBound, 3)))
            }
        case .shutter:
            let choices = model.shutterChoices
            if choices.count > 1 {
                row(value: shutterText, autoTitle: "AUTO",
                    auto: model.manualShutter == nil ? nil : { model.autoExposure() }) {
                    Slider(value: Binding(get: { Double(Self.nearest(model.manualShutter ?? model.live?.shutter ?? choices[0], in: choices)) },
                                          set: { i in
                                              let pick = choices[min(max(Int(i.rounded()), 0), choices.count - 1)]
                                              if pick != model.manualShutter { model.setShutter(pick) }
                                          }),
                           in: 0...Double(choices.count - 1), step: 1)
                }
            }
        case .iso:
            let lo = log(Double(max(caps.minISO, 1))), hi = log(Double(max(caps.maxISO, caps.minISO + 1)))
            row(value: "ISO \(isoText)", autoTitle: "AUTO",
                auto: model.manualISO == nil ? nil : { model.autoExposure() }) {
                Slider(value: Binding(get: { log(Double(max(model.manualISO ?? model.live?.iso ?? caps.minISO, 1))) },
                                      set: { model.setISO(Float(exp($0).rounded())) }),
                       in: lo...hi)
            }
        case .wb:
            VStack(spacing: 8) {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(WhiteBalancePreset.allCases, id: \.self) { p in
                            Button(p.label) { model.setWhiteBalance(preset: p) }
                                .font(.system(size: 12, weight: .semibold))
                                .padding(.horizontal, 10).padding(.vertical, 6)
                                .foregroundStyle(model.wbPreset == p && (p != .auto || model.manualKelvin == nil) ? Color.black : Color.white)
                                .background(model.wbPreset == p && (p != .auto || model.manualKelvin == nil) ? Color.yellow : Color.white.opacity(0.12),
                                            in: Capsule())
                                .buttonStyle(.plain)
                        }
                    }
                }
                row(value: "\(Int(model.manualKelvin ?? model.live?.kelvin ?? 5500))K", autoTitle: nil, auto: nil) {
                    Slider(value: Binding(get: { Double(model.manualKelvin ?? model.live?.kelvin ?? 5500) },
                                          set: { model.setKelvin(Float(($0 / 50).rounded() * 50)) }),
                           in: 2500...8000)
                        .tint(LinearGradient(colors: [.blue, .white, .orange], startPoint: .leading, endPoint: .trailing))
                }
                row(value: String(format: "Tint %+d", Int(model.tint)), autoTitle: nil, auto: nil) {
                    Slider(value: Binding(get: { Double(model.tint) }, set: { model.setTint(Float($0.rounded())) }),
                           in: -50...50)
                        .tint(.green)
                }
            }
        case .focus:
            row(value: focusText, autoTitle: "AF", auto: model.manualFocus == nil && !model.afLocked ? nil : { model.autoFocus() }) {
                HStack(spacing: 8) {
                    Image(systemName: "camera.macro").foregroundStyle(.white.opacity(0.7))
                    Slider(value: Binding(get: { Double(model.manualFocus ?? model.live?.lensPosition ?? 0.5) },
                                          set: { model.setFocus(Float($0)) }),
                           in: 0...1)
                    Image(systemName: "mountain.2").foregroundStyle(.white.opacity(0.7))
                }
            }
        case .aperture:
            Text("iPhone lenses have a fixed aperture (ƒ\(String(format: "%.2g", model.live?.aperture ?? caps.aperture)) on the lens in use), so it can't be changed. Control brightness with shutter speed and ISO, or EV in auto. For a shallower look, use the 2× or 5× lens and get closer.")
                .font(.caption)
                .foregroundStyle(.white.opacity(0.85))
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func row<Content: View>(value: String, autoTitle: String?, auto: (() -> Void)?,
                                    @ViewBuilder content: () -> Content) -> some View {
        HStack(spacing: 10) {
            Text(value)
                .font(.system(size: 12, weight: .semibold).monospacedDigit())
                .foregroundStyle(.white)
                .frame(width: 74, alignment: .leading)
            content().tint(.yellow)
            if let autoTitle {
                Button(autoTitle) { auto?() }
                    .font(.system(size: 11, weight: .bold))
                    .padding(.horizontal, 8).padding(.vertical, 5)
                    .foregroundStyle(auto == nil ? Color.black : Color.white)
                    .background(auto == nil ? Color.yellow : Color.white.opacity(0.15), in: Capsule())
                    .buttonStyle(.plain)
                    .disabled(auto == nil)
            }
        }
    }

    static func nearest(_ value: Double, in choices: [Double]) -> Int {
        choices.indices.min { abs(log(choices[$0]) - log(value)) < abs(log(choices[$1]) - log(value)) } ?? 0
    }
}
