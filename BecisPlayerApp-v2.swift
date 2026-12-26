import SwiftUI
import AVKit
import Security
import Combine

// MARK: - 1. App Entry Point & Audio Session
@main
struct BecisPlayerApp: App {
    init() {
        setupAudioSession()
    }
    
    var body: some Scene {
        WindowGroup {
            MainTabView()
                .preferredColorScheme(.dark)
        }
    }
    
    private func setupAudioSession() {
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playback, mode: .moviePlayback, options: [])
            try session.setActive(true)
        } catch {
            print("AVAudioSession Fehler: \(error.localizedDescription)")
        }
    }
}

// MARK: - 2. Keychain Helper (Sichere Speicherung der Zugangsdaten)
struct KeychainHelper {
    static let service = "com.becisplayer.credentials"
    
    static func save(_ value: String, account: String) {
        guard let data = value.data(using: .utf8) else { return }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        SecItemDelete(query as CFDictionary)
        
        var newQuery = query
        newQuery[kSecValueData as String] = data
        SecItemAdd(newQuery as CFDictionary, nil)
    }
    
    static func read(account: String) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        guard status == errSecSuccess, let data = item as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }
    
    static func deleteAll() {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service
        ]
        SecItemDelete(query as CFDictionary)
    }
}

// MARK: - 3. Data Models
struct MediaItem: Identifiable, Codable, Equatable {
    var id: String { streamURL.absoluteString }
    let title: String
    let category: String
    let logoURL: URL?
    let streamURL: URL
    let epgChannelID: String?
    let type: String // "live", "movie", "series"
}

struct EPGProgram: Identifiable {
    let id = UUID()
    let channelID: String
    let title: String
    let description: String
    let startTime: Date
    let endTime: Date
    
    var isLive: Bool {
        let now = Date()
        return now >= startTime && now <= endTime
    }
    
    var progress: Double {
        guard isLive else { return 0 }
        let total = endTime.timeIntervalSince(startTime)
        let elapsed = Date().timeIntervalSince(startTime)
        return total > 0 ? min(max(elapsed / total, 0), 1) : 0
    }
}

// MARK: - 4. XMLTV EPG Parser
class XMLTVParser: NSObject, XMLParserDelegate {
    private var programs: [EPGProgram] = []
    private var currentChannel = ""
    private var currentTitle = ""
    private var currentDesc = ""
    private var currentStart: Date?
    private var currentStop: Date?
    private var currentElement = ""
    
    private let dateFormatter: DateFormatter = {
        let df = DateFormatter()
        df.dateFormat = "yyyyMMddHHmmss Z"
        df.locale = Locale(identifier: "en_US_POSIX")
        return df
    }()
    
    func parse(data: Data) -> [EPGProgram] {
        programs.removeAll()
        let parser = XMLParser(data: data)
        parser.delegate = self
        parser.parse()
        return programs
    }
    
    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?, qualifiedName qName: String?, attributes attributeDict: [String : String] = [:]) {
        currentElement = elementName
        if elementName == "programme" {
            currentChannel = attributeDict["channel"] ?? ""
            currentTitle = ""
            currentDesc = ""
            if let startStr = attributeDict["start"] { currentStart = dateFormatter.date(from: startStr) }
            if let stopStr = attributeDict["stop"] { currentStop = dateFormatter.date(from: stopStr) }
        }
    }
    
    func parser(_ parser: XMLParser, foundCharacters string: String) {
        let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        switch currentElement {
        case "title": currentTitle += trimmed
        case "desc": currentDesc += trimmed
        default: break
        }
    }
    
    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
        if elementName == "programme", let start = currentStart, let stop = currentStop {
            let program = EPGProgram(channelID: currentChannel, title: currentTitle, description: currentDesc, startTime: start, endTime: stop)
            programs.append(program)
        }
        currentElement = ""
    }
}

