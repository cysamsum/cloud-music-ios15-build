import XCTest
import AVFoundation
import JavaScriptCore
@testable import CloudMusicAI

final class PlaybackTests:XCTestCase {
    func testPlaybackCategoryConfigurationDoesNotThrowParameterError() throws {
        try PlaybackAudioSession.configure()
        XCTAssertEqual(AVAudioSession.sharedInstance().category,.playback)
        XCTAssertEqual(AVAudioSession.sharedInstance().mode,.default)
    }
    func testSongTitlePrefixIsRemovedWithoutChangingDisplayMetadata() {
        let track=Track(["id":"x","title":"01. Mariah Carey-Always Be My Baby.mp3","artist":"Mariah Carey","album":"Daydream"])
        let query=MusicQuery(track)
        XCTAssertEqual(query.title,"Always Be My Baby"); XCTAssertEqual(query.artist,"Mariah Carey")
        XCTAssertEqual(track.title,"01. Mariah Carey-Always Be My Baby.mp3")
    }
    func testLosslessSourcesRequestServerMP3TranscodingAndChosenBitrate() throws {
        let library=Library(server:Server(address:"https://example.org/music",username:"u",password:"not-sent"))
        for title in ["原始音乐.flac","原始音乐.ape"] {
            let url=try library.stream(Track(["id":"lossless-42","title":title]),bitRate:192)
            let params=try XCTUnwrap(URLComponents(url:url,resolvingAgainstBaseURL:false)?.queryItems)
            XCTAssertEqual(params.first { $0.name=="format" }?.value,"mp3")
            XCTAssertEqual(params.first { $0.name=="maxBitRate" }?.value,"192")
            XCTAssertEqual(params.first { $0.name=="id" }?.value,"lossless-42")
            XCTAssertEqual(url.path,"/music/rest/stream.view")
        }
    }
    func testTraditionalAlbumMatchAndArtistAmbiguity() {
        let track=Track(["id":"x","title":"張學友-吻別","artist":"張學友","album":"吻別","duration":245])
        let correct=AlbumCandidate(title:"吻别",artist:"张学友",album:"吻别",albumID:"1",songID:"2",image:"",duration:245)
        let wrong=AlbumCandidate(title:"吻别",artist:"王力宏",album:"另一个版本",albumID:"3",songID:"4",image:"",duration:245)
        XCTAssertEqual(AlbumMatch.best([wrong,correct],track:track,byAlbum:true)?.albumID,"1")
        XCTAssertEqual(AlbumMatch.best([wrong,correct],track:track,byAlbum:false)?.albumID,"1")
        let ambiguous=Track(["id":"y","title":"吻別","duration":245])
        XCTAssertNil(AlbumMatch.best([wrong,correct],track:ambiguous,byAlbum:false))
    }
    func testVersionedSongCannotUseStudioAlbumByTitleOnly() {
        let track=Track(["id":"x","title":"吻別 (Live)","artist":"張學友"])
        let studio=AlbumCandidate(title:"吻别",artist:"张学友",album:"吻别",albumID:"1",songID:"2",image:"",duration:245)
        XCTAssertNil(AlbumMatch.best([studio],track:track,byAlbum:false))
    }
    func testNativeLyricsQueryPreservesDisplayAndUsesCleanedTraditionalTitle() throws {
        let context=try XCTUnwrap(JSContext())
        for name in ["music-text","lyrics-core"] {
            let url=try XCTUnwrap(Bundle.main.url(forResource:name,withExtension:"js",subdirectory:"Lyrics"))
            context.evaluateScript(try String(contentsOf:url,encoding:.utf8))
        }
        let value=context.evaluateScript("LyricsCore.searchTrack({title:'張學友-吻別',artist:'張學友',queryTitle:'吻別',queryArtist:'張學友',duration:245})")
        XCTAssertEqual(value?.forProperty("title")?.toString(),"吻别")
        XCTAssertEqual(value?.forProperty("artist")?.toString(),"张学友")
        XCTAssertEqual(value?.forProperty("originalTitle")?.toString(),"張學友-吻別")
    }
    func testEqualizerFlatBypassAndGainOperateOnPCM() throws {
        let dsp=try XCTUnwrap(CMEQCreate(48000,2)); defer { CMEQDestroy(dsp) }
        let zero=[Float](repeating:0,count:10)
        CMEQConfigure(dsp,false,zero,0)
        var samples:[Float]=[0.99,-1,0.3,0.4]
        CMEQProcessInterleaved(dsp,&samples,2,2)
        XCTAssertEqual(samples,[0.99,-1,0.3,0.4])
        CMEQConfigure(dsp,false,zero,6)
        XCTAssertEqual(CMEQSample(dsp,0,0.1),0.199526,accuracy:0.00001)
    }
    func testEqualizerCutsSelectedFrequencyAndKeepsChannelsIndependent() throws {
        let dsp=try XCTUnwrap(CMEQCreate(48000,2)); defer { CMEQDestroy(dsp) }
        var bands=[Float](repeating:0,count:10); bands[5] = -12
        CMEQConfigure(dsp,true,bands,0)
        var energy=0.0
        for n in 0..<48000 {
            let input=Float(0.1*sin(2*Double.pi*1000*Double(n)/48000))
            let output=CMEQSample(dsp,0,input)
            XCTAssertEqual(CMEQSample(dsp,1,0),0)
            if n>24000 { energy+=Double(output*output) }
        }
        XCTAssertLessThan(sqrt(energy/23999),0.025)
        XCTAssertGreaterThan(sqrt(energy/23999),0.01)
    }
    func testEqualizerLimitsBoostAndRejectsInvalidFormat() throws {
        XCTAssertNil(CMEQCreate(0,2)); XCTAssertNil(CMEQCreate(48000,9))
        let dsp=try XCTUnwrap(CMEQCreate(44100,1)); defer { CMEQDestroy(dsp) }
        CMEQConfigure(dsp,true,[Float](repeating:12,count:10),12)
        for n in 0..<44100 {
            let result=CMEQSample(dsp,0,Float(sin(Double(n)*0.3)))
            XCTAssertTrue(result.isFinite); XCTAssertLessThanOrEqual(abs(result),1)
        }
        XCTAssertTrue(CMEQSample(dsp,0,.nan).isFinite)
    }
    @MainActor func testAVPlayerStartsAndAudioTapActuallyProcessesFrames() async throws {
        try PlaybackAudioSession.activate()
        let url=try IntegrationFixture.audio()
        let baseline=AVPlayerItem(url:url),player=AVPlayer()
        defer { player.pause(); try? AVAudioSession.sharedInstance().setActive(false) }
        player.replaceCurrentItem(with:baseline)
        player.play()
        for _ in 0..<80 {
            if player.currentTime().seconds>0.05 || baseline.status == .failed { break }
            try await Task.sleep(for:.milliseconds(100))
        }
        print("AudioBaseline: status=\(baseline.status.rawValue) time=\(player.currentTime().seconds) control=\(player.timeControlStatus.rawValue) error=\(String(describing:baseline.error))")
        XCTAssertNotEqual(baseline.status,.failed,"The fixture must decode before checking an audio-output limitation")
        try XCTSkipIf(player.currentTime().seconds<=0.05 && baseline.status != .failed,"Headless simulator did not advance even without an audio tap; verify the live tap on the connected iPhone")
        player.pause()
        let item=AVPlayerItem(url:url)
        let attached=await PlaybackAudioEffects.attach(to:item,radio:false)
        XCTAssertTrue(attached)
        player.replaceCurrentItem(with:item); player.play()
        for _ in 0..<120 {
            if CMGetAudioEffectsFrames()>0 { break }
            if item.status == .failed { XCTFail("AVPlayer failed: \(String(describing:item.error))"); break }
            try await Task.sleep(for:.milliseconds(100))
        }
        XCTAssertGreaterThan(CMGetAudioEffectsFrames(),0,"The equalizer must process decoded audio, not only attach metadata")
        XCTAssertEqual(CMGetAudioEffectsStatus(),1)
    }
}
