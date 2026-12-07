import SwiftUI

@main
struct ZeroSharpCameraApp: App {
    @StateObject private var model = CameraViewModel()

    var body: some Scene {
        WindowGroup {
            RootView(model: model)
        }
    }
}

struct RootView: View {
    @ObservedObject var model: CameraViewModel
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        CameraScreen(model: model, settings: model.settings)
            .preferredColorScheme(.dark)
            .statusBarHidden(true)
            .persistentSystemOverlays(.hidden)
            .onChange(of: scenePhase) { _, phase in
                model.scenePhaseChanged(phase)
            }
    }
}