// MARK: - 5. IPTV Store (M3U, Xtream & Keychain Auto-Login)
class IPTVStore: ObservableObject {
    @Published var items: [MediaItem] = []
    @Published var favorites: Set<String> = []
    @Published var epgPrograms: [String: [EPGProgram]] = [:]
    @Published var isLoading = false
    @Published var errorMessage: String?
    @Published var savedStatusMessage: String = "Keine gespeicherten Daten"
    
    private let favKey = "BecisPlayer_Favorites"
    
    init() {
        if let saved = UserDefaults.standard.array(forKey: favKey) as? [String] {
            favorites = Set(saved)
        }
        loadFromKeychainOnStartup()
    }
    
    func toggleFavorite(_ item: MediaItem) {
        if favorites.contains(item.id) {
            favorites.remove(item.id)
        } else {
            favorites.insert(item.id)
        }
        UserDefaults.standard.set(Array(favorites), forKey: favKey)
    }
    
    func loadFromKeychainOnStartup() {
        let mode = KeychainHelper.read(account: "loginMode")
        if mode == "xtream",
           let server = KeychainHelper.read(account: "xtreamServer"),
           let user = KeychainHelper.read(account: "xtreamUser"),
           let pass = KeychainHelper.read(account: "xtreamPass"), !server.isEmpty {
            savedStatusMessage = "Gespeichert: Xtream (\(user))"
            Task { await loginXtream(server: server, username: user, password: pass, saveToKeychain: false) }
        } else if mode == "m3u",
                  let m3u = KeychainHelper.read(account: "m3uURL"), !m3u.isEmpty {
            let epg = KeychainHelper.read(account: "epgURL")
            savedStatusMessage = "Gespeichert: M3U Playlist"
            Task { await loadM3U(from: m3u, epgURLString: epg, saveToKeychain: false) }
        } else {
            loadDemoData()
        }
    }
    
    func clearSavedCredentials() {
        KeychainHelper.deleteAll()
        savedStatusMessage = "Zugangsdaten aus Keychain gelöscht"
        loadDemoData()
    }
    
    func loadDemoData() {
        items = [
            MediaItem(title: "Demo News HD (Live)", category: "Nachrichten", logoURL: nil, streamURL: URL(string: "https://devstreaming-cdn.apple.com/videos/streaming/examples/img_bipbop_adv_example_fmp4/master.m3u8")!, epgChannelID: "demo.news", type: "live"),
            MediaItem(title: "Big Buck Bunny (Film)", category: "Animation", logoURL: nil, streamURL: URL(string: "https://test-streams.mux.dev/x36xhzz/x36xhzz.m3u8")!, epgChannelID: nil, type: "movie"),
            MediaItem(title: "Sintel Open Movie (Serie S01E01)", category: "Fantasy", logoURL: nil, streamURL: URL(string: "https://bitdash-a.akamaihd.net/content/sintel/hls/playlist.m3u8")!, epgChannelID: nil, type: "series")
        ]
        let now = Date()
        epgPrograms["demo.news"] = [
            EPGProgram(channelID: "demo.news", title: "Tagesschau Live", description: "Aktuelle Nachrichten aus aller Welt.", startTime: now.addingTimeInterval(-1800), endTime: now.addingTimeInterval(1800)),
            EPGProgram(channelID: "demo.news", title: "Wetter & Börse", description: "Die Vorhersage für morgen.", startTime: now.addingTimeInterval(1800), endTime: now.addingTimeInterval(3600))
        ]
    }
    
