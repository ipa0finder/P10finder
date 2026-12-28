import SwiftUI

// MARK: - Models

struct ClientWatchItem: Codable, Identifiable, Equatable {
    let id: UUID
    var query: String
    var maxPrice: Double?
    var minScore: Double
    var platforms: [String]

    init(
        id: UUID = UUID(),
        query: String,
        maxPrice: Double? = nil,
        minScore: Double = 65,
        platforms: [String] = Marketplace.allCases.map(\.rawValue)
    ) {
        self.id = id
        self.query = query
        self.maxPrice = maxPrice
        self.minScore = minScore
        self.platforms = platforms
    }
}

struct SavedFind: Codable, Identifiable, Equatable {
    let id: UUID
    let platform: String
    let query: String
    let title: String
    let price: Double?
    let url: String
    let savedAt: Date
}

enum Marketplace: String, CaseIterable, Identifiable {
    case ebay = "eBay"
    case depop = "Depop"
    case vinted = "Vinted"
    case grailed = "Grailed"
    case mercari = "Mercari"
    case poshmark = "Poshmark"

    var id: String { rawValue }

    func searchURL(query: String, maxPrice: Double?) -> URL? {
        let encoded = query.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? ""
        switch self {
        case .ebay:
            var s = "https://www.ebay.com/sch/i.html?_nkw=\(encoded)&_sop=10"
            if let maxPrice { s += "&_udhi=\(Int(maxPrice))" }
            return URL(string: s)
        case .depop:
            var s = "https://www.depop.com/search/?q=\(encoded)"
            if let maxPrice { s += "&priceMax=\(Int(maxPrice))" }
            return URL(string: s)
        case .vinted:
            var s = "https://www.vinted.com/catalog?search_text=\(encoded)&order=newest_first"
            if let maxPrice { s += "&price_to=\(Int(maxPrice))" }
            return URL(string: s)
        case .grailed:
            return URL(string: "https://www.grailed.com/shop?query=\(encoded)")
        case .mercari:
            return URL(string: "https://www.mercari.com/search/?keyword=\(encoded)")
        case .poshmark:
            return URL(string: "https://poshmark.com/search?query=\(encoded)")
        }
    }
}

// MARK: - Local Store

@MainActor
final class ClientStore: ObservableObject {
    private let watchlistKey = "p10finder_client_watchlist_v1"
    private let savedFindsKey = "p10finder_client_saved_finds_v1"

    @Published var watchlist: [ClientWatchItem] = [] {
        didSet { saveWatchlist() }
    }

    @Published var savedFinds: [SavedFind] = [] {
        didSet { saveFinds() }
    }

    init() {
        load()
        if watchlist.isEmpty {
            watchlist = [
                ClientWatchItem(query: "arc'teryx beta lt", maxPrice: 300, minScore: 70),
                ClientWatchItem(query: "carhartt detroit jacket", maxPrice: 140, minScore: 65),
                ClientWatchItem(query: "stussy zip hoodie", maxPrice: 90, minScore: 65)
            ]
        }
    }

    func addWatch(query: String, maxPrice: Double?, minScore: Double, platforms: [String]) {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let chosen = platforms.isEmpty ? Marketplace.allCases.map(\.rawValue) : platforms
        watchlist.insert(
            ClientWatchItem(query: trimmed, maxPrice: maxPrice, minScore: minScore, platforms: chosen),
            at: 0
        )
    }

    func deleteWatch(at offsets: IndexSet) {
        watchlist.remove(atOffsets: offsets)
    }

    func logFind(platform: String, query: String, title: String, price: Double?, url: String) {
        let trimmedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedURL = url.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedURL.isEmpty else { return }
        let item = SavedFind(
            id: UUID(),
            platform: platform,
            query: query,
            title: trimmedTitle.isEmpty ? query : trimmedTitle,
            price: price,
            url: trimmedURL,
            savedAt: Date()
        )
        savedFinds.insert(item, at: 0)
    }

    func deleteSavedFinds(at offsets: IndexSet) {
        savedFinds.remove(atOffsets: offsets)
    }

