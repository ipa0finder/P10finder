import SwiftUI

// MARK: - Models

struct DealItem: Codable, Identifiable {
    let id: String
    let platform: String
    let query: String
    let title: String
    let price: Double
    let currency: String
    let url: String
    let imageUrl: String?
    let size: String?
    let condition: String?
    let dealScore: Double
    let discountPct: Double
    let createdAt: String

    enum CodingKeys: String, CodingKey {
        case id, platform, query, title, price, currency, url, size, condition
        case imageUrl = "image_url"
        case dealScore = "deal_score"
        case discountPct = "discount_pct"
        case createdAt = "created_at"
    }
}

struct DealsResponse: Codable {
    let deals: [DealItem]
}

struct WatchItem: Codable, Identifiable {
    var id: String { "\(query)-\(maxPrice ?? -1)-\(minScore)" }
    let query: String
    let maxPrice: Double?
    let minScore: Double

    enum CodingKeys: String, CodingKey {
        case query
        case maxPrice = "max_price"
        case minScore = "min_score"
    }
}

struct WatchlistResponse: Codable {
    let watchlist: [WatchItem]
}

// MARK: - API Client

@MainActor
final class DealAPI: ObservableObject {
    @Published var baseURL: String = UserDefaults.standard.string(forKey: "backend_url") ?? "https://your-backend.example.com" {
        didSet { UserDefaults.standard.set(baseURL, forKey: "backend_url") }
    }

    @Published var deals: [DealItem] = []
    @Published var watchlist: [WatchItem] = []
    @Published var isLoading = false
    @Published var isScanning = false
    @Published var errorMessage: String?

    private var cleanBaseURL: URL? {
        URL(string: baseURL.trimmingCharacters(in: .whitespacesAndNewlines).trimmingCharacters(in: CharacterSet(charactersIn: "/")))
    }