    func loadM3U(from urlString: String, epgURLString: String? = nil, saveToKeychain: Bool = true) async {
        guard let url = URL(string: urlString) else { return }
        await MainActor.run { isLoading = true; errorMessage = nil }
        do {
            let (data, _) = try await URLSession.shared.data(from: url)
            guard let content = String(data: data, encoding: .utf8) else { return }
            let parsed = parseM3UContent(content)
            
            if saveToKeychain {
                KeychainHelper.save("m3u", account: "loginMode")
                KeychainHelper.save(urlString, account: "m3uURL")
                if let epg = epgURLString { KeychainHelper.save(epg, account: "epgURL") }
            }
            
            await MainActor.run {
                self.items = parsed
                self.isLoading = false
                if saveToKeychain { self.savedStatusMessage = "Gespeichert: M3U Playlist" }
            }
            if let epgStr = epgURLString, let epgURL = URL(string: epgStr) {
                await loadEPG(from: epgURL)
            }
        } catch {
            await MainActor.run {
                self.errorMessage = "M3U Fehler: \(error.localizedDescription)"
                self.isLoading = false
            }
        }
    }
    
    private func parseM3UContent(_ content: String) -> [MediaItem] {
        var result: [MediaItem] = []
        let lines = content.components(separatedBy: .newlines)
        var currentTitle = "Unbekannter Sender"
        var currentCategory = "Allgemein"
        var currentLogo: URL? = nil
        var currentEPGID: String? = nil
        
        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.hasPrefix("#EXTINF:") {
                if let commaRange = trimmed.range(of: ",") {
                    currentTitle = String(trimmed[commaRange.upperBound...]).trimmingCharacters(in: .whitespaces)
                }
                currentCategory = extractAttribute(from: trimmed, key: "group-title") ?? "Allgemein"
                if let logoStr = extractAttribute(from: trimmed, key: "tvg-logo") {
                    currentLogo = URL(string: logoStr)
                }
                currentEPGID = extractAttribute(from: trimmed, key: "tvg-id")
            } else if trimmed.hasPrefix("http"), let streamURL = URL(string: trimmed) {
                let lowerURL = trimmed.lowercased()
                let type = (lowerURL.contains("/movie/") || lowerURL.hasSuffix(".mp4") || lowerURL.hasSuffix(".mkv")) ? "movie" : (lowerURL.contains("/series/") ? "series" : "live")
                result.append(MediaItem(title: currentTitle, category: currentCategory, logoURL: currentLogo, streamURL: streamURL, epgChannelID: currentEPGID, type: type))
                currentTitle = "Unbekannter Sender"
                currentLogo = nil
                currentEPGID = nil
            }
        }
        return result
    }
    
    private func extractAttribute(from line: String, key: String) -> String? {
        guard let range = line.range(of: "\(key)=\"") else { return nil }
        let substring = line[range.upperBound...]
        guard let endQuote = substring.firstIndex(of: "\"") else { return nil }
        return String(substring[..<endQuote])
    }
    
    func loginXtream(server: String, username: String, password: String, saveToKeychain: Bool = true) async {
        let cleanServer = server.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let m3uURL = "\(cleanServer)/get.php?username=\(username)&password=\(password)&type=m3u_plus&output=ts"
        let epgURL = "\(cleanServer)/xmltv.php?username=\(username)&password=\(password)"
        
        if saveToKeychain {
            KeychainHelper.save("xtream", account: "loginMode")
            KeychainHelper.save(cleanServer, account: "xtreamServer")
            KeychainHelper.save(username, account: "xtreamUser")
            KeychainHelper.save(password, account: "xtreamPass")
        }
        
        await loadM3U(from: m3uURL, epgURLString: epgURL, saveToKeychain: false)
        
        if saveToKeychain {
            await MainActor.run {
                self.savedStatusMessage = "Gespeichert: Xtream (\(username))"
            }
        }
    }
    
    func loadEPG(from url: URL) async {
        do {
            let (data, _) = try await URLSession.shared.data(from: url)
            let parser = XMLTVParser()
            let parsedPrograms = parser.parse(data: data)
            let grouped = Dictionary(grouping: parsedPrograms, by: { $0.channelID })
            await MainActor.run {
                self.epgPrograms = grouped
            }
        } catch {
            print("EPG Ladefehler: \(error)")
        }
    }
    
    func currentProgram(for channelID: String?) -> EPGProgram? {
        guard let id = channelID, let list = epgPrograms[id] else { return nil }
        return list.first(where: { $0.isLive })
    }
}

