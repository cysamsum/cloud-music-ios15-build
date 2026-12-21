import SwiftUI
import WebKit
import JavaScriptCore
import CryptoKit
import UniformTypeIdentifiers

struct LyricsPlugin: Codable {
    var id: String
    var name: String
    var version: String
    var enabled: Bool
    var source: String
    static func upgradedBundledSource(id:String,source:String,replacement:String) -> String {
        let normalized=source.replacingOccurrences(of:"\r\n",with:"\n").trimmingCharacters(in:.whitespacesAndNewlines)
        let digest=SHA256.hash(data:Data(normalized.utf8)).map { String(format:"%02x",$0) }.joined()
        return id == "custom.netease" && digest == "de1a8d40dafa54e8825ef5a298dd02f280a64618028ee9b396b87fa9e34640c5" ? replacement : source
    }
}

final class LyricsActivity: @unchecked Sendable {
    private let lock = NSLock()
    private var active = true
    private var generation = 0
    func set(_ value: Bool) { lock.lock(); defer { lock.unlock() }; if value != active { generation += 1 }; active = value }
    func ticket() -> Int { lock.lock(); defer { lock.unlock() }; return generation }
    func allows(_ ticket: Int) -> Bool { lock.lock(); defer { lock.unlock() }; return active && ticket == generation }
}

enum LyricsNetwork {
    static func json(_ value: Any) -> String { String(data: (try? JSONSerialization.data(withJSONObject: value, options: [.fragmentsAllowed, .withoutEscapingSlashes])) ?? Data("{}".utf8), encoding: .utf8) ?? "{}" }
    static func packet(_ bytes: Data) -> Data {
        let average = Int(floor(Double(bytes.reduce(0) { $0 + Int(Int8(bitPattern: $1)) }) / Double(max(1, bytes.count))))
        let key = UInt8(truncatingIfNeeded: average)
        var out = Data([2, key, 4, 0, 0, 0])
        out.append(contentsOf: Insecure.MD5.hash(data: bytes + Data("Mlv1clt4.0".utf8)))
        out.append(contentsOf: bytes.map { $0 ^ key })
        return out
    }
    static func request(_ q: [String: Any], allowed: () -> Bool = { true }) -> [String: Any] {
        guard allowed() else { return ["error": "歌词请求已取消"] }
        guard let raw = q["url"] as? String, let url = URL(string: raw), url.user == nil, url.password == nil,
              url.scheme == "https" || (url.scheme == "http" && url.host == "search.crintsoft.com") else { return ["error": "歌词接口仅支持 HTTPS；MiniLyrics 使用限定的 HTTP 服务"] }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 10)
        request.httpMethod = q["method"] as? String ?? "GET"
        request.setValue("CloudMusicLyrics/1.0", forHTTPHeaderField: "User-Agent")
        if let headers = q["headers"] as? [String: String] { for (k, v) in headers { request.setValue(v, forHTTPHeaderField: k) } }
        if url.host == "music.163.com" { request.setValue("https://music.163.com", forHTTPHeaderField: "Referer") }
        if url.host == "c.y.qq.com" { request.setValue("https://y.qq.com", forHTTPHeaderField: "Referer") }
        if let body = q["bodyBase64"] as? String { request.httpBody = Data(base64Encoded: body) }
        else if let body = q["body"] as? String { request.httpBody = Data(body.utf8) }
        if q["miniPacket"] as? Bool == true, let value = q["body"] as? String, let bytes = Data(base64Encoded: value) {
            request.httpBody = packet(bytes); request.httpMethod = "POST"
            request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
            request.setValue("MiniLyrics 7.6.41 for Foobar2000", forHTTPHeaderField: "User-Agent")
        }
        let semaphore = DispatchSemaphore(value: 0)
        var answer: [String: Any] = ["error": "歌词联网超时"]
        let task = HTTPClient.shared.session.dataTask(with: request) { data, response, error in
            defer { semaphore.signal() }
            guard error == nil, let data, data.count <= 3 * 1024 * 1024 else { answer = ["error": "歌词联网失败或返回数据过大"]; return }
            var value: [String: Any] = ["status": (response as? HTTPURLResponse)?.statusCode ?? 0]
            if let object = try? JSONSerialization.jsonObject(with: data) { value["data"] = object }
            value["text"] = String(data: data, encoding: .utf8) ?? ""
            value["base64"] = data.base64EncodedString(); answer = value
        }
        task.resume()
        if semaphore.wait(timeout: .now() + 12) == .timedOut { task.cancel(); return ["error": "歌词联网超时"] }
        return answer
    }
    static func run(_ input: [String: Any], allowed: @escaping () -> Bool = { true }) -> [String: Any] {
        guard allowed() else { return ["error": "歌词请求已取消"] }
        guard let context = JSContext(), let runtimeURL = Bundle.main.url(forResource: "plugin-runtime", withExtension: "js", subdirectory: "Lyrics"),
              let runtime = try? String(contentsOf: runtimeURL, encoding: .utf8) else { return ["error": "JS 运行环境不可用"] }
        var count = 0
        let native: @convention(block) (String) -> String = { value in
            count += 1
            guard count <= 10, let data = value.data(using: .utf8), let q = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return json(["error": "请求次数过多或参数错误"]) }
            return json(request(q, allowed: allowed))
        }
        let crypto: @convention(block) (String) -> String = { value in
            guard let data = value.data(using: .utf8), let q = try? JSONSerialization.jsonObject(with: data) as? [String: String],
                  let bytes = Data(base64Encoded: q["data"] ?? "") else { return json(["error": "加密参数错误"]) }
            if q["op"] == "md5" { return json(["base64": Data(Insecure.MD5.hash(data: bytes)).base64EncodedString()]) }
            if q["op"] == "aes-ecb", let key = Data(base64Encoded: q["key"] ?? ""), [16, 24, 32].contains(key.count) {
                var buffer = [UInt8](repeating: 0, count: bytes.count + kCCBlockSizeAES128), used = 0
                let result = key.withUnsafeBytes { keyBytes in bytes.withUnsafeBytes { input in
                    CCCrypt(CCOperation(kCCEncrypt), CCAlgorithm(kCCAlgorithmAES), CCOptions(kCCOptionPKCS7Padding | kCCOptionECBMode), keyBytes.baseAddress, key.count, nil, input.baseAddress, bytes.count, &buffer, buffer.count, &used)
                } }
                if result == kCCSuccess { return json(["base64": Data(buffer.prefix(used)).base64EncodedString()]) }
            }
            return json(["error": "插件加密操作不受支持"])
        }
        context.setObject(native, forKeyedSubscript: "__nativeRequest" as NSString)
        context.setObject(crypto, forKeyedSubscript: "__nativeCrypto" as NSString)
        context.evaluateScript(runtime)
        context.evaluateScript("__runPlugin(" + json(input) + ")")
        for _ in 0..<20 {
            context.evaluateScript("void 0")
            if let value = context.objectForKeyedSubscript("__pluginResult"), !value.isNull, !value.isUndefined,
               let data = value.toString()?.data(using: .utf8), let result = try? JSONSerialization.jsonObject(with: data) as? [String: Any] { return result }
        }
        return ["error": "插件执行失败，请检查脚本"]
    }
}

