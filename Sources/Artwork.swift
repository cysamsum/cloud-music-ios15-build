import Foundation
import Combine
import UIKit
import ImageIO
import CryptoKit

struct MusicQuery {
    var title: String, artist: String, album: String
    init(_ track: Track) {
        title=track.title.replacingOccurrences(of: "(?i)\\.(mp3|flac|m4a|wav|aac|ogg|opus|ape|wma)$",with: "",options: .regularExpression)
            .replacingOccurrences(of: "^\\s*\\d{1,3}[\\s._-]+",with: "",options: .regularExpression).trimmingCharacters(in: .whitespacesAndNewlines)
        artist=track.artist.trimmingCharacters(in: .whitespacesAndNewlines); album=track.album
        if ["unknown","unknownartist","variousartists","未知","未知歌手","群星"].contains(MusicText.normal(artist)) { artist="" }
        if let split=title.range(of: "\\s*[-－–—]\\s*",options: .regularExpression) {
            let first=String(title[..<split.lowerBound]), last=String(title[split.upperBound...])
            if !first.isEmpty && !last.isEmpty && ((artist.isEmpty && first.count<=40) || MusicText.normal(first)==MusicText.normal(artist)) {
                if artist.isEmpty { artist=first }; title=last
            }
        }
    }
}
struct AlbumCandidate {
    var title: String, artist: String, album: String, albumID: String, songID: String, image: String
    var duration: Double
}
enum AlbumMatch {
    static func artistMatches(_ expected: String,_ actual: String) -> Bool {
        if expected.isEmpty { return true }
        let a=MusicText.normal(expected), b=MusicText.normal(actual)
        if a==b { return true }
        let bare=expected.replacingOccurrences(of: "[（(][^）)]*[）)]",with: "",options: .regularExpression)
        if !MusicText.normal(bare).isEmpty && MusicText.normal(bare)==b { return true }
        return expected.components(separatedBy: CharacterSet(charactersIn: "/、&,，;；")).contains { x in
            !MusicText.normal(x).isEmpty && actual.components(separatedBy: CharacterSet(charactersIn: "/、&,，;；")).contains { MusicText.normal(x)==MusicText.normal($0) }
        }
    }
    static func best(_ candidates: [AlbumCandidate],track: Track,byAlbum: Bool) -> AlbumCandidate? {
        let q=MusicQuery(track), title=MusicText.normal(q.title), album=MusicText.normal(q.album)
        if byAlbum && (album.isEmpty || (!q.artist.isEmpty && album==MusicText.normal(q.artist))) { return nil }
        let matches=candidates.filter { !$0.albumID.isEmpty && artistMatches(q.artist,$0.artist) && (byAlbum ? MusicText.normal($0.album)==album : MusicText.normal($0.title)==title) }
        func score(_ c: AlbumCandidate) -> Int {
            let exactAlbum = !album.isEmpty && MusicText.normal(c.album)==album
            let seconds=track.duration>0 && c.duration>0 ? abs(track.duration-c.duration) : 0
            return 100+(exactAlbum ? 70 : 0)+(!q.artist.isEmpty ? 40 : 0)+(seconds<=5 ? 20 : seconds>20 ? -30 : 0)
        }
        let ranked=matches.sorted { score($0)>score($1) }
        if q.artist.isEmpty {
            let exact=matches.filter { !album.isEmpty && MusicText.normal($0.album)==album }
            let peers=exact.isEmpty ? matches : exact
            if Set(peers.map { MusicText.normal($0.artist) }).count != 1 { return nil }
        }
        return ranked.first
    }
    static func candidates(_ root: [String: Any],byAlbum: Bool) -> [AlbumCandidate] {
        let result=root["result"] as? [String: Any] ?? [:]
        return Library.objects(result[byAlbum ? "albums" : "songs"]).compactMap { value in
            guard let album=byAlbum ? value : value["album"] as? [String: Any], let id=album["id"] else { return nil }
            let names=Library.objects(value["artists"]).compactMap { $0["name"] as? String }
            let artist=names.isEmpty ? (value["artist"] as? [String: Any])?["name"] as? String ?? "" : names.joined(separator: "/")
            let duration=((value["duration"] as? NSNumber)?.doubleValue ?? 0)/1000
            return AlbumCandidate(title:value["name"] as? String ?? "",artist:artist,album:album["name"] as? String ?? "",albumID:String(describing:id),songID:String(describing:value["id"] ?? ""),image:album["picUrl"] as? String ?? "",duration:duration)
        }
    }
    static func brainzCandidates(_ root:[String:Any],byAlbum:Bool) -> [AlbumCandidate] {
        Library.objects(root[byAlbum ? "releases":"recordings"]).flatMap { value -> [AlbumCandidate] in
            let artist = Library.objects(value["artist-credit"]).compactMap { credit in
                credit["name"] as? String ?? (credit["artist"] as? [String:Any])?["name"] as? String
            }.joined(separator:"/")
            let releases = byAlbum ? [value] : Library.objects(value["releases"])
            return releases.compactMap { release in
                guard let id = release["id"] as? String, let album = release["title"] as? String else { return nil }
                return AlbumCandidate(title:value["title"] as? String ?? "",artist:artist,album:album,albumID:id,songID:value["id"] as? String ?? "",image:"",duration:((value["length"] as? NSNumber)?.doubleValue ?? 0)/1000)
            }
        }
    }
}