// MARK: - 6. AirPlay & PiP Player Controller (AVPlayerViewController)
struct AirPlayButton: UIViewRepresentable {
    func makeUIView(context: Context) -> AVRoutePickerView {
        let picker = AVRoutePickerView()
        picker.tintColor = .white
        picker.activeTintColor = .systemBlue
        picker.prioritizesVideoDevices = true
        return picker
    }
    func updateUIView(_ uiView: AVRoutePickerView, context: Context) {}
}

struct PiPVideoPlayerView: UIViewControllerRepresentable {
    let player: AVPlayer
    
    func makeUIViewController(context: Context) -> AVPlayerViewController {
        let controller = AVPlayerViewController()
        controller.player = player
        controller.allowsPictureInPicturePlayback = true
        controller.canStartPictureInPictureAutomaticallyFromInline = true
        controller.showsPlaybackControls = true
        return controller
    }
    
    func updateUIViewController(_ uiViewController: AVPlayerViewController, context: Context) {
        if uiViewController.player !== player {
            uiViewController.player = player
        }
    }
}

struct PlayerSheetView: View {
    let item: MediaItem
    let currentEPG: EPGProgram?
    @Environment(\.dismiss) var dismiss
    @State private var player: AVPlayer?
    
    var body: some View {
        ZStack(alignment: .topTrailing) {
            Color.black.ignoresSafeArea()
            
            VStack(spacing: 0) {
                if let player = player {
                    PiPVideoPlayerView(player: player)
                        .ignoresSafeArea(edges: .horizontal)
                } else {
                    ProgressView("Stream wird geladen...")
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                
                // EPG & Info Leiste unter dem Player
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text(item.title)
                            .font(.title3.bold())
                            .foregroundColor(.white)
                        Spacer()
                        
                        // PiP Hinweis-Badge
                        Label("PiP aktiv", systemImage: "pip.enter")
                            .font(.caption2.bold())
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background(Color.blue.opacity(0.25))
                            .foregroundColor(.blue)
                            .cornerRadius(6)
                        
                        AirPlayButton()
                            .frame(width: 36, height: 36)
                    }
                    
                    if let epg = currentEPG {
                        Text("JETZT: \(epg.title)")
                            .font(.subheadline.bold())
                            .foregroundColor(.blue)
                        ProgressView(value: epg.progress)
                            .tint(.blue)
                        if !epg.description.isEmpty {
                            Text(epg.description)
                                .font(.caption)
                                .foregroundColor(.gray)
                                .lineLimit(3)
                        }
                    } else {
                        Text("Kategorie: \(item.category)")
                            .font(.caption)
                            .foregroundColor(.gray)
                    }
                }
                .padding()
                .background(Color(white: 0.1))
            }
            
            Button(action: { dismiss() }) {
                Image(systemName: "xmark.circle.fill")
                    .font(.title)
                    .foregroundColor(.white.opacity(0.8))
                    .padding()
            }
        }
        .onAppear {
            let avPlayer = AVPlayer(url: item.streamURL)
            avPlayer.allowsExternalPlayback = true
            avPlayer.usesExternalPlaybackWhileExternalScreenIsActive = true
            self.player = avPlayer
            avPlayer.play()
        }
        .onDisappear {
            player?.pause()
            player = nil
        }
    }
}

// MARK: - 7. Main User Interface
struct MainTabView: View {
    @StateObject private var store = IPTVStore()
    @State private var selectedItem: MediaItem?
    @State private var searchText = ""
    
