import SwiftUI

/// A camera for an underwater housing: native automatic exposure, fast mode switching and seven LUTs.
@main
struct RWaterApp: App {
    @State private var model = AppModel()

    var body: some Scene {
        WindowGroup {
            UnderwaterView()
                .environment(model)
                .preferredColorScheme(.dark)
                .tint(Theme.accent)
        }
    }
}
