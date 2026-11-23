import SwiftUI
import Foundation

/// The legacy build has no linkage to AppIntents or MediaIntents.
struct CompatibleNavigation<Content:View>:View {
    private let content:Content
    init(@ViewBuilder content:()->Content) { self.content = content() }
    var body:some View { NavigationView { content }.navigationViewStyle(.stack) }
}
struct CompatibleEmptyState:View {
    let title:LocalizedStringKey
    let systemImage:String
    let description:Text
    init(_ title:LocalizedStringKey,systemImage:String,description:Text) {
        self.title=title; self.systemImage=systemImage; self.description=description
    }
    var body:some View {
        VStack(spacing:14) {
            Image(systemName:systemImage).font(.system(size:44)).foregroundStyle(.secondary)
            Text(title).font(.title2.bold())
            description.font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.center)
        }.padding(24).frame(maxWidth:.infinity,maxHeight:.infinity)
    }
}
#if LEGACY_IOS15
enum CloudMusicShortcuts { static func updateAppShortcutParameters() {} }
// Plain catalog values keep the tested queue/search logic without new system frameworks.
struct SongEntity { let id:String; let title:String; init(_ track:Track) { id=track.id; title=track.title } }
struct ArtistEntity { let id:String; let name:String }
struct AlbumEntity { let id:String; let title:String }
struct PlaylistEntity { let id:String; let title:String }
struct RadioEntity { let id:String; let title:String }
struct PodcastShowEntity { let id:String; let title:String; init(_ show:CatalogPodcastShow) { id=show.id; title=show.title } }
struct PodcastEpisodeEntity { let id:String; let title:String; init(_ episode:CatalogPodcastEpisode) { id=episode.id; title=episode.track.title } }
enum AudioEntity {
    case song(SongEntity),artist(ArtistEntity),album(AlbumEntity),playlist(PlaylistEntity),liveRadioStation(RadioEntity)
    case podcastShow(PodcastShowEntity),podcastEpisode(PodcastEpisodeEntity)
}
#endif