struct AlbumArtwork { let image: UIImage; let source: String }
@MainActor final class ArtworkNetworkState: ObservableObject {
    static let shared = ArtworkNetworkState()
    @Published var paused = false
    @Published var playbackKey: String?
}
private enum ArtworkRequestScope {
    @TaskLocal static var playbackKey: String?
}
private final class ArtworkBox: NSObject { let result:AlbumArtwork; init(_ result:AlbumArtwork) { self.result = result } }
private actor ArtworkSlots {
    private var busy=0
    private var waiting:[CheckedContinuation<Void,Never>]=[]
    func enter() async { if busy<2 { busy+=1 } else { await withCheckedContinuation { waiting.append($0) } } }
    func leave() { if waiting.isEmpty { busy-=1 } else { waiting.removeFirst().resume() } }
}
actor ArtworkStore {
    static let shared=ArtworkStore()
    #if DEBUG
    private(set) var debugLoadCount=0
    private(set) var debugNetworkFetchCount=0
    #endif
    private let slots=ArtworkSlots()
    private var pending:[String:Task<AlbumArtwork?,Never>]=[:]
    private var pendingIdentity:[String:UUID]=[:]
    private let memory=NSCache<NSString,ArtworkBox>()
    private let root:URL
    private let session:URLSession
    private var nextBrainzRequest = Date.distantPast
    private var audioOwner: UUID?
    private var permittedPlaybackKey: String?
    func suspendForAudio(owner: UUID) {
        audioOwner = owner
        permittedPlaybackKey = nil
        for task in pending.values { task.cancel() }
    }
    func resumeAfterAudio(owner: UUID) {
        if audioOwner == owner { audioOwner = nil; permittedPlaybackKey = nil }
    }
    func allowPlaybackCover(owner: UUID, key: String?) {
        guard audioOwner == owner else { return }
        permittedPlaybackKey = key
        if key == nil { for task in pending.values { task.cancel() } }
    }
    private func mayUseNetwork(playbackKey: String?) -> Bool {
        audioOwner == nil || (playbackKey != nil && playbackKey == permittedPlaybackKey)
    }
    init(directory:URL? = nil, session:URLSession? = nil) {
        root=directory ?? FileManager.default.urls(for: .cachesDirectory,in: .userDomainMask)[0].appendingPathComponent("AlbumCovers",isDirectory:true)
        try? FileManager.default.createDirectory(at:root,withIntermediateDirectories:true)
        memory.totalCostLimit=12*1024*1024
        let config=URLSessionConfiguration.ephemeral; config.timeoutIntervalForRequest=6; config.timeoutIntervalForResource=15; config.urlCache=nil
        self.session=session ?? URLSession(configuration:config)
    }
    static func key(_ track:Track,server:Server,online:Bool = true) -> String {
        let text=["3",online ? "online":"server",server.identity,track.key,track.title,track.artist,track.album,track.cover].joined(separator:"|")
        return SHA256.hash(data:Data(text.utf8)).map { String(format:"%02x",$0) }.joined()
    }
    func load(_ track:Track,server:Server,online:Bool,force:Bool=false,allowNetwork:Bool=true,playback:Bool=false) async -> AlbumArtwork? {
        #if DEBUG
        debugLoadCount += 1
        #endif
        #if DEBUG
        if IntegrationFixture.enabled { return nil }
        #endif
        let online = online && track.kind == "song"
        let key=Self.key(track,server:server,online:online), file=root.appendingPathComponent(key+".jpg"), miss=root.appendingPathComponent(key+".miss"), meta=root.appendingPathComponent(key+".source")
        if force { memory.removeObject(forKey:key as NSString); try? FileManager.default.removeItem(at:file); try? FileManager.default.removeItem(at:miss); try? FileManager.default.removeItem(at:meta) }
        if let cached=memory.object(forKey:key as NSString) { return cached.result }
        if let data=try? Data(contentsOf:file), let image=Self.decode(data) {
            let result = AlbumArtwork(image:image,source:(try? String(contentsOf:meta,encoding:.utf8)) ?? "已缓存封面")
            memory.setObject(ArtworkBox(result),forKey:key as NSString,cost:512*512*4)
            try? FileManager.default.setAttributes([.modificationDate:Date()],ofItemAtPath:file.path)
            return result
        }
        let playbackKey = playback ? track.key : nil
        guard allowNetwork, mayUseNetwork(playbackKey: playbackKey), !Task.isCancelled else { return nil }
        let requestKey=key+(online ? ".online" : ".server")
        if let task=pending[requestKey], !task.isCancelled { return await task.value }
        if !force, let date=(try? miss.resourceValues(forKeys:[.contentModificationDateKey]))?.contentModificationDate, Date().timeIntervalSince(date)<3600 {
            return online ? await load(track,server:server,online:false,playback:playback) : nil
        }
        #if DEBUG
        debugNetworkFetchCount += 1
        #endif
        let task=Task {
            await slots.enter()
            let result = await ArtworkRequestScope.$playbackKey.withValue(playbackKey) {
                await fetch(track,server:server,online:online,force:force)
            }
            await slots.leave(); return result
        }
        let identity = UUID()
        pending[requestKey]=task; pendingIdentity[requestKey]=identity
        let result=await task.value
        if pendingIdentity[requestKey] == identity { pending[requestKey]=nil; pendingIdentity[requestKey]=nil }
        guard !task.isCancelled, !Task.isCancelled, mayUseNetwork(playbackKey: playbackKey) else { return nil }
        if let result, let data=result.image.jpegData(compressionQuality:0.88) {
            try? data.write(to:file,options:.atomic); try? FileManager.default.removeItem(at:miss)
            try? result.source.write(to:meta,atomically:true,encoding:.utf8)
            memory.setObject(ArtworkBox(result),forKey:key as NSString,cost:512*512*4)
        } else { try? Data().write(to:miss) }
        trim()
        if result == nil && online { return await load(track,server:server,online:false,playback:playback) }
        return result
    }
    private static func decode(_ data:Data) -> UIImage? {
        guard let source=CGImageSourceCreateWithData(data as CFData,nil), let props=CGImageSourceCopyPropertiesAtIndex(source,0,nil) as? [CFString:Any],
              let w=props[kCGImagePropertyPixelWidth] as? Int,let h=props[kCGImagePropertyPixelHeight] as? Int,w>0,h>0,w<=12000,h<=12000,
              let image=CGImageSourceCreateThumbnailAtIndex(source,0,[kCGImageSourceCreateThumbnailFromImageAlways:true,kCGImageSourceThumbnailMaxPixelSize:512,kCGImageSourceCreateThumbnailWithTransform:true] as CFDictionary) else { return nil }
        return UIImage(cgImage:image)
    }
    private func publicData(_ url:URL,limit:Int) async throws -> Data {
        try Task.checkCancellation()
        guard mayUseNetwork(playbackKey: ArtworkRequestScope.playbackKey) else { throw CancellationError() }
        guard url.scheme=="https",url.user==nil,url.password==nil else { throw MusicError("封面接口地址无效") }
        var request=URLRequest(url:url)
        if url.host?.hasSuffix("163.com") == true { request.setValue("https://music.163.com",forHTTPHeaderField:"Referer") }
        request.setValue("CloudMusicAI/1.2.2 (https://github.com/gdsamsum/cloud-music-siri-ios)",forHTTPHeaderField:"User-Agent")
        let (bytes,response)=try await session.bytes(for:request)
        guard (response as? HTTPURLResponse)?.statusCode==200,response.url?.scheme=="https",response.expectedContentLength<=Int64(limit) else { throw MusicError("封面请求失败") }
        var data=Data(); for try await byte in bytes { guard data.count<limit else { throw MusicError("封面数据过大") }; data.append(byte) }; return data
    }
    private func json(_ url:URL) async throws -> [String:Any] { (try JSONSerialization.jsonObject(with:await publicData(url,limit:2*1024*1024))) as? [String:Any] ?? [:] }
    private func search(_ track:Track,byAlbum:Bool) async throws -> AlbumCandidate? {
        let q=MusicQuery(track), name=byAlbum ? q.album:q.title
        guard !name.isEmpty else { return nil }
        if byAlbum && MusicText.normal(q.album)==MusicText.normal(q.artist) { return nil }
        var c=URLComponents(string:"https://music.163.com/api/search/get")!
        c.queryItems=[URLQueryItem(name:"s",value:MusicText.simplify(q.artist+" "+name)),URLQueryItem(name:"type",value:byAlbum ? "10":"1"),URLQueryItem(name:"limit",value:"20"),URLQueryItem(name:"offset",value:"0")]
        return AlbumMatch.best(AlbumMatch.candidates(try await json(c.url!),byAlbum:byAlbum),track:track,byAlbum:byAlbum)
    }
    private func fetch(_ track:Track,server:Server,online:Bool,force:Bool) async -> AlbumArtwork? {
        guard !Task.isCancelled, mayUseNetwork(playbackKey: ArtworkRequestScope.playbackKey) else { return nil }
        let library = server == Credentials.load() ? Library() : Library(server:server)
        if !online && !track.cover.isEmpty,
           let data=try? await library.coverData(track),let image=Self.decode(data) { return AlbumArtwork(image:image,source:"曲库服务器") }
        guard online,track.kind=="song" else { return nil }
        if let result = await netease(track) { return result }
        return await musicBrainz(track)
    }
    private func netease(_ track:Track) async -> AlbumArtwork? {
        var candidate=try? await search(track,byAlbum:true)
        if candidate==nil { candidate=try? await search(track,byAlbum:false) }
        guard let candidate else { return nil }
        var address=candidate.image
        if address.isEmpty {
            var detail=URLComponents(string:"https://music.163.com/api/song/detail")!
            detail.queryItems=[URLQueryItem(name:"id",value:candidate.songID),URLQueryItem(name:"ids",value:"[\(candidate.songID)]")]
            if let url=detail.url,let root=try? await json(url),let album=Library.objects(root["songs"]).first?["album"] as? [String:Any] { address=album["picUrl"] as? String ?? "" }
        }
        if address.hasPrefix("http://") { address="https://"+address.dropFirst(7) }
        guard var c=URLComponents(string:address),c.scheme=="https" else { return nil }
        var items=c.queryItems ?? []; items.append(URLQueryItem(name:"param",value:"512y512")); c.queryItems=items
        guard let url=c.url,let data=try? await publicData(url,limit:3*1024*1024),let image=Self.decode(data) else { return nil }
        PlaybackDiagnostics.shared.record("cover_matched",["provider":"netease","album":candidate.album,"track_id":PlaybackDiagnostics.identity(track.key)])
        return AlbumArtwork(image:image,source:"网易云音乐 · "+candidate.album)
    }
    private func musicBrainz(_ track:Track) async -> AlbumArtwork? {
        let q = MusicQuery(track)
        guard !q.artist.isEmpty else { return nil }
        for byAlbum in [true,false] {
            let name = byAlbum ? q.album : q.title
            if name.isEmpty || (byAlbum && MusicText.normal(name) == MusicText.normal(q.artist)) { continue }
            // Reserve a slot before suspending: the public service permits at most one request/second.
            let when = max(Date(),nextBrainzRequest); nextBrainzRequest = when.addingTimeInterval(1.1)
            let delay = when.timeIntervalSinceNow
            if delay > 0 { try? await Task.sleep(for:.seconds(delay)) }
            func literal(_ value:String) -> String { "\"" + value.replacingOccurrences(of:"\\",with:"\\\\").replacingOccurrences(of:"\"",with:"\\\"") + "\"" }
            var url = URLComponents(string:"https://musicbrainz.org/ws/2/" + (byAlbum ? "release/":"recording/"))!
            url.queryItems = [URLQueryItem(name:"query",value:(byAlbum ? "release:":"recording:") + literal(MusicText.simplify(name)) + " AND artist:" + literal(MusicText.simplify(q.artist))),URLQueryItem(name:"fmt",value:"json"),URLQueryItem(name:"limit",value:"20")]
            guard let root = try? await json(url.url!) else { continue }
            let candidates = AlbumMatch.brainzCandidates(root,byAlbum:byAlbum)
            // Try another matching release when an edition has no scanned front cover.
            var remaining = candidates
            for _ in 0..<3 {
                guard let best = AlbumMatch.best(remaining,track:track,byAlbum:byAlbum) else { break }
                remaining.removeAll { $0.albumID == best.albumID }
                guard UUID(uuidString:best.albumID) != nil, let cover = URL(string:"https://coverartarchive.org/release/\(best.albumID)/front-500"),
                      let bytes = try? await publicData(cover,limit:3*1024*1024), let image = Self.decode(bytes) else { continue }
                PlaybackDiagnostics.shared.record("cover_matched",["provider":"musicbrainz","album":best.album,"track_id":PlaybackDiagnostics.identity(track.key)])
                return AlbumArtwork(image:image,source:"MusicBrainz / Cover Art Archive · " + best.album)
            }
        }
        PlaybackDiagnostics.shared.record("cover_no_match",["title":q.title,"artist":q.artist,"album":q.album])
        return nil
    }
    private func trim() {
        let files=(try? FileManager.default.contentsOfDirectory(at:root,includingPropertiesForKeys:[.fileSizeKey,.contentModificationDateKey])) ?? []
        var used=files.reduce(0) { $0+((try? $1.resourceValues(forKeys:[.fileSizeKey]))?.fileSize ?? 0) }, count=files.count
        for file in files.sorted(by:{ ((try? $0.resourceValues(forKeys:[.contentModificationDateKey]))?.contentModificationDate ?? .distantPast)<((try? $1.resourceValues(forKeys:[.contentModificationDateKey]))?.contentModificationDate ?? .distantPast) }) where used>32*1024*1024 || count>600 {
            let size=(try? file.resourceValues(forKeys:[.fileSizeKey]))?.fileSize ?? 0
            if (try? FileManager.default.removeItem(at:file)) != nil { used-=size; count-=1 }
        }
    }
}
