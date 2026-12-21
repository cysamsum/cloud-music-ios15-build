import XCTest
import WebKit
import UIKit
@testable import CloudMusicAI

final class LyricsScrollTests:XCTestCase {
    @MainActor func testKaraokeFillRendersWrappedLyricsAndFreezesAtBufferPauseAndBackwardSeek() async throws {
        let config=WKWebViewConfiguration(),bridge=LyricsBridge()
        config.userContentController.add(bridge,name:"avsubLyrics")
        let web=WKWebView(frame:CGRect(x:0,y:0,width:390,height:520),configuration:config)
        let scene=try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window=UIWindow(windowScene:scene),controller=UIViewController()
        let previous=scene.windows.first { $0.isKeyWindow }
        window.frame=web.frame; window.rootViewController=controller; controller.view.addSubview(web); window.makeKeyAndVisible()
        defer { config.userContentController.removeScriptMessageHandler(forName:"avsubLyrics"); web.stopLoading(); window.isHidden=true; previous?.makeKey() }
        let url=try XCTUnwrap(Bundle.main.url(forResource:"index",withExtension:"html",subdirectory:"Lyrics"))
        web.loadFileURL(url,allowingReadAccessTo:url.deletingLastPathComponent())
        var ready=false
        for _ in 0..<100 {
            if (try? await web.evaluateJavaScript("typeof window.AVSubLyrics === 'object'")) as? Bool == true { ready=true; break }
            try await Task.sleep(for:.milliseconds(100))
        }
        XCTAssertTrue(ready)
        let track:[String:Any]=["trackID":"test:karaoke","title":"卡拉 OK 歌词","artist":"测试歌手","duration":20,"elapsed":3.05,"playing":false,"advancing":false]
        let words="这是一行很长的卡拉 OK 歌词，换行后仍按阅读顺序逐字高亮".enumerated().map { index,character in "(\(index*200),150,0)\(character)" }.joined()
        let text="[0,8000]"+words+"\n[8000,8000](8000,500,0)让(9000,500,0)音(10000,500,0)乐(11000,500,0)继(12000,500,0)续(13000,1000,0)流动\n[16000,4000](16000,4000,0)最后一句"
        let record=LyricsNetwork.json(["text":text,"source":"本地测试","offset":0,"manual":true] as [String:Any])
        _=try await web.evaluateJavaScript("document.body.classList.add('embedded');window.AVSubLyrics.restoreCache({'track:test:karaoke':\(record)});window.AVSubLyrics.update(\(LyricsNetwork.json(track)))")
        func fills() async throws -> [Double] {
            let raw=try await web.evaluateJavaScript("JSON.stringify(Array.from(document.querySelector('.line.current').children,s=>parseFloat(s.style.getPropertyValue('--fill'))))") as! String
            return try JSONSerialization.jsonObject(with:Data(raw.utf8)) as! [Double]
        }
        let initial=try await fills()
        XCTAssertEqual(initial.first,100); XCTAssertEqual(initial.last,0)
        XCTAssertTrue(initial.contains { $0 > 0 && $0 < 100 })
        let clip=try await web.evaluateJavaScript("getComputedStyle(document.querySelector('.line.current .karaoke-char')).webkitBackgroundClip") as? String
        XCTAssertEqual(clip,"text")
        // Preserve a real WebKit render of the wrapped, partially sung line.
        try await Task.sleep(for:.milliseconds(150))
        let image=try await web.takeSnapshot(configuration:nil)
        let attachment=XCTAttachment(image:image); attachment.name="karaoke-wrapped-lyrics"; attachment.lifetime = .keepAlways; add(attachment)
        var next=track; next["playing"]=true; next["advancing"]=false
        _=try await web.evaluateJavaScript("window.AVSubLyrics.update(\(LyricsNetwork.json(next)))")
        try await Task.sleep(for:.milliseconds(300))
        let buffered=try await fills(); XCTAssertEqual(buffered,initial,"Network buffering must freeze karaoke")
        next["elapsed"]=1; next["playing"]=false
        _=try await web.evaluateJavaScript("window.AVSubLyrics.update(\(LyricsNetwork.json(next)))")
        let backward=try await fills(); XCTAssertLessThan(backward.reduce(0,+),initial.reduce(0,+))
        try await Task.sleep(for:.milliseconds(200))
        let paused=try await fills(); XCTAssertEqual(paused,backward)
    }
    @MainActor func testEmbeddedWebViewFollowsTimeSeekDurationChangesAndManualResume() async throws {
        let config=WKWebViewConfiguration()
        let bridge=LyricsBridge()
        config.userContentController.add(bridge,name:"avsubLyrics")
        let web=WKWebView(frame:CGRect(x:0,y:0,width:390,height:430),configuration:config)
        let scene=try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window=UIWindow(windowScene:scene),controller=UIViewController()
        window.frame=web.frame
        let previous=UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.flatMap(\.windows).first { $0.isKeyWindow }
        window.rootViewController=controller; controller.view.addSubview(web); window.makeKeyAndVisible()
        defer { config.userContentController.removeScriptMessageHandler(forName:"avsubLyrics"); web.stopLoading(); window.isHidden=true; previous?.makeKey() }
        let url=try XCTUnwrap(Bundle.main.url(forResource:"index",withExtension:"html",subdirectory:"Lyrics"))
        web.loadFileURL(url,allowingReadAccessTo:url.deletingLastPathComponent())
        var ready=false
        for _ in 0..<100 {
            if (try? await web.evaluateJavaScript("typeof window.AVSubLyrics === 'object'")) as? Bool == true { ready=true; break }
            try await Task.sleep(for:.milliseconds(100))
        }
        XCTAssertTrue(ready)
        var lines:[String]=[]
        for index in 0..<30 {
            let seconds:Int=index*2
            lines.append(String(format:"[%02d:%02d]第%d行同步测试",seconds/60,seconds%60,index))
        }
        let text=lines.joined(separator:"\n")
        let track:[String:Any]=["trackID":"test:stable-song","title":"滚动测试","artist":"歌手","duration":60,"elapsed":0,"playing":true]
        let js=LyricsNetwork.json(track),record=LyricsNetwork.json(["text":text,"source":"本地测试","offset":0,"manual":true] as [String:Any])
        _=try await web.evaluateJavaScript("document.body.classList.add('embedded');window.AVSubLyrics.restoreCache({[LyricsCore.trackKey(\(js))]:\(record)});window.AVSubLyrics.update(\(js))")
        func state(_ elapsed:Int,_ duration:Double=60) async throws -> [String:Any] {
            var next=track; next["elapsed"]=elapsed; next["duration"]=duration
            _=try await web.evaluateJavaScript("window.AVSubLyrics.update(\(LyricsNetwork.json(next)))")
            try await Task.sleep(for:.milliseconds(650))
            let raw=try await web.evaluateJavaScript("JSON.stringify((()=>{const s=document.getElementById('scroll'),p=document.querySelector('.line.current');return {top:s.scrollTop,height:s.clientHeight,full:s.scrollHeight,rows:document.querySelectorAll('.line').length,active:p&&p.textContent,visible:!!p&&p.getBoundingClientRect().top>=s.getBoundingClientRect().top&&p.getBoundingClientRect().bottom<=s.getBoundingClientRect().bottom,follow:!document.getElementById('follow').hidden}})())") as! String
            return try JSONSerialization.jsonObject(with:Data(raw.utf8)) as! [String:Any]
        }
        let forward=try await state(48)
        XCTAssertEqual(forward["active"] as? String,"第24行同步测试")
        XCTAssertEqual(forward["visible"] as? Bool,true)
        XCTAssertGreaterThan((forward["top"] as? Double) ?? 0,100)
        XCTAssertLessThan((forward["height"] as? Double) ?? 0,430)
        let refined=try await state(50,61.7)
        XCTAssertEqual(refined["rows"] as? Int,30,"Refined MP3 duration must not replace the loaded LRC")
        XCTAssertEqual(refined["active"] as? String,"第25行同步测试")
        let backward=try await state(8,62.3)
        XCTAssertEqual(backward["active"] as? String,"第4行同步测试")
        XCTAssertEqual(backward["visible"] as? Bool,true)
        _=try await web.evaluateJavaScript("document.getElementById('scroll').dispatchEvent(new Event('touchstart'))")
        let held=try await state(50,62.3)
        XCTAssertEqual(held["follow"] as? Bool,true)
        XCTAssertEqual(held["top"] as? Double,backward["top"] as? Double)
        _=try await web.evaluateJavaScript("document.getElementById('follow').click()")
        let resumed=try await state(50,62.3)
        XCTAssertEqual(resumed["visible"] as? Bool,true)
        XCTAssertEqual(resumed["follow"] as? Bool,false)
    }
}
