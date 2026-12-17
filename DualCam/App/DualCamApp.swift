import SwiftUI

@main
struct DualCamApp: App {
    var body: some Scene {
        WindowGroup {
            RootView()
                .preferredColorScheme(.dark)
                .statusBarHidden(true)
                .persistentSystemOverlays(.hidden)
        }
    }
}

struct RootView: View {
    @StateObject private var model = CameraModel()
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        Group {
            switch model.access {
            case .denied:
                AccessView(text: "DualCam needs the camera to record. Turn on Camera access in Settings.")
            case .failed:
                AccessView(text: "The camera couldn't be started on this device.")
            default:
                CameraView(model: model)
            }
        }
        .onAppear { model.setup() }
        .onChange(of: scenePhase) { _, phase in
            switch phase {
            case .active: model.becameActive()
            case .background: model.wentToBackground()
            default: break
            }
        }
    }
}

struct AccessView: View {
    var text: String

    var body: some View {
        VStack(spacing: 18) {
            Image(systemName: "video.slash.fill").font(.system(size: 44)).foregroundStyle(.secondary)
            Text(text).multilineTextAlignment(.center).padding(.horizontal, 40)
            Button("Open Settings") {
                if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
            }
            .buttonStyle(.borderedProminent)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.black)
    }
}
