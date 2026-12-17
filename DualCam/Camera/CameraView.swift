import DualCore
import SwiftUI

/// The camera screen: the main (vertical) recording fills the background, the
/// second (horizontal) recording plays live in a small window just above the
/// record button.
struct CameraView: View {
    @ObservedObject var model: CameraModel
    @State private var showSettings = false
    @State private var showExposure = false

    var body: some View {
        GeometryReader { geo in
            let width = geo.size.width
            ZStack(alignment: .top) {
                Color.black.ignoresSafeArea()

                previewArea
                    .frame(width: width, height: width * 16 / 9)
                    .clipped()

                VStack(spacing: 0) {
                    topBar
                    if showExposure && !model.isRecording { exposureBar }
                    summaryLine
                    Spacer(minLength: 0)
                    bottomControls(width: width)
                }

                if let toast = model.toast {
                    Text(toast)
                        .font(.footnote.weight(.semibold))
                        .padding(.horizontal, 14).padding(.vertical, 8)
                        .background(.ultraThinMaterial, in: Capsule())
                        .padding(.top, 96)
                        .transition(.opacity)
                        .allowsHitTesting(false)
                }
            }
        }
        .sheet(isPresented: $showSettings) {
            SettingsSheet(model: model)
                .presentationDetents([.medium, .large])
        }
    }

    // MARK: Preview

    private var previewArea: some View {
        ZStack {
            MainPreview(view: model.mainView)
            if model.gridOn { GridOverlay().allowsHitTesting(false) }
            if let p = model.focusPoint {
                FocusBox(locked: model.aeafLocked)
                    .position(p)
                    .allowsHitTesting(false)
            }
            if model.aeafLocked {
                VStack {
                    Text("AE/AF LOCK")
                        .font(.caption2.weight(.bold))
                        .padding(.horizontal, 8).padding(.vertical, 4)
                        .background(Color.yellow, in: RoundedRectangle(cornerRadius: 4))
                        .foregroundStyle(.black)
                        .padding(.top, 104)
                    Spacer()
                }
                .allowsHitTesting(false)
            }
        }
    }

    // MARK: Top

    private var topBar: some View {
        ZStack {
            if model.isRecording || model.isStarting {
                Text(model.timeText)
                    .font(.system(size: 17, weight: .medium).monospacedDigit())
                    .padding(.horizontal, 10).padding(.vertical, 4)
                    .background(model.isRecording ? Color.red : Color.clear, in: RoundedRectangle(cornerRadius: 6))
                    .foregroundStyle(.white)
            }
            HStack(spacing: 10) {
                iconButton(model.torchOn ? "bolt.fill" : "bolt.slash.fill", tint: model.torchOn ? .yellow : .white) {
                    model.toggleTorch()
                }
                .opacity(model.info?.hasTorch == false ? 0.3 : 1)
                .disabled(model.info?.hasTorch == false)
                Spacer()
                if !(model.isRecording || model.isStarting) {
                    textButton("HDR", active: model.info?.hdr ?? model.settings.hdr, struck: !(model.info?.hdr ?? model.settings.hdr)) {
                        model.change { $0.hdr.toggle() }
                    }
                    .disabled(model.info?.hdrAvailable == false)
                    textButton(model.settings.resolution.rawValue, active: false) {
                        model.change { $0.resolution = $0.resolution == .uhd4K ? .hd1080 : .uhd4K }
                    }
                    textButton("\(model.info?.fps ?? model.settings.fps)", active: false) { model.cycleFPS() }
                    iconButton("plusminus.circle", tint: showExposure ? .yellow : .white) {
                        withAnimation { showExposure.toggle() }
                    }
                    iconButton("gearshape") { showSettings = true }
                }
            }
        }
        .padding(.horizontal, 14)
        .frame(height: 44)
        .background(LinearGradient(colors: [.black.opacity(0.55), .clear], startPoint: .top, endPoint: .bottom))
    }