    func fetchDeals(platform: String?, minScore: Double) async {
        guard let base = cleanBaseURL else {
            errorMessage = "Invalid backend URL"
            return
        }
        var components = URLComponents(url: base.appendingPathComponent("deals"), resolvingAgainstBaseURL: false)
        var items = [
            URLQueryItem(name: "min_score", value: String(format: "%.0f", minScore)),
            URLQueryItem(name: "limit", value: "75")
        ]
        if let platform, platform != "All" {
            items.append(URLQueryItem(name: "platform", value: platform))
        }
        components?.queryItems = items

        guard let url = components?.url else { return }
        isLoading = true
        defer { isLoading = false }

        do {
            let (data, _) = try await URLSession.shared.data(from: url)
            let decoded = try JSONDecoder().decode(DealsResponse.self, from: data)
            deals = decoded.deals
            errorMessage = nil
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func fetchWatchlist() async {
        guard let base = cleanBaseURL else { return }
        do {
            let (data, _) = try await URLSession.shared.data(from: base.appendingPathComponent("watchlist"))
            let decoded = try JSONDecoder().decode(WatchlistResponse.self, from: data)
            watchlist = decoded.watchlist
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func addWatchItem(query: String, maxPrice: Double?, minScore: Double) async {
        guard let base = cleanBaseURL else { return }
        var req = URLRequest(url: base.appendingPathComponent("watchlist"))
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")

        let payload = WatchItem(query: query, maxPrice: maxPrice, minScore: minScore)
        req.httpBody = try? JSONEncoder().encode(payload)

        do {
            let (data, _) = try await URLSession.shared.data(for: req)
            let decoded = try JSONDecoder().decode(WatchlistResponse.self, from: data)
            watchlist = decoded.watchlist
            errorMessage = nil
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func removeWatchItem(at index: Int) async {
        guard let base = cleanBaseURL else { return }
        var req = URLRequest(url: base.appendingPathComponent("watchlist/\(index)"))
        req.httpMethod = "DELETE"

        do {
            let _ = try await URLSession.shared.data(for: req)
            await fetchWatchlist()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func triggerScan(platform: String?, minScore: Double) async {
        guard let base = cleanBaseURL else { return }
        var req = URLRequest(url: base.appendingPathComponent("scan-now"))
        req.httpMethod = "POST"
        isScanning = true
        defer { isScanning = false }

        do {
            let _ = try await URLSession.shared.data(for: req)
            await fetchDeals(platform: platform, minScore: minScore)
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}

// MARK: - Root Tab View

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

// MARK: - Deals Feed

struct FeedView: View {
    @EnvironmentObject private var api: DealAPI
    @Environment(\.openURL) private var openURL

    private let platforms = ["All", "eBay", "Depop", "Vinted", "Grailed", "Mercari", "Poshmark"]
    @State private var selectedPlatform = "All"
    @State private var minScore: Double = 60

    var body: some View {
        NavigationStack {
            VStack(spacing: 8) {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(platforms, id: \.self) { platform in
                            Button {
                                selectedPlatform = platform
                                Task { await api.fetchDeals(platform: selectedPlatform, minScore: minScore) }
                            } label: {
                                Text(platform)
                                    .font(.subheadline.weight(.medium))
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 6)
                                    .background(selectedPlatform == platform ? Color.accentColor : Color(.secondarySystemBackground))
                                    .foregroundStyle(selectedPlatform == platform ? .white : .primary)
                                    .clipShape(Capsule())
                            }
                        }
                    }
                    .padding(.horizontal)
                }

                HStack {
                    Text("Min Score: \(Int(minScore))")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                    Slider(value: $minScore, in: 0...95, step: 5) { _ in
                        Task { await api.fetchDeals(platform: selectedPlatform, minScore: minScore) }
                    }
                }
                .padding(.horizontal)

                if let error = api.errorMessage {
                    Text(error)
                        .font(.caption)
                        .foregroundStyle(.red)
                        .padding(.horizontal)
                }

                List(api.deals) { deal in
                    DealRow(deal: deal)
                        .contentShape(Rectangle())
                        .onTapGesture {
                            if let url = URL(string: deal.url) {
                                openURL(url)
                            }
                        }
                }
                .listStyle(.plain)
                .refreshable {
                    await api.fetchDeals(platform: selectedPlatform, minScore: minScore)
                }
            }
            .navigationTitle("P10finder")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        Task { await api.triggerScan(platform: selectedPlatform, minScore: minScore) }
                    } label: {
                        if api.isScanning {
                            ProgressView()
                        } else {
                            Image(systemName: "arrow.clockwise.circle.fill")
                        }
                    }
                    .disabled(api.isScanning)
                }
            }
            .task {
                await api.fetchDeals(platform: selectedPlatform, minScore: minScore)
            }
        }
    }
}

struct DealRow: View {
    let deal: DealItem

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            AsyncImage(url: URL(string: deal.imageUrl ?? "")) { phase in
                switch phase {
                case .success(let image):
                    image.resizable().scaledToFill()
                default:
                    Color(.tertiarySystemBackground)
                        .overlay(Image(systemName: "photo").foregroundStyle(.secondary))
                }
            }
            .frame(width: 76, height: 76)
            .clipShape(RoundedRectangle(cornerRadius: 10))

            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text(deal.platform)
                        .font(.caption.bold())
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(Color(.secondarySystemBackground))
                        .clipShape(Capsule())

                    Text("Score \(Int(deal.dealScore))")
                        .font(.caption.bold().monospacedDigit())
                        .foregroundStyle(deal.dealScore >= 80 ? .green : .orange)

                    Spacer()

                    Text("$\(deal.price, specifier: "%.0f")")
                        .font(.headline.monospacedDigit())
                }

                Text(deal.title)
                    .font(.subheadline.weight(.medium))
                    .lineLimit(2)

                HStack(spacing: 8) {
                    if deal.discountPct > 0 {
                        Text("\(deal.discountPct, specifier: "%.0f")% below avg")
                            .font(.caption)
                            .foregroundStyle(.green)
                    }
                    if let size = deal.size, !size.isEmpty {
                        Text("Size \(size)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    if let condition = deal.condition, !condition.isEmpty {
                        Text(condition)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
            }
        }
        .padding(.vertical, 4)
    }
}

// MARK: - Watchlist

struct WatchlistView: View {
    @EnvironmentObject private var api: DealAPI
    @State private var query = ""
    @State private var maxPriceText = ""
    @State private var minScore: Double = 65

    var body: some View {
        NavigationStack {
            Form {
                Section("Add Query") {
                    TextField("e.g. carhartt detroit jacket", text: $query)
                    TextField("Max price (optional)", text: $maxPriceText)
                        .keyboardType(.decimalPad)
                    Stepper("Min Score: \(Int(minScore))", value: $minScore, in: 0...95, step: 5)
                    Button("Add to Watchlist") {
                        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !trimmed.isEmpty else { return }
                        let maxP = Double(maxPriceText)
                        Task {
                            await api.addWatchItem(query: trimmed, maxPrice: maxP, minScore: minScore)
                            query = ""
                            maxPriceText = ""
                        }
                    }
                }

                Section("Active Searches") {
                    ForEach(Array(api.watchlist.enumerated()), id: \.offset) { _, item in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(item.query).font(.headline)
                            HStack {
                                if let maxP = item.maxPrice {
                                    Text("Max $\(maxP, specifier: "%.0f")")
                                }
                                Text("Min score \(Int(item.minScore))")
                            }
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        }
                    }
                    .onDelete { offsets in
                        Task {
                            for idx in offsets.sorted(by: >) {
                                await api.removeWatchItem(at: idx)
                            }
                        }
                    }
                }
            }
            .navigationTitle("Watchlist")
            .task {
                await api.fetchWatchlist()
            }
        }
    }
}

// MARK: - Server Settings

struct SettingsView: View {
    @EnvironmentObject private var api: DealAPI

    var body: some View {
        NavigationStack {
            Form {
                Section("FastAPI Backend URL") {
                    TextField("https://...", text: $api.baseURL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                }
                Section("Notes") {
                    Text("Make sure your backend is reachable over HTTPS (or allow HTTP in App Transport Security for local testing).")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
            .navigationTitle("Server")
        }
    }
}