    var body: some View {
        TabView {
            ChannelListView(store: store, filterType: "live", title: "Live TV", selectedItem: $selectedItem, searchText: $searchText)
                .tabItem { Label("Live TV", systemImage: "tv") }
            
            VODGridView(store: store, filterType: "movie", title: "Filme", selectedItem: $selectedItem, searchText: $searchText)
                .tabItem { Label("Filme", systemImage: "film") }
            
            VODGridView(store: store, filterType: "series", title: "Serien", selectedItem: $selectedItem, searchText: $searchText)
                .tabItem { Label("Serien", systemImage: "play.rectangle.on.rectangle") }
            
            SettingsLoginView(store: store)
                .tabItem { Label("Playlist & Login", systemImage: "person.crop.circle.badge.plus") }
        }
        .accentColor(.blue)
        .fullScreenCover(item: $selectedItem) { item in
            PlayerSheetView(item: item, currentEPG: store.currentProgram(for: item.epgChannelID))
        }
    }
}

struct ChannelListView: View {
    @ObservedObject var store: IPTVStore
    let filterType: String
    let title: String
    @Binding var selectedItem: MediaItem?
    @Binding var searchText: String
    @State private var showOnlyFavorites = false
    
    var filteredItems: [MediaItem] {
        store.items.filter { item in
            let matchesType = item.type == filterType
            let matchesFav = !showOnlyFavorites || store.favorites.contains(item.id)
            let matchesSearch = searchText.isEmpty || item.title.localizedCaseInsensitiveContains(searchText) || item.category.localizedCaseInsensitiveContains(searchText)
            return matchesType && matchesFav && matchesSearch
        }
    }
    
    var body: some View {
        NavigationView {
            List {
                ForEach(filteredItems) { item in
                    Button(action: { selectedItem = item }) {
                        HStack(spacing: 12) {
                            AsyncImage(url: item.logoURL) { img in
                                img.resizable().scaledToFit()
                            } placeholder: {
                                Image(systemName: "tv.fill").foregroundColor(.blue)
                            }
                            .frame(width: 44, height: 44)
                            .background(Color.white.opacity(0.08))
                            .cornerRadius(8)
                            
                            VStack(alignment: .leading, spacing: 4) {
                                Text(item.title)
                                    .font(.headline)
                                    .foregroundColor(.white)
                                
                                if let epg = store.currentProgram(for: item.epgChannelID) {
                                    Text(epg.title)
                                        .font(.caption)
                                        .foregroundColor(.blue)
                                    ProgressView(value: epg.progress)
                                        .tint(.blue)
                                } else {
                                    Text(item.category)
                                        .font(.caption)
                                        .foregroundColor(.gray)
                                }
                            }
                            
                            Spacer()
                            
                            Button(action: { store.toggleFavorite(item) }) {
                                Image(systemName: store.favorites.contains(item.id) ? "star.fill" : "star")
                                    .foregroundColor(store.favorites.contains(item.id) ? .yellow : .gray)
                            }
                            .buttonStyle(BorderlessButtonStyle())
                        }
                        .padding(.vertical, 4)
                    }
                }
            }
            .searchable(text: $searchText, prompt: "Sender oder Kategorie suchen...")
            .navigationTitle(title)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button(action: { showOnlyFavorites.toggle() }) {
                        Image(systemName: showOnlyFavorites ? "star.fill" : "star")
                            .foregroundColor(.yellow)
                    }
                }
            }
        }
    }
}

struct VODGridView: View {
    @ObservedObject var store: IPTVStore
    let filterType: String
    let title: String
    @Binding var selectedItem: MediaItem?
    @Binding var searchText: String
    
    let columns = [GridItem(.adaptive(minimum: 110), spacing: 16)]
    
    var filteredItems: [MediaItem] {
        store.items.filter { item in
            item.type == filterType && (searchText.isEmpty || item.title.localizedCaseInsensitiveContains(searchText))
        }
    }
    