    func exportJSON() -> String {
        let payload: [String: Any] = [
            "exported_at": ISO8601DateFormatter().string(from: Date()),
            "watchlist_count": watchlist.count,
            "saved_finds_count": savedFinds.count
        ]
        guard
            let watchData = try? JSONEncoder().encode(watchlist),
            let findsData = try? JSONEncoder().encode(savedFinds),
            let watchObj = try? JSONSerialization.jsonObject(with: watchData),
            let findsObj = try? JSONSerialization.jsonObject(with: findsData)
        else { return "{}" }

        var full = payload
        full["watchlist"] = watchObj
        full["saved_finds"] = findsObj
        guard
            let out = try? JSONSerialization.data(withJSONObject: full, options: [.prettyPrinted]),
            let str = String(data: out, encoding: .utf8)
        else { return "{}" }
        return str
    }

    private func load() {
        if let data = UserDefaults.standard.data(forKey: watchlistKey),
           let decoded = try? JSONDecoder().decode([ClientWatchItem].self, from: data) {
            watchlist = decoded
        }
        if let data = UserDefaults.standard.data(forKey: savedFindsKey),
           let decoded = try? JSONDecoder().decode([SavedFind].self, from: data) {
            savedFinds = decoded
        }
    }

    private func saveWatchlist() {
        if let data = try? JSONEncoder().encode(watchlist) {
            UserDefaults.standard.set(data, forKey: watchlistKey)
        }
    }

    private func saveFinds() {
        if let data = try? JSONEncoder().encode(savedFinds) {
            UserDefaults.standard.set(data, forKey: savedFindsKey)
        }
    }
}

// MARK: - Root App

@main
struct P10finderApp: App {
    @StateObject private var store = ClientStore()

    var body: some Scene {
        WindowGroup {
            TabView {
                LauncherView()
                    .tabItem { Label("Launch", systemImage: "safari.fill") }

                SavedFindsView()
                    .tabItem { Label("Saved", systemImage: "bookmark.fill") }

                WatchlistEditorView()
                    .tabItem { Label("Watchlist", systemImage: "binoculars.fill") }
            }
            .environmentObject(store)
        }
    }
}

// MARK: - Launcher Tab

struct LauncherView: View {
    @EnvironmentObject private var store: ClientStore
    @Environment(\.openURL) private var openURL
    @State private var selectedPlatform: Marketplace = .ebay

    var body: some View {
        NavigationStack {
            VStack(spacing: 10) {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(Marketplace.allCases) { market in
                            Button {
                                selectedPlatform = market
                            } label: {
                                Text(market.rawValue)
                                    .font(.subheadline.weight(.medium))
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 6)
                                    .background(selectedPlatform == market ? Color.accentColor : Color(.secondarySystemBackground))
                                    .foregroundStyle(selectedPlatform == market ? .white : .primary)
                                    .clipShape(Capsule())
                            }
                        }
                    }
                    .padding(.horizontal)
                }

                List {
                    ForEach(store.watchlist) { item in
                        VStack(alignment: .leading, spacing: 8) {
                            HStack {
                                Text(item.query)
                                    .font(.headline)
                                Spacer()
                                if let maxPrice = item.maxPrice {
                                    Text("≤ $\(maxPrice, specifier: "%.0f")")
                                        .font(.caption.monospacedDigit())
                                        .foregroundStyle(.secondary)
                                }
                            }

                            ScrollView(.horizontal, showsIndicators: false) {
                                HStack(spacing: 8) {
                                    ForEach(Marketplace.allCases) { market in
                                        if item.platforms.contains(market.rawValue),
                                           let url = market.searchURL(query: item.query, maxPrice: item.maxPrice) {
                                            Button {
                                                openURL(url)
                                            } label: {
                                                Label(market.rawValue, systemImage: "arrow.up.right.square")
                                                    .font(.caption.weight(.semibold))
                                            }
                                            .buttonStyle(.bordered)
                                        }
                                    }
                                }
                            }
                        }
                        .padding(.vertical, 4)
                    }
                }
                .listStyle(.plain)
            }
            .navigationTitle("P10finder")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    if let first = store.watchlist.first,
                       let url = selectedPlatform.searchURL(query: first.query, maxPrice: first.maxPrice) {
                        Button {
                            openURL(url)
                        } label: {
                            Image(systemName: "bolt.fill")
                        }
                    }
                }
            }
        }
    }
}

// MARK: - Saved Finds Tab

struct SavedFindsView: View {
    @EnvironmentObject private var store: ClientStore
    @Environment(\.openURL) private var openURL

    @State private var showAddSheet = false
    @State private var platform = Marketplace.ebay.rawValue
    @State private var query = ""
    @State private var title = ""
    @State private var priceText = ""
    @State private var urlText = ""