@MainActor
final class LyricsBridge: NSObject, WKScriptMessageHandler, WKNavigationDelegate, UIDocumentPickerDelegate {
    weak var web: WKWebView?
    var plugins: [LyricsPlugin] = []
    var cache: [String: Any] = [:]
    var picking = ""
    var importKey = ""
    var ready = false
    var embedded = false
    var closed: () -> Void = {}
    private let activity = LyricsActivity()
    private var active = true
    private var clockTimer: Timer?
    func setActive(_ value: Bool) {
        if active != value, ready { web?.evaluateJavaScript("window.AVSubLyrics.setActive(\(value ? "true" : "false"))", completionHandler: nil) }
        active = value; activity.set(value)
        if value && clockTimer == nil {
            let timer=Timer(timeInterval:0.1,repeats:true) { [weak self] timer in
                MainActor.assumeIsolated {
                    guard let self else { timer.invalidate(); return }
                    self.snapshot()
                }
            }
            clockTimer=timer; RunLoop.main.add(timer,forMode:.common)
        } else if !value { clockTimer?.invalidate(); clockTimer=nil }
    }
    private let worker = DispatchQueue(label: "app.cloudmusic.lyrics", qos: .utility)
    private var folder: URL {
        let root = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("Lyrics", isDirectory: true)
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }
    private var cacheURL: URL {
        let key = Credentials.load().identity
        let hash = SHA256.hash(data: Data(key.utf8)).map { String(format: "%02x", $0) }.joined()
        return folder.appendingPathComponent(hash + ".json")
    }
    override init() {
        super.init()
        if let data = try? Data(contentsOf: folder.appendingPathComponent("plugins.json")), let saved = try? JSONDecoder().decode([LyricsPlugin].self, from: data) { plugins = saved }
        else {
            for (id, name) in [("kugou", "酷狗"), ("netease", "网易云"), ("qqmusic", "QQ 音乐"), ("minilyrics", "MiniLyrics")] {
                if let url = Bundle.main.url(forResource: "plugin-" + id, withExtension: "js", subdirectory: "Lyrics"), let source = try? String(contentsOf: url, encoding: .utf8) {
                    plugins.append(LyricsPlugin(id: "custom." + id, name: name, version: id == "netease" ? "1.1" : "1", enabled: true, source: source))
                }
            }
        }
        if let url=Bundle.main.url(forResource:"plugin-netease",withExtension:"js",subdirectory:"Lyrics"),let replacement=try? String(contentsOf:url,encoding:.utf8) {
            var changed=false
            for index in plugins.indices {
                let upgraded=LyricsPlugin.upgradedBundledSource(id:plugins[index].id,source:plugins[index].source,replacement:replacement)
                if upgraded != plugins[index].source { plugins[index].source=upgraded; plugins[index].version="1.1"; changed=true }
            }
            if changed { savePlugins() }
        }
        if let data = try? Data(contentsOf: cacheURL), let value = try? JSONSerialization.jsonObject(with: data) as? [String: Any] { cache = value }
    }
    private func savePlugins() { if let data = try? JSONEncoder().encode(plugins) { try? data.write(to: folder.appendingPathComponent("plugins.json"), options: .atomic) } }
    func call(_ method: String, _ value: Any = [:]) { guard ready, active else { return }; web?.evaluateJavaScript("window.AVSubLyrics." + method + "(" + LyricsNetwork.json(value) + ")", completionHandler: nil) }
    func sendPlugins() { call("plugins", plugins.map { ["id": $0.id, "name": $0.name, "version": $0.version, "enabled": $0.enabled] as [String: Any] }) }
    func snapshot() {
        guard let t = MusicPlayer.shared.current else { return }
        let p = MusicPlayer.shared
        let query=MusicQuery(t)
        call("update", ["trackID":p.sourceIdentity+"|"+t.key,"title": t.title, "artist": t.artist, "album": t.album,"queryTitle":query.title,"queryArtist":query.artist, "duration": p.duration, "elapsed": p.lyricsPosition, "playing": p.playing, "advancing": p.playing && !p.buffering] as [String: Any])
    }
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        ready = true
        if embedded { webView.evaluateJavaScript("document.body.classList.add('embedded')",completionHandler:nil) }
        #if DEBUG
        if IntegrationFixture.enabled,let track=MusicPlayer.shared.current {
            let value:[String:Any]=["title":track.title,"artist":track.artist,"album":track.album,"duration":MusicPlayer.shared.duration]
            let text:String
            if IntegrationFixture.scrollPreview {
                var lines:[String]=[]
                for index in 0..<32 {
                    let seconds:Int=index*2
                    lines.append(String(format:"[%02d:%02d]同步测试第%d行",seconds/60,seconds%60,index+1))
                }
                text=lines.joined(separator:"\n")
            } else { text="[00:00.00]这是一条同步歌词\n[00:00.50]歌词跟随歌曲进度\n[00:01.25]支持导入 LRC 与 JS 接口" }
            let fixture:[String:Any]=["text":text,"source":"界面测试样本","offset":0,"manual":true,"savedAt":Date().timeIntervalSince1970*1000]
            webView.evaluateJavaScript("window.AVSubLyrics.restoreCache({[window.LyricsCore.trackKey("+LyricsNetwork.json(value)+")]:"+LyricsNetwork.json(fixture)+"})",completionHandler:nil)
            sendPlugins(); snapshot(); return
        }
        #endif
        sendPlugins(); call("restoreCache", cache); snapshot()
    }
    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction, decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        decisionHandler(navigationAction.request.url?.isFileURL == true ? .allow : .cancel)
    }
    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        guard active else { return }
        guard let q = message.body as? [String: Any], let action = q["action"] as? String else { return }
        let player = MusicPlayer.shared
        switch action {
        case "close": closed()
        case "playPause": player.toggle()
        case "next": Task { await player.next() }
        case "previous": Task { await player.previous() }
        case "cache":
            if let key = q["key"] as? String, let value = q["record"] { cache[key] = value
                if let data = try? JSONSerialization.data(withJSONObject: cache) { try? data.write(to: cacheURL, options: .atomic) }
            }
        case "request":
            let rid = q["rid"] as? String ?? ""
            let activity = activity, ticket = activity.ticket()
            worker.async { var r = LyricsNetwork.request(q, allowed: { activity.allows(ticket) }); r["rid"] = rid; DispatchQueue.main.async { self.call("response", r) } }
        case "pluginRequest":
            let rid = q["rid"] as? String ?? ""
            guard let plugin = plugins.first(where: { $0.id == q["id"] as? String && $0.enabled }) else { call("response", ["rid": rid, "error": "插件已停用"]); return }
            var input = q; input["source"] = plugin.source
            let activity = activity, ticket = activity.ticket()
            worker.async { var r = LyricsNetwork.run(input, allowed: { activity.allows(ticket) }); r["rid"] = rid; DispatchQueue.main.async { self.call("response", r) } }
        case "plugins": sendPlugins()
        case "import": importKey = q["key"] as? String ?? ""; pick("lrc")
        case "importPlugin": pick("js")
        case "pluginToggle":
            if let i = plugins.firstIndex(where: { $0.id == q["id"] as? String }) { plugins[i].enabled.toggle(); savePlugins(); sendPlugins() }
        case "pluginRemove": plugins.removeAll { $0.id == q["id"] as? String }; savePlugins(); sendPlugins()
        case "pluginExport":
            if let plugin = plugins.first(where: { $0.id == q["id"] as? String }) {
                let file = FileManager.default.temporaryDirectory.appendingPathComponent(plugin.id + ".js")
                try? plugin.source.write(to: file, atomically: true, encoding: .utf8)
                let sheet = UIActivityViewController(activityItems: [file], applicationActivities: nil)
                sheet.popoverPresentationController?.sourceView = web
                presenter()?.present(sheet, animated: true)
            }
        default: break
        }
    }
    private func presenter() -> UIViewController? { var vc = web?.window?.rootViewController; while let next = vc?.presentedViewController { vc = next }; return vc }
    private func pick(_ kind: String) {
        picking = kind
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.item], asCopy: true); picker.delegate = self
        presenter()?.present(picker, animated: true)
    }
    func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) { call(picking == "js" ? "pluginImported" : "imported") }
    func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
        let method = picking == "js" ? "pluginImported" : "imported"
        guard let url = urls.first, let data = try? Data(contentsOf: url), data.count <= 2 * 1024 * 1024,
              let text = String(data: data, encoding: .utf8) ?? String(data: data, encoding: String.Encoding(rawValue: 0x80000632)) else { call(method, ["error": "文件过大或编码无法识别"]); return }
        if picking != "js" { call("imported", ["key": importKey, "text": text]); return }
        guard data.count <= 256 * 1024 else { call(method, ["error": "JS 文件不能超过 256 KB"]); return }
        worker.async {
            let result = LyricsNetwork.run(["operation": "validate", "source": text])
            DispatchQueue.main.async {
                if let d = result["data"] as? [String: Any], let id = d["id"] as? String, let name = d["name"] as? String {
                    self.plugins.removeAll { $0.id == id }; self.plugins.append(LyricsPlugin(id: id, name: name, version: d["version"] as? String ?? "1", enabled: true, source: text)); self.savePlugins(); self.sendPlugins()
                }
                self.call(method, result)
            }
        }
    }
}

