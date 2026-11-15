import Foundation
import CryptoKit
import Security

struct MusicError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
    init(_ message: String) { self.message = message }
}

struct Server: Codable, Equatable {
    var address = ""
    var username = ""
    var password = ""
    var identity: String { address + "|" + username }
    var configured: Bool { !address.isEmpty && !username.isEmpty }

    static func normalize(_ address: String) throws -> String {
        guard var c = URLComponents(string: address.trimmingCharacters(in: .whitespacesAndNewlines)),
              ["https", "http"].contains(c.scheme?.lowercased() ?? ""),
              !(c.host ?? "").isEmpty, c.user == nil, c.password == nil,
              c.query == nil, c.fragment == nil else { throw MusicError("请输入完整的 HTTP 或 HTTPS 服务器地址") }
        while c.path.hasSuffix("/") { c.path.removeLast() }
        if c.path.hasSuffix("/rest") { c.path = String(c.path.dropLast(5)) }
        guard let value = c.string else { throw MusicError("服务器地址无效") }
        return value
    }

    func url(_ method: String, _ params: [String: String] = [:], salt: String = UUID().uuidString) throws -> URL {
        guard configured else { throw MusicError("请先在云音乐 AI 的设置中连接音乐服务器") }
        guard var c = URLComponents(string: try Self.normalize(address)) else { throw MusicError("服务器地址无效") }
        c.path += "/rest/\(method).view"
        let token = Insecure.MD5.hash(data: Data((password + salt).utf8)).map { String(format: "%02x", $0) }.joined()
        var values = params
        values.merge(["u": username, "t": token, "s": salt, "v": "1.16.1", "c": "CloudMusicAI", "f": "json"]) { _, new in new }
        c.queryItems = values.sorted { $0.key < $1.key }.map { URLQueryItem(name: $0.key, value: $0.value) }
        c.percentEncodedQuery = c.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        guard let url = c.url else { throw MusicError("无法构建服务器请求") }
        return url
    }
}

enum Credentials {
    private static let service = "app.cloudmusic.siri.server"
    static func load() -> Server {
        var item: CFTypeRef?
        let q: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
                              kSecAttrAccount as String: "server", kSecReturnData as String: true]
        guard SecItemCopyMatching(q as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data, let server = try? JSONDecoder().decode(Server.self, from: data) else { return Server() }
        return server
    }
    static func save(_ server: Server) throws {
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: "server"]
        let values: [String: Any] = [kSecValueData as String: try JSONEncoder().encode(server),
                                   kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly]
        let result = SecItemUpdate(query as CFDictionary, values as CFDictionary)
        if result == errSecItemNotFound {
            var item = query; item.merge(values) { _, new in new }
            guard SecItemAdd(item as CFDictionary, nil) == errSecSuccess else { throw MusicError("无法保存服务器凭据") }
        } else if result != errSecSuccess { throw MusicError("无法更新服务器凭据") }
    }
}

struct Track: Identifiable, Codable, Equatable, Hashable {
    var id: String
    var title: String
    var artist: String
    var artistID: String?
    var album: String
    var duration: Double
    var cover: String
    var streamID: String
    var directURL: String?
    var kind: String
    init(_ j: [String: Any], kind: String = "song") {
        id = j["id"] as? String ?? ""
        title = j["title"] as? String ?? j["name"] as? String ?? "未命名"
        artist = j["artist"] as? String ?? ""
        artistID = j["artistId"] as? String
        album = j["album"] as? String ?? ""
        duration = (j["duration"] as? NSNumber)?.doubleValue ?? 0
        cover = j["coverArt"] as? String ?? ""
        streamID = j["streamId"] as? String ?? id
        directURL = kind == "radio" ? j["streamUrl"] as? String : nil
        self.kind = kind
    }
    var key: String { kind + ":" + id }
}

struct LibraryItem: Identifiable, Equatable {
    var id: String
    var title: String
    var subtitle: String = ""
    var kind: String
}