    var body: some View {
        NavigationStack {
            List {
                if store.savedFinds.isEmpty {
                    ContentUnavailableView(
                        "No Saved Finds",
                        systemImage: "bookmark",
                        description: Text("Tap + to log a listing link and track what you spot.")
                    )
                } else {
                    ForEach(store.savedFinds) { find in
                        VStack(alignment: .leading, spacing: 4) {
                            HStack {
                                Text(find.platform)
                                    .font(.caption.bold())
                                    .padding(.horizontal, 7)
                                    .padding(.vertical, 2)
                                    .background(Color(.secondarySystemBackground))
                                    .clipShape(Capsule())
                                Text(find.query)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                Spacer()
                                if let price = find.price {
                                    Text("$\(price, specifier: "%.0f")")
                                        .font(.headline.monospacedDigit())
                                }
                            }
                            Text(find.title)
                                .font(.subheadline.weight(.medium))
                                .lineLimit(2)
                        }
                        .contentShape(Rectangle())
                        .onTapGesture {
                            if let url = URL(string: find.url) {
                                openURL(url)
                            }
                        }
                    }
                    .onDelete(perform: store.deleteSavedFinds)
                }
            }
            .navigationTitle("Saved")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        showAddSheet = true
                    } label: {
                        Image(systemName: "plus")
                    }
                }
            }
            .sheet(isPresented: $showAddSheet) {
                NavigationStack {
                    Form {
                        Picker("Platform", selection: $platform) {
                            ForEach(Marketplace.allCases) { m in
                                Text(m.rawValue).tag(m.rawValue)
                            }
                        }
                        TextField("Watch query", text: $query)
                        TextField("Item title", text: $title)
                        TextField("Price (optional)", text: $priceText)
                            .keyboardType(.decimalPad)
                        TextField("Listing URL", text: $urlText)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .keyboardType(.URL)
                    }
                    .navigationTitle("Log Find")
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("Cancel") { showAddSheet = false }
                        }
                        ToolbarItem(placement: .confirmationAction) {
                            Button("Save") {
                                store.logFind(
                                    platform: platform,
                                    query: query,
                                    title: title,
                                    price: Double(priceText),
                                    url: urlText
                                )
                                query = ""
                                title = ""
                                priceText = ""
                                urlText = ""
                                showAddSheet = false
                            }
                        }
                    }
                }
            }
        }
    }
}

// MARK: - Watchlist Tab

struct WatchlistEditorView: View {
    @EnvironmentObject private var store: ClientStore

    @State private var query = ""
    @State private var maxPriceText = ""
    @State private var minScore: Double = 65
    @State private var enabledPlatforms: Set<String> = Set(Marketplace.allCases.map(\.rawValue))
    @State private var showExportSheet = false

    var body: some View {
        NavigationStack {
            Form {
                Section("New Watch") {
                    TextField("e.g. rick owens ramones", text: $query)
                    TextField("Max price (optional)", text: $maxPriceText)
                        .keyboardType(.decimalPad)
                    Stepper("Target Score: \(Int(minScore))", value: $minScore, in: 0...95, step: 5)

                    ForEach(Marketplace.allCases) { market in
                        Toggle(market.rawValue, isOn: Binding(
                            get: { enabledPlatforms.contains(market.rawValue) },
                            set: { on in
                                if on { enabledPlatforms.insert(market.rawValue) }
                                else { enabledPlatforms.remove(market.rawValue) }
                            }
                        ))
                    }

                    Button("Add Watch") {
                        store.addWatch(
                            query: query,
                            maxPrice: Double(maxPriceText),
                            minScore: minScore,
                            platforms: Array(enabledPlatforms)
                        )
                        query = ""
                        maxPriceText = ""
                    }
                }

                Section("Active Watches") {
                    ForEach(store.watchlist) { item in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(item.query).font(.headline)
                            Text(item.platforms.joined(separator: ", "))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .onDelete(perform: store.deleteWatch)
                }

                Section("Backup") {
                    Button("Export JSON Snapshot") {
                        showExportSheet = true
                    }
                }
            }
            .navigationTitle("Watchlist")
            .sheet(isPresented: $showExportSheet) {
                NavigationStack {
                    ScrollView {
                        Text(store.exportJSON())
                            .font(.caption.monospaced())
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding()
                    }
                    .navigationTitle("JSON Backup")
                    .toolbar {
                        ToolbarItem(placement: .confirmationAction) {
                            Button("Done") { showExportSheet = false }
                        }
                    }
                }
            }
        }
    }
}
