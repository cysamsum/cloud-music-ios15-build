import SwiftUI
import AVKit

@main
struct CloudMusicApp: App {
    init() {
        UserDefaults.standard.register(defaults: ["cacheMB": 512])
        CloudMusicShortcuts.updateAppShortcutParameters()
    }
    var body: some Scene { WindowGroup { RootView() } }
}

struct RootView: View {
    @StateObject private var player = MusicPlayer.shared
    @State private var showPlayer = false
    @State private var serverRevision = 0
    var body: some View {
        TabView {
            NavigationStack { LibraryView(title: "曲库", section: "folders") }.tabItem { Label("曲库", systemImage: "square.stack") }
            NavigationStack { SearchView() }.tabItem { Label("搜索", systemImage: "magnifyingglass") }
            NavigationStack { LibraryView(title: "播放列表", section: "playlists") }.tabItem { Label("列表", systemImage: "music.note.list") }
            NavigationStack { LibraryView(title: "电台", section: "radio") }.tabItem { Label("电台", systemImage: "radio") }
            NavigationStack { LibraryView(title: "播客", section: "podcasts") }.tabItem { Label("播客", systemImage: "mic") }
            NavigationStack { SettingsView(onChange: { serverRevision += 1 }) }.tabItem { Label("设置", systemImage: "gearshape") }
        }
        .id(serverRevision)
        .tint(.indigo)
        .safeAreaInset(edge: .bottom) {
            if let t = player.current {
                HStack {
                    Button { showPlayer = true } label: { VStack(alignment: .leading) { Text(t.title).lineLimit(1); Text(t.artist).font(.caption).foregroundStyle(.secondary) }.frame(maxWidth: .infinity, alignment: .leading) }
                    Button { player.toggle() } label: { Image(systemName: player.playing ? "pause.fill" : "play.fill").padding() }
                    Button { Task { await player.next() } } label: { Image(systemName: "forward.end.fill").padding() }
                }.padding(.horizontal).background(.regularMaterial)
            }
        }
        .sheet(isPresented: $showPlayer) { NavigationStack { NowPlayingView() } }
    }
}

struct LibraryView: View {
    let title: String
    var section: String = ""
    var item: LibraryItem? = nil
    @State private var items: [LibraryItem] = []
    @State private var tracks: [Track] = []
    @State private var loading = false
    @State private var error = ""
    @State private var loaded = false

    var body: some View {
        List {
            if loading { ProgressView("正在连接曲库…") }
            if !error.isEmpty { Text(error).foregroundStyle(.red) }
            if section == "folders" {
                Button("随机播放") { Task { do { try await MusicPlayer.shared.play(Library().random()) } catch { self.error = error.localizedDescription } } }
                NavigationLink("收藏歌曲") { FavoritesView() }
            }
            ForEach(items) { value in
                NavigationLink { LibraryView(title: value.title, item: value) } label: {
                    Label(value.title, systemImage: value.kind == "playlist" ? "music.note.list" : "folder")
                }
            }
            if !tracks.isEmpty {
                Button("播放全部 · \(tracks.count) 首") { play(0) }
                ForEach(Array(tracks.enumerated()), id: \.element.key) { index, track in
                    TrackRow(track: track) { play(index) }
                }
            }
            if loaded && !loading && error.isEmpty && items.isEmpty && tracks.isEmpty { Text("这里还没有音频内容").foregroundStyle(.secondary) }
        }
        .navigationTitle(title)
        .task { if !loaded { await load() } }
        .refreshable { await load() }
    }
    private func play(_ index: Int) { Task { do { try await MusicPlayer.shared.play(tracks, at: index) } catch { self.error = error.localizedDescription } } }
    private func load() async {
        guard !loading else { return }; loading = true; error = ""
        defer { loading = false; loaded = true }
        do {
            if let item { (items, tracks) = try await Library().children(item) }
            else { items = try await Library().items(section) }
        } catch { self.error = error.localizedDescription }
    }
}

