import SwiftUI
import WebKit

// MARK: - Models

struct SearchTicket: Codable, Identifiable, Equatable {
    let id: UUID
    var name: String
    var targetPrice: Double?
    var minCondition: ConditionTier
    var createdAt: Date

    init(
        id: UUID = UUID(),
        name: String,
        targetPrice: Double? = nil,
        minCondition: ConditionTier = .good,
        createdAt: Date = Date()
    ) {
        self.id = id
        self.name = name
        self.targetPrice = targetPrice
        self.minCondition = minCondition
        self.createdAt = createdAt
    }
}

enum ConditionTier: String, Codable, CaseIterable, Identifiable {
    case deadstock = "New / DS"
    case vnds = "Like New / VNDS"
    case good = "Good / Clean"
    case any = "Any"

    var id: String { rawValue }

    var minRank: Int {
        switch self {
        case .deadstock: return 4
        case .vnds: return 3
        case .good: return 2
        case .any: return 1
        }
    }
}

struct AgentListing: Identifiable, Codable, Equatable {
    let id: String
    let platform: String
    let ticketName: String
    let title: String
    let price: Double
    let conditionLabel: String
    let conditionRank: Int
    let qualityScore: Int
    let imageURL: String?
    let listingURL: String
}

// MARK: - Condition & Quality Scorer

enum ListingEvaluator {
    private static let junkKeywords = [
        "replacement box", "box only", "empty box", "laces only",
        "heavily worn", "beat", "beaters", "trashed", "hole", "ripped",
        "torn", "stained", "scuffed badly", "peeling", "sole separation",
        "for parts", "read description", "rep ", "reps ", "ua "
    ]

    private static let dsKeywords = [
        "brand new", "deadstock", "ds ", "bnwt", "bnib", "nwt", "nib",
        "never worn", "unworn", "new with box", "new with tags"
    ]

    private static let vndsKeywords = [
        "vnds", "like new", "worn once", "worn 1x", "worn twice",
        "9.5/10", "9/10", "mint", "near deadstock", "excellent"
    ]

    private static let goodKeywords = [
        "very good", "gently used", "lightly worn", "8.5/10", "8/10", "clean", "pre-owned"
    ]

    static func classifyCondition(title: String, rawCondition: String) -> (label: String, rank: Int, isJunk: Bool) {
        let blob = "\(title) \(rawCondition)".lowercased()

        if junkKeywords.contains(where: { blob.contains($0) }) {
            return ("Poor / Flawed", 1, true)
        }
        if dsKeywords.contains(where: { blob.contains($0) }) {
            return ("New / DS", 4, false)
        }
        if vndsKeywords.contains(where: { blob.contains($0) }) {
            return ("Like New", 3, false)
        }
        if goodKeywords.contains(where: { blob.contains($0) }) {
            return ("Good", 2, false)
        }
        return (rawCondition.isEmpty ? "Pre-Owned" : rawCondition, 2, false)
    }

    static func score(
        price: Double,
        targetPrice: Double?,
        conditionRank: Int,
        isJunk: Bool
    ) -> Int {
        if isJunk || price <= 5 { return 0 }

        var total = 0

        // Condition weight (up to 55 pts)
        switch conditionRank {
        case 4: total += 55
        case 3: total += 45
        case 2: total += 30
        default: total += 10
        }

        // Price vs target weight (up to 45 pts)
        if let target = targetPrice, target > 0 {
            if price > target * 1.15 {
                return 0 // Auto-filter way over budget
            }
            let ratio = price / target
            if ratio <= 0.70 { total += 45 }
            else if ratio <= 0.85 { total += 38 }
            else if ratio <= 1.00 { total += 30 }
            else { total += 15 }
        } else {
            total += 25
        }

        return min(100, total)
    }
}

// MARK: - On-Device Search Agent

@MainActor
final class SearchAgentStore: ObservableObject {
    private let ticketsKey = "p10finder_agent_tickets_v1"

    @Published var tickets: [SearchTicket] = [] {
        didSet { saveTickets() }
    }
    @Published var activeTicket: SearchTicket?
    @Published var results: [AgentListing] = []
    @Published var isSearching = false
    @Published var statusNote: String?

    init() {
        loadTickets()
        if tickets.isEmpty {
            tickets = [
                SearchTicket(name: "Air Force 1", targetPrice: 85, minCondition: .vnds),
                SearchTicket(name: "Carhartt Detroit Jacket", targetPrice: 140, minCondition: .good),
                SearchTicket(name: "Arc'teryx Beta LT", targetPrice: 280, minCondition: .vnds)
            ]
        }
        activeTicket = tickets.first
    }

    func createTicket(name: String, targetPrice: Double?, minCondition: ConditionTier) -> SearchTicket? {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let ticket = SearchTicket(name: trimmed, targetPrice: targetPrice, minCondition: minCondition)
        tickets.insert(ticket, at: 0)
        activeTicket = ticket
        return ticket
    }

