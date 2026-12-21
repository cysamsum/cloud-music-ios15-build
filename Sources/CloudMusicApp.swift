import SwiftUI
import AVKit

@main
struct CloudMusicApp: App {
    init() {
        UserDefaults.standard.register(defaults: ["cacheMB": 512,"autoAlbumCover":true,"streamBitRate":320])
        CloudMusicShortcuts.updateAppShortcutParameters()
        PlaybackDiagnostics.shared.record("application_launch",RuntimeBuild.fields.merging(["podcast_metadata":RuntimeBuild.podcastMetadata]) { _,new in new })
    }
    var body: some Scene { WindowGroup { RootView() } }
}

struct RootView: View {
    @StateObject private var player = MusicPlayer.shared
    @State private var showPlayer = false
    @State private var serverRevision = 0
    @Environment(\.scenePhase) private var phase
    var body: some View {
        TabView {
            shell { LibraryHomeView() }.tabItem { Label("曲库", systemImage: "square.stack") }
            shell { SearchView() }.tabItem { Label("搜索", systemImage: "magnifyingglass") }
            shell { LibraryView(title: "播放列表", section: "playlists") }.tabItem { Label("列表", systemImage: "music.note.list") }
            shell { LibraryView(title: "电台", section: "radio") }.tabItem { Label("电台", systemImage: "radio") }
            shell {
                List {
                    Section("收听") { NavigationLink { LibraryView(title:"播客",section:"podcasts") } label: { Label("播客",systemImage:"mic") } }
                    Section("音乐设置") {
                        NavigationLink { EqualizerView() } label: { Label("均衡器与增益",systemImage:"slider.horizontal.3") }
                        NavigationLink { SettingsView(onChange:{serverRevision += 1}) } label: { Label("服务器与缓存",systemImage:"gearshape") }
                        NavigationLink { DiagnosticsView() } label: { Label("播放诊断与日志",systemImage:"waveform.path.ecg") }
                    }
                    Section { Text(RuntimeBuild.label).foregroundStyle(.secondary) }
                }.navigationTitle("更多")
            }.tabItem { Label("更多",systemImage:"ellipsis") }
        }
        .id(serverRevision)
        .tint(.mint)
        .onChange(of:player.presentationRequest) { _,_ in if player.current != nil && phase == .active { showPlayer=true } }
        .fullScreenCover(isPresented: $showPlayer) { NavigationStack { NowPlayingView() }.tint(.mint) }
        .task {
            #if DEBUG
            if IntegrationFixture.enabled && ProcessInfo.processInfo.arguments.contains("--preview-player") {
                try? await player.play([Track(IntegrationFixture.song)])
                player.pause(); player.seek(0.6); showPlayer=true
            }
            #endif
            // A developer launch can exercise the production player with this device's
            // existing credentials. Never prints server URLs, account names or songs.
            if let mode=ProcessInfo.processInfo.environment["CLOUDMUSIC_PLAYBACK_CHECK"] {
                do {
                    if mode=="radio",let station=try await Library().items("radio").first {
                        let (_,tracks)=try await Library().children(station); try await player.play(tracks)
                    } else if mode=="song" { try await player.restoreOrPlay() }
                    try await Task.sleep(for:.seconds(8))
                    NSLog("CloudMusicPlaybackCheck %@",LyricsNetwork.json(player.diagnosticSnapshot()))
                } catch { NSLog("CloudMusicPlaybackCheck %@",MusicPlayer.failure(error,stage:"检查失败")) }
            }
        }
    }
    private func shell<Content:View>(@ViewBuilder content:()->Content) -> some View {
        NavigationStack {
            content().safeAreaInset(edge:.bottom,spacing:0) {
                if let t=player.current {
                    HStack(spacing:12) {
                        Button { showPlayer=true } label: {
                            HStack(spacing:12) {
                                Artwork(track:t,onlineFallback:true).frame(width:44,height:44).clipShape(RoundedRectangle(cornerRadius:10))
                                VStack(alignment:.leading,spacing:3) { Text(t.title).font(.subheadline.bold()).lineLimit(1); Text(player.buffering ? "正在缓冲…":t.artist).font(.caption).foregroundStyle(.secondary).lineLimit(1) }.frame(maxWidth:.infinity,alignment:.leading)
                            }
                        }.buttonStyle(.plain).accessibilityIdentifier("player.open")
                        Button { player.toggle() } label: { Image(systemName:player.playing ? "pause.fill":"play.fill").frame(width:44,height:44) }.accessibilityLabel("播放或暂停")
                        Button { Task { await player.next() } } label: { Image(systemName:"forward.end.fill").frame(width:44,height:44) }.accessibilityLabel("下一首")
                    }.padding(12).background(.regularMaterial,in:RoundedRectangle(cornerRadius:18)).padding(.horizontal,12).padding(.vertical,6)
                }
            }
        }
    }
}