struct TrackRow: View {
    let track: Track
    let play: () -> Void
    @State private var error = ""
    var body: some View {
        VStack(alignment: .leading) {
            Button(action: play) {
                HStack {
                    Artwork(track: track).frame(width: 46, height: 46).clipShape(RoundedRectangle(cornerRadius: 8))
                    VStack(alignment: .leading) { Text(track.title).foregroundStyle(.primary); Text([track.artist, track.album].filter { !$0.isEmpty }.joined(separator: " · ")).font(.caption).foregroundStyle(.secondary) }
                }
            }
            if !error.isEmpty { Text(error).font(.caption).foregroundStyle(.secondary) }
        }
        .contextMenu {
            Button("下一首播放") { Task { do { try await MusicPlayer.shared.insert([track], next: true) } catch { self.error = error.localizedDescription } } }
            Button("缓存到本机") { Task { do { try await AudioCache.shared.download(track, server: Credentials.load(), protect: MusicPlayer.shared.localURL); error = "已缓存" } catch { self.error = error.localizedDescription } } }
        }
    }
}

struct Artwork: View {
    let track: Track
    var body: some View {
        Group {
            if !track.cover.isEmpty, let url = try? Credentials.load().url("getCoverArt", ["id": track.cover, "size": "500"]) {
                AsyncImage(url: url) { image in image.resizable().scaledToFill() } placeholder: { placeholder }
            } else { placeholder }
        }.clipped()
    }
    private var placeholder: some View { ZStack { LinearGradient(colors: [.indigo.opacity(0.7), .purple.opacity(0.4)], startPoint: .topLeading, endPoint: .bottomTrailing); Image(systemName: "music.note").font(.largeTitle).foregroundStyle(.white) } }
}

struct FavoritesView: View {
    @State private var tracks: [Track] = []
    @State private var error = ""
    var body: some View {
        List {
            if !error.isEmpty { Text(error) }
            ForEach(Array(tracks.enumerated()), id: \.element.key) { i, t in TrackRow(track: t) { Task { do { try await MusicPlayer.shared.play(tracks, at: i) } catch { self.error = error.localizedDescription } } } }
        }.navigationTitle("收藏歌曲").task { do { tracks = try await Library().favorites() } catch { self.error = error.localizedDescription } }
    }
}

struct SearchView: View {
    @State private var query = ""
    @State private var tracks: [Track] = []
    @State private var error = ""
    @State private var request = UUID()
    var body: some View {
        List {
            if !error.isEmpty { Text(error).foregroundStyle(.secondary) }
            ForEach(Array(tracks.enumerated()), id: \.element.key) { i, t in
                TrackRow(track: t) { Task { do { try await MusicPlayer.shared.play(tracks, at: i) } catch { self.error = error.localizedDescription } } }
            }
        }.navigationTitle("搜索音乐").searchable(text: $query, prompt: "歌名或歌手，支持繁简体")
        .onSubmit(of: .search) {
            let mine = UUID(); request = mine
            Task {
                do { let result = try await Library().search(query); if request == mine { tracks = result; error = result.isEmpty ? "没有找到歌曲" : "" } }
                catch { if request == mine { self.error = error.localizedDescription } }
            }
        }
    }
}