    func deleteTickets(at offsets: IndexSet) {
        tickets.remove(atOffsets: offsets)
        if let current = activeTicket, !tickets.contains(current) {
            activeTicket = tickets.first
        }
    }

    func runAgent(for ticket: SearchTicket) async {
        activeTicket = ticket
        isSearching = true
        statusNote = "Scanning & filtering for \"\(ticket.name)\"..."
        defer { isSearching = false }

        async let ebayItems = fetchEbayListings(ticket: ticket)
        async let grailedItems = fetchWebListings(
            platform: "Grailed",
            urlString: "https://www.grailed.com/shop?query=\(encode(ticket.name))",
            ticket: ticket
        )
        async let depopItems = fetchWebListings(
            platform: "Depop",
            urlString: "https://www.depop.com/search/?q=\(encode(ticket.name))",
            ticket: ticket
        )

        let combined = await (ebayItems + grailedItems + depopItems)

        // Deduplicate & sort best condition + price score first
        var seen = Set<String>()
        let ranked = combined
            .filter { item in
                guard !seen.contains(item.listingURL) else { return false }
                seen.insert(item.listingURL)
                return item.conditionRank >= ticket.minCondition.minRank && item.qualityScore >= 55
            }
            .sorted {
                if $0.qualityScore != $1.qualityScore {
                    return $0.qualityScore > $1.qualityScore
                }
                return $0.price < $1.price
            }

        results = ranked
        if ranked.isEmpty {
            statusNote = "0 clean matches passed filters (or site blocked headless load). Try lowering condition tier or raising target price."
        } else {
            statusNote = "Showing \(ranked.count) filtered picks (junk & beaters hidden)"
        }
    }

    private func encode(_ s: String) -> String {
        s.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? ""
    }

    // Fast HTML parse for eBay search cards
    private func fetchEbayListings(ticket: SearchTicket) async -> [AgentListing] {
        var urlStr = "https://www.ebay.com/sch/i.html?_nkw=\(encode(ticket.name))&_sop=10&LH_BIN=1"
        if let maxP = ticket.targetPrice {
            urlStr += "&_udhi=\(Int(maxP * 1.15))"
        }
        guard let url = URL(string: urlStr) else { return [] }

        var req = URLRequest(url: url)
        req.setValue(
            "Mozilla/5.0 (iPhone; CPU iPhone OS 17_5 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.5 Mobile/15E148 Safari/604.1",
            forHTTPHeaderField: "User-Agent"
        )

        do {
            let (data, _) = try await URLSession.shared.data(for: req)
            guard let html = String(data: data, encoding: .utf8) else { return [] }
            return parseEbayHTML(html, ticket: ticket)
        } catch {
            return []
        }
    }