struct LibraryHomeView: View {
    var body: some View {
        List {
            Section("浏览音乐") {
                NavigationLink { LibraryView(title:"歌手",section:"artists") } label: { Label("歌手",systemImage:"person.2") }.accessibilityIdentifier("library.artists")
                NavigationLink { LibraryView(title:"文件夹",section:"folders") } label: { Label("文件夹",systemImage:"folder") }.accessibilityIdentifier("library.folders")
                NavigationLink { LibraryView(title:"播放列表",section:"playlists") } label: { Label("播放列表",systemImage:"music.note.list") }
                NavigationLink { FolderListsView() } label: { Label("文件夹生成的列表",systemImage:"folder.badge.gearshape") }.accessibilityIdentifier("library.folderLists")
                NavigationLink("收藏歌曲") { FavoritesView() }
                Button("随机播放") { Task { try? await MusicPlayer.shared.play(Library().random()) } }
            }
        }.navigationTitle("曲库")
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
    @State private var creating = false
    @State private var listName = ""
    @State private var recursive = true
    @State private var update:FolderPlaylistUpdate?
    @State private var message = ""
    @State private var managedFolder:FolderPlaylist?

    var body: some View {
        List {
            if loading { ProgressView("正在连接曲库…") }
            if !error.isEmpty { Text(error).foregroundStyle(.red) }
            if !message.isEmpty { Text(message).font(.caption).foregroundStyle(.secondary) }
            if section == "folders" {
                Button("随机播放") { Task { do { try await MusicPlayer.shared.play(Library().random()) } catch { if !OperationCancellation.contains(error) { self.error = error.localizedDescription } } } }
                NavigationLink("收藏歌曲") { FavoritesView() }
            }
            ForEach(items) { value in
                NavigationLink { LibraryView(title: value.title, item: value) } label: {
                    VStack(alignment:.leading) {
                        Label(value.title, systemImage: value.kind.contains("Playlist") || value.kind == "playlist" ? "music.note.list" : value.kind == "radio" ? "radio" : "folder")
                        if !value.subtitle.isEmpty { Text(value.subtitle).font(.caption).foregroundStyle(.secondary) }
                    }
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
        .task { if !loaded || section == "playlists" { await load() } }
        .refreshable { await load() }
        .toolbar {
            if let item, ["directory","folderRoot"].contains(item.kind) {
                Button("创建文件夹列表") { listName = title; creating = true }.disabled(loading).accessibilityIdentifier("folder.create")
            }
            if managedFolder != nil {
                Button("扫描文件夹更新") { Task { await scanUpdate() } }.disabled(loading).accessibilityIdentifier("folder.update")
            }
        }
        .sheet(isPresented:$creating) {
            NavigationStack {
                Form {
                    TextField("列表名称",text:$listName).accessibilityIdentifier("folder.name")
                    Toggle("包含子文件夹",isOn:$recursive)
                    Text("扫描目录里的 MP3 等音频，在服务器建立独立播放列表。之后手动扫描更新歌曲增减，其他设备刷新列表即可读取。音频文件保留。")
                }.navigationTitle("创建文件夹列表").toolbar {
                    ToolbarItem(placement:.cancellationAction) { Button("取消") { creating = false } }
                    ToolbarItem(placement:.confirmationAction) { Button("创建") { creating = false; Task { await createList() } }.disabled(listName.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty) }
                }
            }
        }
        .sheet(item:$update) { value in FolderUpdateView(update:value) { Task { await applyUpdate(value) } } }
    }
    private func play(_ index: Int) { Task { do { try await MusicPlayer.shared.play(tracks, at: index) } catch { if !OperationCancellation.contains(error) { self.error = error.localizedDescription } } } }
    private func load() async {
        guard !loading else { return }; loading = true; error = ""
        defer { loading = false; loaded = true }
        do {
            if let item {
                (items, tracks) = try await Library().children(item)
                if ["playlist","folderPlaylist"].contains(item.kind) { managedFolder = try await Library().folderPlaylist(item.id) }
            }
            else { items = try await Library().items(section) }
        } catch { if !OperationCancellation.contains(error) { self.error = error.localizedDescription } }
    }
    private func createList() async {
        guard let item else { return }; loading = true; error = ""
        defer { loading = false }
        do {
            let library = Library(), songs = try await library.folderSongs(item,recursive:recursive)
            let value = try await library.createFolderPlaylist(name:listName.trimmingCharacters(in:.whitespacesAndNewlines),folder:item,recursive:recursive,tracks:songs)
            message = "已创建服务器列表“\(value.name)”（\(songs.count) 首），其他设备刷新列表后可见"
            CloudMusicShortcuts.updateAppShortcutParameters()
        } catch { if !OperationCancellation.contains(error) { self.error = error.localizedDescription } }
    }
    private func scanUpdate() async {
        guard let item else { return }; loading = true; error = ""
        defer { loading = false }
        do {
            let library = Library()
            guard let saved = try await library.folderPlaylist(item.id) else { throw MusicError("服务器列表没有文件夹关联") }
            update = FolderPlaylistUpdate(before:saved,tracks:try await library.folderSongs(saved.folder,recursive:saved.recursive))
        } catch { if !OperationCancellation.contains(error) { self.error = error.localizedDescription } }
    }
    private func applyUpdate(_ value:FolderPlaylistUpdate) async {
        do {
            let saved = try await Library().replaceFolderPlaylist(value.before,tracks:value.tracks)
            tracks = MusicText.sortArtists(saved.tracks, name: \.title); update = nil
            managedFolder = saved
            message = "服务器已确认更新：新增 \(value.added.count) 首，移除 \(value.removed.count) 首"
        } catch { update = nil; self.error = error.localizedDescription }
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
            }.buttonStyle(.plain)
            if !error.isEmpty { Text(error).font(.caption).foregroundStyle(.secondary) }
        }
        .contextMenu {
            Button("下一首播放") { Task { do { try await MusicPlayer.shared.insert([track], next: true) } catch { if !OperationCancellation.contains(error) { self.error = error.localizedDescription } } } }
            Button("缓存到本机") { Task { do { try await AudioCache.shared.download(track, server: Credentials.load(), protect: MusicPlayer.shared.localURL); error = "已缓存" } catch { if !OperationCancellation.contains(error) { self.error = error.localizedDescription } } } }
        }
    }
}

struct Artwork: View {
    let track: Track
    var store=ArtworkStore.shared
    var onlineFallback=false
    var showSource=false
    var revision=0
    @AppStorage("autoAlbumCover") private var autoCover=true
    @State private var result:AlbumArtwork?
    @State private var displayedKey = ""
    @State private var appliedRevision = 0
    @ObservedObject private var network = ArtworkNetworkState.shared
    var body: some View {
        Group {
            if let result { Image(uiImage:result.image).resizable().scaledToFill() }
            else { placeholder }
        }.clipped().overlay(alignment:.bottom) {
            if showSource, let result { Text(result.source).font(.caption2).padding(6).background(.ultraThinMaterial,in:Capsule()).padding(8) }
        }.task(id:ArtworkStore.key(track,server:Credentials.load())+"|\(onlineFallback)|\(autoCover)|\(revision)|\(network.paused)|\(network.playbackKey ?? "")") {
            let key = ArtworkStore.key(track,server:Credentials.load())
            if displayedKey != key { result = nil; displayedKey = key }
            let force = revision > appliedRevision
            appliedRevision = revision
            // Browsing rows are cache-only, including server covers. Only the
            // selected track's mini/full player may initiate a cover request.
            let allowed = onlineFallback && (!network.paused || network.playbackKey == track.key)
            let loaded=await store.load(track,server:Credentials.load(),online:onlineFallback && autoCover,force:force,allowNetwork:allowed,playback:onlineFallback)
            if !Task.isCancelled, let loaded { result=loaded }
        }
    }
    private var placeholder: some View { ZStack { LinearGradient(colors: [.indigo.opacity(0.7), .purple.opacity(0.4)], startPoint: .topLeading, endPoint: .bottomTrailing); Image(systemName: "music.note").font(.largeTitle).foregroundStyle(.white) } }
}

struct FavoritesView: View {
    @State private var tracks: [Track] = []
    @State private var error = ""
    var body: some View {
        List {
            if !error.isEmpty { Text(error) }
            ForEach(Array(tracks.enumerated()), id: \.element.key) { i, t in TrackRow(track: t) { Task { do { try await MusicPlayer.shared.play(tracks, at: i) } catch { if !OperationCancellation.contains(error) { self.error = error.localizedDescription } } } } }
        }.navigationTitle("收藏歌曲").task { do { tracks = try await Library().favorites() } catch { if !OperationCancellation.contains(error) { self.error = error.localizedDescription } } }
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
                TrackRow(track: t) { Task { do { try await MusicPlayer.shared.play(tracks, at: i) } catch { if !OperationCancellation.contains(error) { self.error = error.localizedDescription } } } }
            }
        }.navigationTitle("搜索音乐").searchable(text: $query, prompt: "歌名或歌手，支持繁简体")
        .onSubmit(of: .search) {
            let mine = UUID(); request = mine
            Task {
                do { let result = try await Library().search(query); if request == mine { tracks = result; error = result.isEmpty ? "没有找到歌曲" : "" } }
                catch { if request == mine && !OperationCancellation.contains(error) { self.error = error.localizedDescription } }
            }
        }
    }
}

