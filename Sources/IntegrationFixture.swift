#if DEBUG
import Foundation

// Isolated in-process fixture, enabled only for a debug UI-test launch.
// Never writes credentials or replaces any real server/library state.
enum IntegrationFixture {
    static var enabled: Bool { ProcessInfo.processInfo.arguments.contains("--integration-tests") }
    static var scrollPreview:Bool { ProcessInfo.processInfo.arguments.contains("--preview-lyrics-scroll") }
    private static var folderListName: String?
    private static var folderListComment = ""
    private static var folderListIDs:[String] = []
    static var song: [String: Any] { ["id": "fixture-kiss", "title": "吻別", "artist": "張學友", "album": "整合测试", "duration": scrollPreview ? 64:2] }
    static func api(_ method: String, _ params: [String: String]) throws -> [String: Any] {
        switch method {
        case "ping": return ["status": "ok"]
        case "getSong": guard params["id"] == "fixture-kiss" else { throw MusicError("歌曲不存在") }; return ["song": song]
        case "search3":
            let q = MusicText.normal(params["query"] ?? "")
            let found = ["吻别", "张学友", "张学友吻别"].contains(q)
            return ["searchResult3": ["song": found ? [song] : []]]
        case "getRandomSongs": return ["randomSongs": ["song": [song]]]
        case "getStarred2": return ["starred2": ["song": [song]]]
        case "getPlaylists":
            var lists:[[String:Any]] = [["id":"fixture-list","name":"测试列表"]]
            if let name = folderListName { lists.append(["id":"fixture-folder-list","name":name,"comment":folderListComment]) }
            return ["playlists":["playlist":lists]]
        case "getMusicFolders": return ["musicFolders":["musicFolder":[["id":1,"name":"音乐目录"]]]]
        case "getIndexes": return ["indexes":["index":[["artist":[["id":"fixture-directory","name":"测试文件夹"]]]]]]
        case "getMusicDirectory": return ["directory":["child":[song]]]
        case "getPlaylist":
            if params["id"] == "fixture-folder-list" { return ["playlist":["id":"fixture-folder-list","name":folderListName ?? "","comment":folderListComment,"entry":folderListIDs.map { _ in song }]] }
            return ["playlist":["entry":[song]]]
        case "getInternetRadioStations": return ["internetRadioStations": ["internetRadioStation": [["id": "fixture-radio", "name": "香港電台", "streamUrl": "https://radio.example.invalid/live"]]]]
        case "getPodcasts":
            return ["podcasts": ["channel": [["id":"fixture-podcast", "title":"古典音樂風", "description":"播客测试", "episode":[
                ["id":"episode-old", "streamId":"stream-old", "title":"旧单集", "status":"completed", "duration":2, "publishDate":"2026-11-01T08:00:00Z"],
                ["id":"episode-new", "streamId":"stream-new", "title":"新单集", "status":"completed", "duration":2, "publishDate":"2026-11-20T08:00:00Z"]
            ]]]]]
        default: throw MusicError("整合测试没有实现此服务器方法")
        }
    }
    static func mutatePlaylist(_ method:String,_ params:[String:String],_ repeated:[URLQueryItem]) throws -> [String:Any] {
        if method == "createPlaylist" {
            if let name = params["name"] { folderListName = name }
            folderListIDs = repeated.filter { $0.name == "songId" }.compactMap(\.value)
            return ["playlist":["id":"fixture-folder-list"]]
        }
        if method == "updatePlaylist" { folderListComment = params["comment"] ?? folderListComment; return [:] }
        throw MusicError("Unexpected fixture mutation")
    }
    static func audio(seconds: Int? = nil) throws -> URL {
        let length = seconds ?? (scrollPreview ? 64 : 2)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("cloud-music-integration-\(length).wav")
        if !FileManager.default.fileExists(atPath: url.path) {
            // Two seconds of silence makes intent execution testable without music.
            let frames = length * 16_000, count = UInt32(frames * 2)
            var data = Data()
            func text(_ value: String) { data.append(contentsOf: value.utf8) }
            func u32(_ value: UInt32) { var v = value.littleEndian; withUnsafeBytes(of: &v) { data.append(contentsOf: $0) } }
            func u16(_ value: UInt16) { var v = value.littleEndian; withUnsafeBytes(of: &v) { data.append(contentsOf: $0) } }
            text("RIFF"); u32(36 + count); text("WAVEfmt "); u32(16); u16(1); u16(1); u32(16_000); u32(32_000); u16(2); u16(16); text("data"); u32(count)
            data.append(Data(repeating: 0, count: Int(count)))
            try data.write(to: url, options: .atomic)
        }
        return url
    }
}
#endif