    private var exposureBar: some View {
        let range = model.info?.exposureBiasRange ?? -2...2
        let lo = Double(max(range.lowerBound, -3)), hi = Double(min(range.upperBound, 3))
        return HStack(spacing: 10) {
            Image(systemName: "sun.min").foregroundStyle(.white)
            Slider(value: Binding(get: { Double(model.exposureBias) },
                                  set: { model.setExposure(Float(($0 * 10).rounded() / 10)) }),
                   in: lo...hi)
                .tint(.yellow)
            Image(systemName: "sun.max.fill").foregroundStyle(.yellow)
            Text(String(format: "%+.1f", model.exposureBias))
                .font(.caption.monospacedDigit())
                .foregroundStyle(.white)
                .frame(width: 36)
        }
        .padding(.horizontal, 16).padding(.vertical, 6)
        .background(.black.opacity(0.45))
    }

    /// e.g. "Vertical 4K · Horizontal 1080p · HDR · Cinematic".
    private var summaryLine: some View {
        Group {
            if let s = model.recordingSummary, let info = model.info, !model.isRecording {
                Text("Vertical \(s.vertical) · Horizontal \(s.horizontal) · \(info.hdr ? "HDR" : "SDR") · \(info.stabilization)")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.white.opacity(0.85))
                    .padding(.horizontal, 10).padding(.vertical, 4)
                    .background(.black.opacity(0.35), in: Capsule())
                    .padding(.top, 6)
            }
        }
    }

    // MARK: Bottom

    private func bottomControls(width: CGFloat) -> some View {
        let windowWidth = min(width * 0.5, 240)
        return VStack(spacing: 12) {
            zoomPresets
            secondWindow(width: windowWidth)
            HStack {
                thumbnailButton
                Spacer()
                recordButton
                Spacer()
                iconButton("arrow.triangle.2.circlepath", size: 22) { model.flipCamera() }
                    .frame(width: 52, height: 52)
                    .background(Color.white.opacity(0.14), in: Circle())
                    .opacity(model.isRecording || model.isStarting ? 0.3 : 1)
                    .disabled(model.isRecording || model.isStarting)
            }
            .padding(.horizontal, 30)
        }
        .padding(.top, 24)
        .padding(.bottom, 10)
        .background(LinearGradient(colors: [.clear, .black.opacity(0.65)], startPoint: .top, endPoint: .bottom))
    }

    private func secondWindow(width: CGFloat) -> some View {
        let recording = model.isRecording
        return SecondPreview(view: model.secondView)
            .frame(width: width, height: width * 9 / 16)
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .stroke(recording ? Color.red : Color.white.opacity(0.8), lineWidth: recording ? 2.5 : 1.5)
            )
            .overlay(alignment: .topLeading) {
                Text(model.hold.isLandscape ? "VERTICAL" : "HORIZONTAL")
                    .font(.system(size: 9, weight: .bold))
                    .padding(.horizontal, 5).padding(.vertical, 2)
                    .background(.black.opacity(0.55), in: RoundedRectangle(cornerRadius: 3))
                    .foregroundStyle(.white)
                    .padding(6)
            }
            .shadow(color: .black.opacity(0.5), radius: 8, y: 2)
    }

    private var zoomPresets: some View {
        let presets = model.info?.zoomPresets ?? []
        let current = model.zoomDisplay
        let mult = model.info?.zoomMultiplier ?? 1
        let active = presets.last { $0.display <= current + 0.05 }
        return HStack(spacing: 8) {
            ForEach(presets, id: \.self) { p in
                let isActive = p == active
                Button { model.selectPreset(p) } label: {
                    Text(isActive ? Self.zoomText(current) + "×" : Self.zoomText(p.display))
                        .font(.system(size: isActive ? 12 : 11, weight: .bold))
                        .foregroundStyle(isActive ? Color.yellow : Color.white)
                        .frame(width: isActive ? 38 : 30, height: isActive ? 38 : 30)
                        .background(Color.black.opacity(0.5), in: Circle())
                }
                .buttonStyle(.plain)
                .rotationEffect(.degrees(model.hold.iconRotation))
            }
        }
        .padding(4)
        .background(Color.black.opacity(0.25), in: Capsule())
        .opacity(presets.count > 1 || mult != 1 ? 1 : 0)
        .animation(.easeOut(duration: 0.15), value: active)
    }

    static func zoomText(_ z: CGFloat) -> String {
        if z < 1 { return String(format: ".%d", Int((z * 10).rounded())) }
        if abs(z - z.rounded()) < 0.05 { return "\(Int(z.rounded()))" }
        return String(format: "%.1f", z)
    }

    private var recordButton: some View {
        Button { model.toggleRecording() } label: {
            ZStack {
                Circle().stroke(Color.white, lineWidth: 4).frame(width: 76, height: 76)
                RoundedRectangle(cornerRadius: model.isRecording ? 7 : 31, style: .continuous)
                    .fill(Color.red)
                    .frame(width: model.isRecording ? 32 : 62, height: model.isRecording ? 32 : 62)
                    .animation(.spring(response: 0.3, dampingFraction: 0.8), value: model.isRecording)
                if model.isStarting { ProgressView().tint(.white) }
            }
        }
        .buttonStyle(.plain)
        .accessibilityLabel(model.isRecording ? "Stop recording" : "Record")
    }

    private var thumbnailButton: some View {
        Button { model.openPhotos() } label: {
            ZStack {
                RoundedRectangle(cornerRadius: 8).fill(Color.white.opacity(0.14))
                if let img = model.lastThumbnail {
                    Image(uiImage: img).resizable().scaledToFill()
                }
                if model.saving { ProgressView().tint(.white) }
            }
            .frame(width: 52, height: 52)
            .clipShape(RoundedRectangle(cornerRadius: 8))
            .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.white.opacity(0.6), lineWidth: 1))
        }
        .buttonStyle(.plain)
        .rotationEffect(.degrees(model.hold.iconRotation))
    }

    // MARK: Small parts

    private func iconButton(_ name: String, size: CGFloat = 18, tint: Color = .white, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: name)
                .font(.system(size: size, weight: .semibold))
                .foregroundStyle(tint)
                .frame(width: 34, height: 34)
        }
        .buttonStyle(.plain)
        .rotationEffect(.degrees(model.hold.iconRotation))
    }

    private func textButton(_ title: String, active: Bool, struck: Bool = false, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 13, weight: .bold))
                .strikethrough(struck)
                .foregroundStyle(active ? Color.yellow : Color.white)
                .padding(.horizontal, 6)
                .frame(minWidth: 34, minHeight: 30)
        }
        .buttonStyle(.plain)
        .rotationEffect(.degrees(model.hold.iconRotation))
    }
}