struct NowPlayingView: View {
    @ObservedObject private var player = MusicPlayer.shared
    @AppStorage("playerDisplay") private var display="cover"
    @State private var showQueue = false
    @State private var coverRevision=0
    @State private var seeking=false
    @State private var seekPosition:Double=0
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        ZStack {
            LinearGradient(colors:[Color(red:0.08,green:0.19,blue:0.21),Color(red:0.025,green:0.06,blue:0.09)],startPoint:.topLeading,endPoint:.bottomTrailing).ignoresSafeArea()
            if let t = player.current {
                VStack(spacing:16) {
                    Picker("播放页面",selection:$display) { Text("专辑封面").tag("cover"); Text("同步歌词").tag("lyrics") }.pickerStyle(.segmented).accessibilityIdentifier("player.display")
                    if display=="lyrics" {
                        HStack(spacing:14) {
                            Artwork(track:t,onlineFallback:true,revision:coverRevision).frame(width:64,height:64).clipShape(RoundedRectangle(cornerRadius:14))
                            songInfo(t,compact:true)
                        }
                        if t.kind=="radio" {
                            ContentUnavailableView("正在收听直播",systemImage:"radio",description:Text("直播电台没有固定的歌曲进度。切换到歌曲后可自动匹配同步歌词。"))
                        } else {
                            LyricsPanel { display="cover" }.clipShape(RoundedRectangle(cornerRadius:20)).accessibilityIdentifier("player.lyrics")
                        }
                    } else {
                        ScrollView(showsIndicators:false) {
                            VStack(spacing:22) {
                                Artwork(track:t,onlineFallback:true,showSource:true,revision:coverRevision).aspectRatio(1,contentMode:.fit)
                                    .clipShape(RoundedRectangle(cornerRadius:28)).shadow(color:.black.opacity(0.35),radius:22,y:12)
                                    .padding(.horizontal,8).padding(.top,14)
                                    .contextMenu { Button("重新匹配专辑封面") { coverRevision += 1 } }
                                songInfo(t,compact:false)
                            }.frame(maxWidth:520).frame(maxWidth:.infinity).padding(.bottom,24)
                        }.clipped()
                    }
                }.padding(.horizontal,24).padding(.top,12)
            } else { ContentUnavailableView("未播放", systemImage: "music.note", description: Text("在曲库选择歌曲或使用 Siri 点播")) }
        }.safeAreaInset(edge:.bottom,spacing:0) {
            if player.current != nil {
                transport.padding(.horizontal,28).padding(.vertical,12)
                    .background(Color(red:0.025,green:0.06,blue:0.09))
            }
        }
        .navigationTitle(player.current?.kind=="radio" ? "直播电台":"正在播放").navigationBarTitleDisplayMode(.inline).preferredColorScheme(.dark)
        .toolbar {
            ToolbarItem(placement:.topBarLeading) { Button { dismiss() } label: { Image(systemName:"chevron.down") }.accessibilityLabel("收起播放器") }
            ToolbarItem(placement:.topBarTrailing) { NavigationLink { EqualizerView() } label: { Image(systemName:"slider.horizontal.3") }.accessibilityLabel("均衡器与增益").accessibilityIdentifier("player.equalizer") }
            ToolbarItem(placement:.topBarTrailing) { NavigationLink { DiagnosticsView() } label: { Image(systemName:"waveform.path.ecg") }.accessibilityLabel("播放诊断").accessibilityIdentifier("player.diagnostics") }
        }
        .sheet(isPresented:$showQueue) {
            NavigationStack {
                List(Array(player.queue.enumerated()),id:\.offset) { i,t in TrackRow(track:t) { Task { do { try await player.play(player.queue,at:i) } catch { player.report(error) } } } }
                .navigationTitle("播放队列").toolbar { Button("完成") { showQueue=false } }
            }
        }
    }
    private func songInfo(_ t:Track,compact:Bool) -> some View {
        VStack(alignment:compact ? .leading:.center,spacing:7) {
            Text(t.title).font(compact ? .headline:.title2.bold()).lineLimit(2).multilineTextAlignment(compact ? .leading:.center)
            Text([t.artist,t.album].filter { !$0.isEmpty }.joined(separator:" · ")).font(.subheadline).foregroundStyle(.secondary).lineLimit(compact ? 1:2)
        }.frame(maxWidth:.infinity,alignment:compact ? .leading:.center)
    }
    private var transport:some View {
        VStack(spacing:12) {
            Text(player.playbackSourceDescription).font(.caption2).foregroundStyle(.secondary).accessibilityIdentifier("player.source")
            if !player.error.isEmpty {
                HStack {
                    Text(player.error).font(.caption).foregroundStyle(.red).lineLimit(3)
                    Button("重试") { Task { do { try await player.play(player.queue,at:player.index,resumeAt:player.elapsed) } catch { player.report(error) } } }
                }
            }
            if player.current?.kind != "radio" {
                Slider(value:Binding(get:{seeking ? seekPosition:min(player.elapsed,max(1,player.duration))},set:{seekPosition=$0}),in:0...max(1,player.duration),onEditingChanged:{ editing in
                    if editing { seekPosition=player.elapsed } else { player.seek(seekPosition) }; seeking=editing
                }).disabled(player.duration<=0).tint(.mint).accessibilityIdentifier("player.seek")
                HStack { Text(time(seeking ? seekPosition:player.elapsed)); Spacer(); Text(time(player.duration)) }.font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            } else { HStack(spacing:6) { Circle().fill(.red).frame(width:6,height:6); Text("LIVE · 网络直播").font(.caption.bold()) } }
            HStack(spacing:36) {
                Button { Task { await player.previous() } } label: { Image(systemName:"backward.end.fill").font(.title2).frame(width:48,height:52) }.accessibilityLabel("上一首")
                Button { player.toggle() } label: { ZStack {
                    Circle().fill(.mint).frame(width:72,height:72)
                    if player.buffering { ProgressView().tint(.black) }
                    else { Image(systemName:player.playing ? "pause.fill":"play.fill").font(.system(size:28,weight:.bold)).foregroundStyle(.black).offset(x:player.playing ? 0:2) }
                } }.accessibilityLabel(player.playing ? "暂停":"播放").accessibilityIdentifier("player.playPause")
                Button { Task { await player.next() } } label: { Image(systemName:"forward.end.fill").font(.title2).frame(width:48,height:52) }.accessibilityLabel("下一首")
            }.foregroundStyle(.white)
            HStack {
                Button { player.shuffle.toggle() } label: { Image(systemName:"shuffle").foregroundStyle(player.shuffle ? Color.mint:Color.secondary).frame(width:44,height:40) }.accessibilityLabel("随机播放")
                Spacer()
                Button { showQueue=true } label: { Label("队列 · \(player.queue.count)",systemImage:"list.bullet") }.font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button { player.repeatQueue.toggle() } label: { Image(systemName:"repeat").foregroundStyle(player.repeatQueue ? Color.mint:Color.secondary).frame(width:44,height:40) }.accessibilityLabel("循环播放")
            }
        }
    }
    private func time(_ seconds: Double) -> String { let n = Int(max(0, seconds)); return String(format: "%d:%02d", n / 60, n % 60) }
}