final class HTTPClient: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    static let shared = HTTPClient()
    lazy var session: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.timeoutIntervalForRequest = 20; c.timeoutIntervalForResource = 60
        c.urlCache = nil; c.httpCookieStorage = nil
        return URLSession(configuration: c, delegate: self, delegateQueue: nil)
    }()
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        // Authenticated Subsonic URLs must not be forwarded to another origin.
        guard let old = task.originalRequest?.url, let new = request.url,
              old.host == new.host, old.port == new.port, old.scheme == new.scheme else { completionHandler(nil); return }
        completionHandler(request)
    }
    func data(_ url: URL, limit: Int = 8 * 1024 * 1024) async throws -> Data {
        let (bytes, response) = try await session.bytes(from: url)
        guard let r = response as? HTTPURLResponse, (200..<300).contains(r.statusCode) else { throw MusicError("服务器请求失败，请检查地址和网络") }
        if response.expectedContentLength > Int64(limit) { throw MusicError("服务器返回的数据过大") }
        var data = Data()
        for try await byte in bytes {
            guard data.count < limit else { throw MusicError("服务器返回的数据过大") }
            data.append(byte)
        }
        return data
    }
}

struct Library {
    var server: Server
    #if DEBUG
    var requestOverride: ((String, [String:String]) async throws -> [String:Any])?
    init(server: Server, request: @escaping (String, [String:String]) async throws -> [String:Any]) { self.server=server; requestOverride=request }
    #endif
    init(server: Server = Credentials.load()) { self.server = server }
    func api(_ method: String, _ params: [String: String] = [:]) async throws -> [String: Any] {
        #if DEBUG
        if let requestOverride { return try await requestOverride(method,params) }
        if IntegrationFixture.enabled { return try IntegrationFixture.api(method, params) }
        #endif
        let data = try await HTTPClient.shared.data(server.url(method, params))
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let r = root["subsonic-response"] as? [String: Any] else { throw MusicError("服务器没有返回 Subsonic 数据") }
        guard r["status"] as? String == "ok" else {
            let code = (r["error"] as? [String: Any])?["code"] as? Int
            throw MusicError(code == 40 ? "用户名或密码错误" : "音乐服务器拒绝了请求，请检查账号和服务器功能")
        }
        return r
    }
    static func objects(_ value: Any?) -> [[String: Any]] { value as? [[String: Any]] ?? [] }
    func tracks(_ method: String, _ key: String, _ child: String, _ params: [String: String] = [:], kind: String = "song") async throws -> [Track] {
        let r = try await api(method, params)
        return Self.objects((r[key] as? [String: Any])?[child]).map { Track($0, kind: kind) }
    }
    func search(_ query: String) async throws -> [Track] {
        let original = query.precomposedStringWithCompatibilityMapping.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !original.isEmpty else { return [] }
        let traditional = original.applyingTransform(StringTransform("Simplified-Traditional"), reverse: false) ?? original
        var queries: [String] = []
        for value in [original, MusicText.simplify(original), traditional] where !queries.contains(value) { queries.append(value) }
        for value in queries {
            let result = try await tracks("search3", "searchResult3", "song", ["query": value, "songCount": "100", "albumCount": "0", "artistCount": "0"])
            if !result.isEmpty { return result }
        }
        // Siri can supply “artist 的 title”. Retry only after an exact query fails.
        if original.contains("的") {
            let words = original.replacingOccurrences(of: "的", with: " ")
            return try await tracks("search3", "searchResult3", "song", ["query": MusicText.simplify(words), "songCount": "100", "albumCount": "0", "artistCount": "0"])
        }
        return []
    }
    func song(_ id: String) async throws -> Track {
        let r = try await api("getSong", ["id": id])
        guard let j = r["song"] as? [String: Any] else { throw MusicError("歌曲不存在") }
        return Track(j)
    }
    func playlist(_ id: String) async throws -> [Track] { try await tracks("getPlaylist", "playlist", "entry", ["id": id]) }
    func random() async throws -> [Track] { try await tracks("getRandomSongs", "randomSongs", "song", ["size": "50"]) }
    func favorites() async throws -> [Track] { try await tracks("getStarred2", "starred2", "song") }
    func items(_ section: String) async throws -> [LibraryItem] {
        switch section {
        case "folders":
            let r = try await api("getMusicFolders")
            return Self.objects((r["musicFolders"] as? [String: Any])?["musicFolder"]).map { LibraryItem(id: String(describing: $0["id"] ?? ""), title: $0["name"] as? String ?? "曲库", kind: "folderRoot") }
        case "playlists":
            let r = try await api("getPlaylists")
            return Self.objects((r["playlists"] as? [String: Any])?["playlist"]).map { LibraryItem(id: $0["id"] as? String ?? "", title: $0["name"] as? String ?? "播放列表", kind: "playlist") }
        case "radio":
            let r = try await api("getInternetRadioStations")
            return Self.objects((r["internetRadioStations"] as? [String: Any])?["internetRadioStation"]).map { LibraryItem(id: $0["id"] as? String ?? "", title: $0["name"] as? String ?? "电台", kind: "radio") }
        case "podcasts":
            let r = try await api("getPodcasts", ["includeEpisodes": "false"])
            return Self.objects((r["podcasts"] as? [String: Any])?["channel"]).map { LibraryItem(id: $0["id"] as? String ?? "", title: $0["title"] as? String ?? "播客", subtitle: $0["description"] as? String ?? "", kind: "podcast") }
        default: return []
        }
    }
    func children(_ item: LibraryItem) async throws -> ([LibraryItem], [Track]) {
        switch item.kind {
        case "playlist": return ([], try await playlist(item.id))
        case "radio":
            let r = try await api("getInternetRadioStations")
            return ([], Self.objects((r["internetRadioStations"] as? [String: Any])?["internetRadioStation"]).filter { $0["id"] as? String == item.id }.map { Track($0, kind: "radio") })
        case "podcast":
            let r = try await api("getPodcasts", ["id": item.id, "includeEpisodes": "true"])
            let channels = Self.objects((r["podcasts"] as? [String: Any])?["channel"])
            let episodes = channels.flatMap { Self.objects($0["episode"]) }.filter { ($0["streamId"] as? String)?.isEmpty == false }
            return ([], episodes.map { Track($0, kind: "podcast") })
        case "folderRoot":
            let r = try await api("getIndexes", ["musicFolderId": item.id])
            let indexes = Self.objects((r["indexes"] as? [String: Any])?["index"])
            let items = indexes.flatMap { Self.objects($0["artist"]) }.map { LibraryItem(id: $0["id"] as? String ?? "", title: $0["name"] as? String ?? "目录", kind: "directory") }
            return (items, [])
        default:
            let r = try await api("getMusicDirectory", ["id": item.id])
            let children = Self.objects((r["directory"] as? [String: Any])?["child"])
            return (children.filter { $0["isDir"] as? Bool == true }.map { LibraryItem(id: $0["id"] as? String ?? "", title: $0["title"] as? String ?? "目录", kind: "directory") },
                    children.filter { $0["isDir"] as? Bool != true && $0["isVideo"] as? Bool != true }.map { Track($0) })
        }
    }
    func stream(_ track: Track,bitRate:Int?=nil) throws -> URL {
        #if DEBUG
        if IntegrationFixture.enabled { return try IntegrationFixture.audio() }
        #endif
        if let value = track.directURL, let url = URL(string: value), ["http", "https"].contains(url.scheme ?? "") { return url }
        guard !track.streamID.isEmpty else { throw MusicError("音频尚未在服务器准备完成") }
        let requested=bitRate ?? UserDefaults.standard.integer(forKey:"streamBitRate")
        let rate=[64,96,128,192,256,320].contains(requested) ? requested:320
        // Lossless source formats are decoded/transcoded on the Subsonic server.
        // Track inspection and offline downloads use this same MP3 stream URL.
        return try server.url("stream", ["id": track.streamID, "format": "mp3", "maxBitRate":String(rate)])
    }
}

enum MusicText {
    static let mapping: [String: String] = {
        guard let url = Bundle.main.url(forResource: "opencc-TSCharacters", withExtension: "txt"),
              let text = try? String(contentsOf: url, encoding: .utf8) else { return [:] }
        var result: [String: String] = [:]
        for line in text.split(separator: "\n") where !line.hasPrefix("#") {
            let columns = line.split(whereSeparator: { $0.isWhitespace })
            if columns.count >= 2 { result[String(columns[0])] = String(columns[1]) }
        }
        return result
    }()
    static func simplify(_ value: String) -> String {
        value.precomposedStringWithCompatibilityMapping.unicodeScalars.map { mapping[String($0)] ?? String($0) }.joined()
    }
    static func normal(_ value: String) -> String {
        simplify(value).lowercased().components(separatedBy: CharacterSet.alphanumerics.inverted).joined()
    }
}
