import SwiftUI

struct ContentView: View {
    var body: some View {
        TabView {
            StudioView()
                .tabItem {
                    Label("Studio", systemImage: "film.stack")
                }

            LiveMoshView()
                .tabItem {
                    Label("Live Mosh", systemImage: "camera.filters")
                }
        }
        .tint(Color(red: 1.0, green: 0.25, blue: 0.55))
    }
}

#Preview {
    ContentView()
        .preferredColorScheme(.dark)
}