struct SettingsView: View {
    var onChange: () -> Void
    @ObservedObject private var player = MusicPlayer.shared
    @State private var configuration = Credentials.loadConfiguration()
    @ObservedObject private var connection = ServerConnectionStatus.shared
    @State private var status = ""
    @State private var connectingIndex: Int?
    @State private var usage: Int64 = 0
    @AppStorage("cacheMB") private var cacheMB = 512
    @AppStorage("autoAlbumCover") private var autoCover=true
    @AppStorage("streamBitRate") private var streamBitRate=320
    var body: some View {
        Form {
            Section("音乐服务器 · 三个入口") {
                TextField("用户名（三个入口共用）", text: $configuration.primary.username).textInputAutocapitalization(.never).autocorrectionDisabled()
                SecureField("密码（三个入口共用）", text: $configuration.primary.password)
                TextField("主服务器地址", text: $configuration.primary.address).textInputAutocapitalization(.never).autocorrectionDisabled().keyboardType(.URL).accessibilityIdentifier("server.primary")
                connectionButton(0)
                TextField("备用服务器 1 地址（可留空）", text: $configuration.backup1).textInputAutocapitalization(.never).autocorrectionDisabled().keyboardType(.URL).accessibilityIdentifier("server.backup1")
                connectionButton(1)
                TextField("备用服务器 2 地址（可留空）", text: $configuration.backup2).textInputAutocapitalization(.never).autocorrectionDisabled().keyboardType(.URL).accessibilityIdentifier("server.backup2")
                connectionButton(2)
                Toggle("自动切换到备用服务器",isOn:$configuration.automaticFailover).accessibilityIdentifier("server.failover")
                Text("点击各入口下方的“保存并连接”可切换服务器，选择会保留到下次启动。各入口共用账号；自动切换仅适用于同一曲库的多个入口。")
                    .font(.caption).foregroundStyle(.secondary)
                Label("当前连接：\(connection.name)",systemImage:"network")
                if !status.isEmpty { Text(status).foregroundStyle(.secondary) }
            }.disabled(connectingIndex != nil)
            Section("服务器转码 · MP3") {
                Picker("最高码率",selection:$streamBitRate) {
                    ForEach([64,96,128,160,192,256,320],id:\.self) { value in Text("\(value) kbps").tag(value) }
                }
                Text("歌曲和播客统一请求服务器转为 MP3，FLAC、APE 等无需在 iPhone 上直接解码。转码器由 Subsonic 服务器提供。直播电台使用服务器保存的直播地址。")
                    .font(.caption).foregroundStyle(.secondary)
                Text("码率影响新播放或下载的音频；已下载的缓存保留原码率。").font(.caption).foregroundStyle(.secondary)
            }
            Section("本地音频缓存") {
                Picker("大小上限", selection: $cacheMB) {
                    Text("关闭").tag(0); Text("64 MB").tag(64); Text("128 MB").tag(128); Text("256 MB").tag(256); Text("512 MB").tag(512); Text("1 GB").tag(1024); Text("2 GB").tag(2048)
                }.onChange(of: cacheMB) { _, _ in Task { do { try await AudioCache.shared.trim(protect: MusicPlayer.shared.localURL); usage = await AudioCache.shared.usage() } catch { status = error.localizedDescription } } }
                Text("已使用 \(ByteCountFormatter.string(fromByteCount:usage,countStyle:.file))（\(usage) 字节）；播放歌曲会自动缓存，长按播客可下载；超过上限清理最早使用的文件。")
                Text(player.cacheStatus).font(.caption).foregroundStyle(.secondary)
                Text("关闭表示不保留离线缓存。歌曲先完整缓冲到临时文件再播放，单首上限 64 MB，只预取下一首，换歌或停止后清理；电台保持直播。").font(.caption).foregroundStyle(.secondary)
                Button("清理缓存") { Task { do { try await AudioCache.shared.clear(protect: MusicPlayer.shared.localURL); usage = await AudioCache.shared.usage() } catch { status = error.localizedDescription } } }
            }
            Section("封面与音效") {
                Toggle("自动查找专辑封面",isOn:$autoCover)
                Text("优先使用曲库封面；正在播放的歌曲缺少封面时，按歌手和专辑／歌名联网匹配。封面缓存上限 32 MB。")
                    .font(.caption).foregroundStyle(.secondary)
                NavigationLink("均衡器与播放增益") { EqualizerView() }
            }
            Section("Siri") {
                Text("先连接服务器，然后说：Siri，用云音乐 AI 播放张学友的吻别。")
                Text("Siri 音频接口由系统解析请求；服务器无法匹配或有多个版本时需要选择结果。")
                Text("新应用与旧云音乐独立，需重新填写服务器。凭据保存在本机钥匙串。")
            }
            Section("播放诊断") { NavigationLink("版本核对、播放日志与捷径动作") { DiagnosticsView() } }
            Section("开源组件") {
                Link("StreamingKit",destination:URL(string:"https://github.com/tumtumtum/StreamingKit")!)
                Text("This product includes software developed by Thong Nguyen (tumtumtum@gmail.com)").font(.caption)
            }
            Section("关于") { Text(RuntimeBuild.label + "\nSubsonic / OpenSubsonic 音乐播放器") }
        }.navigationTitle("设置").task(id: player.cacheRevision) { usage = await AudioCache.shared.usage() }
    }
    private func connectionButton(_ index: Int) -> some View {
        Button(connectingIndex == index ? "正在连接…" : "保存并连接") {
            var selected = configuration; selected.preferredIndex = index
            connectingIndex = index; status = "正在测试\(ServerConfiguration.name(index))…"
            Task {
                defer { connectingIndex = nil }
                do {
                    selected = try selected.normalized()
                    // Test exactly the tapped endpoint; automatic failover must not
                    // make an unreachable selection appear to have connected.
                    _ = try await Library(server:selected.preferredServer).api("ping")
                    try Credentials.save(selected)
                    player.stop(); configuration = selected
                    await ServerRouter.shared.select(configuration:selected)
                    status = "已保存并连接：\(connection.name)"; onChange()
                } catch { status = "连接失败，未切换服务器：\(error.localizedDescription)" }
            }
        }
        .accessibilityLabel("保存并连接\(ServerConfiguration.name(index))")
        .accessibilityIdentifier(index == 0 ? "server.connect.primary" : "server.connect.backup\(index)")
    }
}