struct NowPlayingView: View {
    @ObservedObject private var player = MusicPlayer.shared
    @State private var showLyrics = false
    @State private var showQueue = false
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        ScrollView {
            if let t = player.current {
                VStack(spacing: 22) {
                    Artwork(track: t).aspectRatio(1, contentMode: .fit).clipShape(RoundedRectangle(cornerRadius: 24))
                    Text(t.title).font(.title2.bold()).multilineTextAlignment(.center)
                    Text([t.artist, t.album].filter { !$0.isEmpty }.joined(separator: " · ")).foregroundStyle(.secondary)
                    if t.duration > 0 { Slider(value: Binding(get: { min(player.elapsed, t.duration) }, set: { player.seek($0) }), in: 0...max(t.duration, 1)) }
                    HStack { Text(time(player.elapsed)); Spacer(); Text(time(t.duration)) }.font(.caption.monospacedDigit())
                    HStack(spacing: 42) {
                        Button { Task { await player.previous() } } label: { Image(systemName: "backward.end.fill") }
                        Button { player.toggle() } label: { Image(systemName: player.playing ? "pause.circle.fill" : "play.circle.fill").font(.system(size: 64)) }
                        Button { Task { await player.next() } } label: { Image(systemName: "forward.end.fill") }
                    }.font(.title)
                    HStack {
                        Button("歌词", systemImage: "quote.bubble") { showLyrics = true }
                        Spacer()
                        Button("队列", systemImage: "list.bullet") { showQueue = true }
                    }
                    Toggle("随机播放", isOn: $player.shuffle)
                    Toggle("循环队列", isOn: $player.repeatQueue)
                    if !player.error.isEmpty { Text(player.error).foregroundStyle(.red) }
                }.padding(24)
            } else { ContentUnavailableView("未播放", systemImage: "music.note", description: Text("在曲库选择歌曲或使用 Siri 点播")) }
        }.navigationTitle("正在播放").navigationBarTitleDisplayMode(.inline)
        .toolbar { Button("完成") { dismiss() } }
        .sheet(isPresented: $showLyrics) { LyricsView() }
        .sheet(isPresented: $showQueue) { NavigationStack { List(Array(player.queue.enumerated()), id: \.offset) { i, t in TrackRow(track: t) { Task { try? await player.play(player.queue, at: i) } } }.navigationTitle("播放队列") } }
    }
    private func time(_ seconds: Double) -> String { let n = Int(max(0, seconds)); return String(format: "%d:%02d", n / 60, n % 60) }
}

struct SettingsView: View {
    var onChange: () -> Void
    @State private var server = Credentials.load()
    @State private var status = ""
    @State private var busy = false
    @State private var usage: Int64 = 0
    @AppStorage("cacheMB") private var cacheMB = 512
    var body: some View {
        Form {
            Section("音乐服务器") {
                TextField("https://服务器:端口", text: $server.address).textInputAutocapitalization(.never).autocorrectionDisabled().keyboardType(.URL)
                TextField("用户名", text: $server.username).textInputAutocapitalization(.never).autocorrectionDisabled()
                SecureField("密码", text: $server.password)
                Button(busy ? "正在连接…" : "保存并连接") {
                    busy = true
                    Task {
                        defer { busy = false }
                        do {
                            server.address = try Server.normalize(server.address)
                            _ = try await Library(server: server).api("ping")
                            MusicPlayer.shared.stop(); try Credentials.save(server); status = "已连接曲库"; onChange()
                        } catch { status = error.localizedDescription }
                    }
                }.disabled(busy)
                if !status.isEmpty { Text(status).foregroundStyle(.secondary) }
            }
            Section("本地音频缓存") {
                Picker("大小上限", selection: $cacheMB) {
                    Text("关闭").tag(0); Text("256 MB").tag(256); Text("512 MB").tag(512); Text("1 GB").tag(1024); Text("2 GB").tag(2048)
                }.onChange(of: cacheMB) { _, _ in Task { do { try await AudioCache.shared.trim(protect: MusicPlayer.shared.localURL); usage = await AudioCache.shared.usage() } catch { status = error.localizedDescription } } }
                Text("已使用 \(usage / 1024 / 1024) MB；长按歌曲可缓存，超过上限自动清理最早使用的文件。")
                Button("清理缓存") { Task { do { try await AudioCache.shared.clear(protect: MusicPlayer.shared.localURL); usage = await AudioCache.shared.usage() } catch { status = error.localizedDescription } } }
            }
            Section("Siri") {
                Text("先连接服务器，然后说：Siri，用云音乐 AI 播放张学友的吻别。")
                Text("Siri 音频接口由系统解析请求；服务器无法匹配或有多个版本时需要选择结果。")
                Text("新应用与旧云音乐独立，需重新填写服务器。凭据保存在本机钥匙串。")
            }
            Section("关于") { Text("云音乐 AI · 1.0\nSubsonic / OpenSubsonic 音乐播放器") }
        }.navigationTitle("设置").task { usage = await AudioCache.shared.usage() }
    }
}
