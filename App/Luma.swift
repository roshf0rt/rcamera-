import SwiftUI
@main struct LumaApp: App {
    var body: some Scene {
        WindowGroup { ContentView().preferredColorScheme(.dark).tint(.orange) }
    }
}
struct ContentView: View {var body: some View { Text("Luma") }}
