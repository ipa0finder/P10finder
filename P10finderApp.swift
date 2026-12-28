@main
struct P10finderApp: App {
    @StateObject private var api = DealAPI()

    var body: some Scene {
        WindowGroup {
            TabView {
                FeedView()
                    .tabItem { Label("Finds", systemImage: "flame.fill") }

                WatchlistView()
                    .tabItem { Label("Watchlist", systemImage: "binoculars.fill") }

                SettingsView()
                    .tabItem { Label("Server", systemImage: "server.rack") }
            }
            .environmentObject(api)
        }
    }
}