struct LyricsView: View {
    @ObservedObject private var player = MusicPlayer.shared
    @Environment(\.scenePhase) private var phase
    @Environment(\.dismiss) private var dismiss
    var body: some View { LyricsWebView(active: phase == .active, revision: player.elapsed, close: { dismiss() },trackID:(player.current?.key ?? "")+"|\(player.duration)|\(player.playing)|\(player.buffering)").ignoresSafeArea(edges: .bottom) }
}
struct LyricsPanel: View {
    @ObservedObject private var player=MusicPlayer.shared
    @Environment(\.scenePhase) private var phase
    var close:()->Void
    var body:some View { LyricsWebView(active:phase == .active,revision:player.elapsed,close:close,embedded:true,trackID:(player.current?.key ?? "")+"|\(player.duration)|\(player.playing)|\(player.buffering)") }
}
struct LyricsWebView: UIViewRepresentable {
    var active: Bool
    var revision: Double
    var close: () -> Void
    var embedded=false
    var trackID=""
    func makeCoordinator() -> LyricsBridge { LyricsBridge() }
    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.userContentController.add(context.coordinator, name: "avsubLyrics")
        let web = WKWebView(frame: .zero, configuration: config)
        web.navigationDelegate = context.coordinator; context.coordinator.web = web; context.coordinator.closed = close; context.coordinator.embedded=embedded
        context.coordinator.setActive(active)
        if let url = Bundle.main.url(forResource: "index", withExtension: "html", subdirectory: "Lyrics") { web.loadFileURL(url, allowingReadAccessTo: url.deletingLastPathComponent()) }
        return web
    }
    func updateUIView(_ web: WKWebView, context: Context) { context.coordinator.setActive(active); if active { context.coordinator.snapshot() } }
    static func dismantleUIView(_ web: WKWebView, coordinator: LyricsBridge) { coordinator.setActive(false); coordinator.ready = false; web.configuration.userContentController.removeScriptMessageHandler(forName: "avsubLyrics"); web.stopLoading() }
}