    var body: some View {
        NavigationView {
            ScrollView {
                LazyVGrid(columns: columns, spacing: 16) {
                    ForEach(filteredItems) { item in
                        Button(action: { selectedItem = item }) {
                            VStack(alignment: .leading) {
                                AsyncImage(url: item.logoURL) { img in
                                    img.resizable().aspectRatio(2/3, contentMode: .fill)
                                } placeholder: {
                                    ZStack {
                                        Color.gray.opacity(0.25)
                                        Image(systemName: "film").font(.largeTitle).foregroundColor(.white.opacity(0.5))
                                    }
                                }
                                .frame(height: 165)
                                .cornerRadius(10)
                                
                                Text(item.title)
                                    .font(.caption.bold())
                                    .foregroundColor(.white)
                                    .lineLimit(2)
                            }
                        }
                    }
                }
                .padding()
            }
            .searchable(text: $searchText, prompt: "\(title) durchsuchen...")
            .navigationTitle(title)
        }
    }
}

struct SettingsLoginView: View {
    @ObservedObject var store: IPTVStore
    @State private var loginMode = 0 // 0 = Xtream, 1 = M3U
    @State private var serverURL = KeychainHelper.read(account: "xtreamServer") ?? ""
    @State private var username = KeychainHelper.read(account: "xtreamUser") ?? ""
    @State private var password = KeychainHelper.read(account: "xtreamPass") ?? ""
    @State private var m3uURL = KeychainHelper.read(account: "m3uURL") ?? ""
    @State private var epgURL = KeychainHelper.read(account: "epgURL") ?? ""
    
    var body: some View {
        NavigationView {
            Form {
                Picker("Anmeldeart", selection: $loginMode) {
                    Text("Xtream Codes").tag(0)
                    Text("M3U Playlist").tag(1)
                }
                .pickerStyle(SegmentedPickerStyle())
                
                if loginMode == 0 {
                    Section(header: Text("Xtream Codes (Keychain-gesichert)")) {
                        TextField("Server URL (http://...)", text: $serverURL)
                            .keyboardType(.URL)
                            .autocapitalization(.none)
                        TextField("Benutzername", text: $username)
                            .autocapitalization(.none)
                        SecureField("Passwort", text: $password)
                        
                        Button("Verbinden & Speichern") {
                            Task {
                                await store.loginXtream(server: serverURL, username: username, password: password)
                            }
                        }
                        .disabled(serverURL.isEmpty || username.isEmpty || password.isEmpty)
                    }
                } else {
                    Section(header: Text("M3U & EPG Links (Keychain-gesichert)")) {
                        TextField("M3U / M3U8 URL", text: $m3uURL)
                            .keyboardType(.URL)
                            .autocapitalization(.none)
                        TextField("XMLTV EPG URL (Optional)", text: $epgURL)
                            .keyboardType(.URL)
                            .autocapitalization(.none)
                        
                        Button("Playlist Laden & Speichern") {
                            Task {
                                await store.loadM3U(from: m3uURL, epgURLString: epgURL.isEmpty ? nil : epgURL)
                            }
                        }
                        .disabled(m3uURL.isEmpty)
                    }
                }
                
                if store.isLoading {
                    ProgressView("Daten werden abgerufen...")
                }
                
                if let error = store.errorMessage {
                    Text(error).foregroundColor(.red).font(.caption)
                }
                
                Section(header: Text("Keychain & Status")) {
                    Text(store.savedStatusMessage)
                        .font(.caption)
                        .foregroundColor(.green)
                    Text("Geladene Einträge: \(store.items.count)")
                    
                    Button("Demo-Kanäle laden") {
                        store.loadDemoData()
                    }
                    
                    Button("Gespeicherte Logins löschen", role: .destructive) {
                        store.clearSavedCredentials()
                        serverURL = ""; username = ""; password = ""; m3uURL = ""; epgURL = ""
                    }
                }
            }
            .navigationTitle("Becis Player Setup")
        }
    }
}