/// Rule-of-thirds grid.
struct GridOverlay: View {
    var body: some View {
        GeometryReader { g in
            Path { p in
                for i in 1...2 {
                    let x = g.size.width * CGFloat(i) / 3, y = g.size.height * CGFloat(i) / 3
                    p.move(to: CGPoint(x: x, y: 0)); p.addLine(to: CGPoint(x: x, y: g.size.height))
                    p.move(to: CGPoint(x: 0, y: y)); p.addLine(to: CGPoint(x: g.size.width, y: y))
                }
            }
            .stroke(Color.white.opacity(0.35), lineWidth: 0.7)
        }
    }
}

/// Yellow focus square, like the Camera app's.
struct FocusBox: View {
    var locked: Bool
    @State private var appeared = false

    var body: some View {
        RoundedRectangle(cornerRadius: 2)
            .stroke(Color.yellow, lineWidth: 1.5)
            .frame(width: 76, height: 76)
            .scaleEffect(appeared ? 1 : 1.35)
            .onAppear { withAnimation(.easeOut(duration: 0.25)) { appeared = true } }
            .overlay(alignment: .top) {
                if locked {
                    Image(systemName: "lock.fill").font(.system(size: 10)).foregroundStyle(.yellow).offset(y: -14)
                }
            }
    }
}