    private func parseEbayHTML(_ html: String, ticket: SearchTicket) -> [AgentListing] {
        let blocks = html.components(separatedBy: "s-item__wrapper")
        var items: [AgentListing] = []

        for block in blocks.dropFirst().prefix(30) {
            guard
                let link = extractFirst(in: block, pattern: #"href="(https://www\.ebay\.com/itm/[^"?]+)"#),
                let rawTitle = extractFirst(in: block, pattern: #"s-item__title[^>]*>(?:<span[^>]*>)?([^<]+)"#),
                let priceStr = extractFirst(in: block, pattern: #"\$([0-9]+(?:\.[0-9]{2})?)"#),
                let price = Double(priceStr)
            else { continue }

            let title = rawTitle
                .replacingOccurrences(of: "New Listing", with: "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if title.isEmpty || title.lowercased().contains("shop on ebay") { continue }

            let rawCond = extractFirst(in: block, pattern: #"SECONDARY_INFO[^>]*>([^<]+)"#) ?? ""
            let img = extractFirst(in: block, pattern: #"<img[^>]+src="(https://i\.ebayimg\.com/[^"]+)""#)

            let evaluated = ListingEvaluator.classifyCondition(title: title, rawCondition: rawCond)
            let score = ListingEvaluator.score(
                price: price,
                targetPrice: ticket.targetPrice,
                conditionRank: evaluated.rank,
                isJunk: evaluated.isJunk
            )

            items.append(AgentListing(
                id: "ebay_\(link.hashValue)",
                platform: "eBay",
                ticketName: ticket.name,
                title: title,
                price: price,
                conditionLabel: evaluated.label,
                conditionRank: evaluated.rank,
                qualityScore: score,
                imageURL: img,
                listingURL: link
            ))
        }
        return items
    }

    // Headless WKWebView DOM snapshot for JS-rendered marketplaces
    private func fetchWebListings(platform: String, urlString: String, ticket: SearchTicket) async -> [AgentListing] {
        guard let url = URL(string: urlString) else { return [] }
        let rawCards = await HeadlessExtractor.shared.scrapeCards(url: url)
        return rawCards.compactMap { card in
            guard
                let title = card["title"], !title.isEmpty,
                let href = card["href"], !href.isEmpty,
                let priceText = card["price"],
                let price = Double(priceText.replacingOccurrences(of: "[^0-9.]", with: "", options: .regularExpression)),
                price > 5
            else { return nil }

            let evaluated = ListingEvaluator.classifyCondition(title: title, rawCondition: card["meta"] ?? "")
            let score = ListingEvaluator.score(
                price: price,
                targetPrice: ticket.targetPrice,
                conditionRank: evaluated.rank,
                isJunk: evaluated.isJunk
            )

            return AgentListing(
                id: "\(platform.lowercased())_\(href.hashValue)",
                platform: platform,
                ticketName: ticket.name,
                title: title,
                price: price,
                conditionLabel: evaluated.label,
                conditionRank: evaluated.rank,
                qualityScore: score,
                imageURL: card["img"],
                listingURL: href
            )
        }
    }

    private func extractFirst(in text: String, pattern: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { return nil }
        let range = NSRange(text.startIndex..., in: text)
        guard
            let match = regex.firstMatch(in: text, range: range),
            match.numberOfRanges > 1,
            let r = Range(match.range(at: 1), in: text)
        else { return nil }
        return String(text[r])
    }

    private func loadTickets() {
        if let data = UserDefaults.standard.data(forKey: ticketsKey),
           let decoded = try? JSONDecoder().decode([SearchTicket].self, from: data) {
            tickets = decoded
        }
    }

    private func saveTickets() {
        if let data = try? JSONEncoder().encode(tickets) {
            UserDefaults.standard.set(data, forKey: ticketsKey)
        }
    }
}

// MARK: - Headless WKWebView Extractor

@MainActor
final class HeadlessExtractor: NSObject, WKNavigationDelegate {
    static let shared = HeadlessExtractor()

    private var webView: WKWebView?
    private var continuation: CheckedContinuation<[[String: String]], Never>?

    func scrapeCards(url: URL) async -> [[String: String]] {
        await withCheckedContinuation { cont in
            self.continuation = cont
            let config = WKWebViewConfiguration()
            config.websiteDataStore = .default()
            let wv = WKWebView(frame: CGRect(x: 0, y: 0, width: 390, height: 844), configuration: config)
            wv.navigationDelegate = self
            self.webView = wv
            wv.load(URLRequest(url: url))

            Task {
                try? await Task.sleep(nanoseconds: 7_500_000_000)
                await self.finishExtraction()
            }
        }
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        Task {
            try? await Task.sleep(nanoseconds: 2_200_000_000)
            await finishExtraction()
        }
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        Task { await finishExtraction() }
    }

    private func finishExtraction() async {
        guard let cont = continuation else { return }
        continuation = nil

        let js = """
        (() => {
          const out = [];
          const links = Array.from(document.querySelectorAll('a[href]'));
          for (const a of links) {
            const href = a.href || '';
            if (!href.includes('/products/') && !href.includes('/listings/')) continue;
            const card = a.closest('li, article, div') || a;
            const text = (card.innerText || '').trim();
            const priceMatch = text.match(/\\$\\s*([0-9]+(?:\\.[0-9]{2})?)/);
            if (!priceMatch) continue;
            const img = card.querySelector('img')?.src || '';
            const lines = text.split('\\n').map(s => s.trim()).filter(Boolean);
            const title = lines.find(l => !l.startsWith('$') && l.length > 4) || '';
            out.push({ href, price: priceMatch[1], title, img, meta: lines.join(' ') });
            if (out.length >= 25) break;
          }
          return out;
        })();
        """

        if let raw = try? await webView?.evaluateJavaScript(js) as? [[String: String]] {
            webView = nil
            cont.resume(returning: raw)
        } else {
            webView = nil
            cont.resume(returning: [])
        }
    }
}

// MARK: - Root App

@main
struct P10finderApp: App {
    @StateObject private var agent = SearchAgentStore()

    var body: some Scene {
        WindowGroup {
            TabView {
                AgentFeedView()
                    .tabItem { Label("Agent", systemImage: "sparkle.magnifyingglass") }

                TicketsView()
                    .tabItem { Label("Tickets", systemImage: "ticket.fill") }
            }
            .environmentObject(agent)
        }
    }
}

// MARK: - Agent Feed (Quick Ticket + Visual Cards)

struct AgentFeedView: View {
    @EnvironmentObject private var agent: SearchAgentStore
    @Environment(\.openURL) private var openURL

    @State private var itemName = ""
    @State private var targetPriceText = ""
    @State private var minCondition: ConditionTier = .good

    var body: some View {
        NavigationStack {
            VStack(spacing: 10) {
                // Quick Ticket Creator Bar
                VStack(spacing: 8) {
                    HStack(spacing: 8) {
                        TextField("Item name (e.g. Air Force 1)", text: $itemName)
                            .textFieldStyle(.roundedBorder)

                        TextField("Target $", text: $targetPriceText)
                            .keyboardType(.decimalPad)
                            .textFieldStyle(.roundedBorder)
                            .frame(width: 90)
                    }

                    HStack {
                        Picker("Min Condition", selection: $minCondition) {
                            ForEach(ConditionTier.allCases) { tier in
                                Text(tier.rawValue).tag(tier)
                            }
                        }
                        .pickerStyle(.menu)

                        Spacer()

                        Button {
                            if let ticket = agent.createTicket(
                                name: itemName,
                                targetPrice: Double(targetPriceText),
                                minCondition: minCondition
                            ) {
                                itemName = ""
                                targetPriceText = ""
                                Task { await agent.runAgent(for: ticket) }
                            }
                        } label: {
                            Label("Run Ticket", systemImage: "magnifyingglass")
                                .font(.subheadline.weight(.semibold))
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(itemName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || agent.isSearching)
                    }
                }
                .padding(.horizontal)

                // Saved Ticket Pills
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(agent.tickets) { ticket in
                            Button {
                                Task { await agent.runAgent(for: ticket) }
                            } label: {
                                HStack(spacing: 4) {
                                    Text(ticket.name)
                                    if let p = ticket.targetPrice {
                                        Text("≤$\(Int(p))")
                                            .foregroundStyle(.secondary)
                                    }
                                }
                                .font(.caption.weight(.semibold))
                                .padding(.horizontal, 10)
                                .padding(.vertical, 6)
                                .background(agent.activeTicket?.id == ticket.id ? Color.accentColor.opacity(0.2) : Color(.secondarySystemBackground))
                                .clipShape(Capsule())
                            }
                        }
                    }
                    .padding(.horizontal)
                }

                if agent.isSearching {
                    ProgressView("Filtering listings by condition & price...")
                        .padding(.vertical, 8)
                } else if let note = agent.statusNote {
                    Text(note)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .padding(.horizontal)
                }

                // In-App Visual Feed
                List(agent.results) { item in
                    ListingCardRow(item: item)
                        .contentShape(Rectangle())
                        .onTapGesture {
                            if let url = URL(string: item.listingURL) {
                                openURL(url)
                            }
                        }
                }
                .listStyle(.plain)
            }
            .navigationTitle("P10finder")
            .task {
                if agent.results.isEmpty, let first = agent.activeTicket {
                    await agent.runAgent(for: first)
                }
            }
        }
    }
}

struct ListingCardRow: View {
    let item: AgentListing

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            AsyncImage(url: URL(string: item.imageURL ?? "")) { phase in
                switch phase {
                case .success(let img):
                    img.resizable().scaledToFill()
                default:
                    Color(.tertiarySystemBackground)
                        .overlay(Image(systemName: "photo").foregroundStyle(.secondary))
                }
            }
            .frame(width: 84, height: 84)
            .clipShape(RoundedRectangle(cornerRadius: 10))

            VStack(alignment: .leading, spacing: 5) {
                HStack {
                    Text(item.platform)
                        .font(.caption2.bold())
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(Color(.secondarySystemBackground))
                        .clipShape(Capsule())

                    Text(item.conditionLabel)
                        .font(.caption2.bold())
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(item.conditionRank >= 3 ? Color.green.opacity(0.18) : Color.blue.opacity(0.15))
                        .foregroundStyle(item.conditionRank >= 3 ? .green : .blue)
                        .clipShape(Capsule())

                    Spacer()

                    Text("$\(item.price, specifier: "%.0f")")
                        .font(.headline.monospacedDigit())
                }

                Text(item.title)
                    .font(.subheadline.weight(.medium))
                    .lineLimit(2)

                Text("Match Score \(item.qualityScore)/100")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 4)
    }
}

// MARK: - Saved Tickets Manager

struct TicketsView: View {
    @EnvironmentObject private var agent: SearchAgentStore

    var body: some View {
        NavigationStack {
            List {
                ForEach(agent.tickets) { ticket in
                    VStack(alignment: .leading, spacing: 4) {
                        Text(ticket.name)
                            .font(.headline)
                        HStack(spacing: 10) {
                            Text(ticket.targetPrice != nil ? "Target: $\(Int(ticket.targetPrice!))" : "Target: Any price")
                            Text("Min condition: \(ticket.minCondition.rawValue)")
                        }
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    }
                }
                .onDelete(perform: agent.deleteTickets)
            }
            .navigationTitle("Tickets")
        }
    }
}
