import XCTest
@testable import TVBox

final class PrebufferCacheTests: XCTestCase {
    func testRewritePlaylistSegmentsKeyAndVariant() {
        let base = URL(string: "https://cdn.example.com/vod/index.m3u8")!
        let content = """
        #EXTM3U
        #EXT-X-KEY:METHOD=AES-128,URI="key.bin"
        #EXTINF:10.000,
        seg1.ts
        #EXTINF:10.000,
        https://cdn2.example.com/seg2.ts
        #EXT-X-ENDLIST
        """
        let rewritten = PrebufferProxyServer.rewritePlaylist(
            content, base: base, port: 18080, token: "tok")
        XCTAssertTrue(rewritten.contains("http://127.0.0.1:18080/seg?u="))
        XCTAssertFalse(rewritten.contains("\nseg1.ts"))
        // key URI 属性同样改写
        XCTAssertTrue(rewritten.contains("URI=\"http://127.0.0.1:18080/seg?u="))
        // 编码可逆：seg1 绝对地址能解回来
        let encoded = PrebufferProxyServer.base64URL(
            Data("https://cdn.example.com/vod/seg1.ts".utf8))
        XCTAssertTrue(rewritten.contains(encoded))
        XCTAssertEqual(
            PrebufferProxyServer.base64URLDecode(encoded)
                .flatMap { String(data: $0, encoding: .utf8) },
            "https://cdn.example.com/vod/seg1.ts")
    }

    func testRewriteMasterPlaylistVariantUsesPlaylistRoute() {
        let base = URL(string: "https://cdn.example.com/master.m3u8")!
        let content = """
        #EXTM3U
        #EXT-X-STREAM-INF:BANDWIDTH=2000000
        1080p/index.m3u8
        """
        let rewritten = PrebufferProxyServer.rewritePlaylist(
            content, base: base, port: 18080, token: "tok")
        XCTAssertTrue(rewritten.contains("/playlist.m3u8?u="))
    }

    func testRewriteSpiderLoopbackPlaylistSegments() {
        let base = URL(string:
            "http://127.0.0.1:9988/spider/x/3/proxy/y/m3u8?domain=a")!
        let content = "#EXTM3U\n#EXTINF:10,\nseg1.ts\n"
            + "#EXTINF:10,\n/spider/x/3/proxy/y/seg2.ts\n"
        let rewritten = PrebufferProxyServer.rewritePlaylist(
            content, base: base, port: 18080, token: "tok")
        XCTAssertEqual(
            rewritten.components(separatedBy: "/seg?u=").count - 1, 2)
        let parsed = PrebufferProxyServer.playlistSegments(
            content, base: base)
        XCTAssertEqual(parsed.upstreams.count, 2)
    }

    func testParsePlaylistLinesCRLFAndProxySegmentURL() {
        // CRLF playlist：分片行尾 \r 不去掉会解析成坏
        // URL、清单全空（连续预缓存 playlist为空退避）。
        let base = URL(string:
            "http://127.0.0.1:18080/playlist.m3u8?u=abc&t=tok")!
        let content = "#EXTM3U\r\n#EXTINF:10,\r\n"
            + "http://127.0.0.1:18080/seg?u=xyz&t=tok\r\n"
            + "#EXTINF:9,\r\nseg2.ts\r\n#EXT-X-ENDLIST\r\n"
        let parsed = SparseMediaCache.parsePlaylistLines(
            content, base: base)
        XCTAssertEqual(parsed.urls.count, 2)
        XCTAssertEqual(parsed.durations, [10, 9])
        XCTAssertFalse(parsed.urls[0].contains("\r"))
        // 引擎登记清单拼回 /seg：沿用 token、带集键，
        // u 可解回上游分片地址。
        let seg = SparseMediaCache.proxySegmentURL(
            playlistProxyURL: base.absoluteString,
            upstream: "https://cdn.example.com/vod/seg1.ts",
            key: "abc123")
        XCTAssertTrue(seg?.contains("/seg?u=") == true)
        XCTAssertTrue(seg?.contains("t=tok") == true)
        XCTAssertTrue(seg?.contains("k=abc123") == true)
        XCTAssertEqual(
            seg.flatMap { SparseMediaCache
                .upstreamFromProxySegment($0) },
            "https://cdn.example.com/vod/seg1.ts")
    }

    func testParsePlaylistURIPartsAndCRLineEndings() {
        // LL-HLS/fMP4 分片只在 URI 属性里、\r 换行：
        // 旧版清单为空整轮 playlist为空退避、0MB。
        let base = URL(string: "https://cdn.example.com/vod/index.m3u8")!
        let content = "#EXTM3U\r#EXT-X-MAP:URI=\"init.mp4\"\r"
            + "#EXT-X-PART:DURATION=1.5,URI=\"part1.m4s\"\r"
            + "#EXT-X-PART:DURATION=1.5,URI=\"part2.m4s\"\r"
        let parsed = SparseMediaCache.parsePlaylistLines(
            content, base: base)
        XCTAssertEqual(parsed.urls.count, 3)
        XCTAssertTrue(parsed.urls[0].hasSuffix("/vod/init.mp4"))
        XCTAssertEqual(parsed.durations, [0, 1.5, 1.5])
        let segments = PrebufferProxyServer.playlistSegments(
            content, base: base)
        XCTAssertEqual(segments.upstreams.count, 3)
        let rewritten = PrebufferProxyServer.rewritePlaylist(
            content, base: base, port: 18080, token: "tok")
        XCTAssertEqual(
            rewritten.components(separatedBy: "/seg?u=").count - 1, 3)
    }

    func testPlaylistSegmentsHeaderLinesFollowKeyRotation() {
        // 单分片预览要带当时生效的 KEY/MAP：key 轮换
        // 后旧片仍记旧 key 行，URI 绝对化。
        let base = URL(string: "https://cdn.example.com/vod/index.m3u8")!
        let content = """
        #EXTM3U
        #EXT-X-MAP:URI="init.mp4"
        #EXT-X-KEY:METHOD=AES-128,URI="key1.bin"
        #EXTINF:6,
        seg1.m4s
        #EXT-X-KEY:METHOD=AES-128,URI="key2.bin",IV=0x1234
        #EXTINF:6,
        seg2.m4s
        #EXT-X-KEY:METHOD=NONE
        #EXTINF:6,
        seg3.m4s
        #EXT-X-ENDLIST
        """
        let parsed = PrebufferProxyServer.playlistSegments(
            content, base: base)
        XCTAssertEqual(parsed.upstreams.count, 4)
        XCTAssertEqual(parsed.headerLines.count, 4)
        // init 登记行带 MAP；seg1 带 key1+MAP
        XCTAssertTrue(parsed.headerLines[1].contains {
            $0.contains("key1.bin") && $0.contains("https://") })
        XCTAssertTrue(parsed.headerLines[1].contains {
            $0.hasPrefix("#EXT-X-MAP:") })
        // seg2 换 key2（带显式 IV 原样保留）
        XCTAssertTrue(parsed.headerLines[2].contains {
            $0.contains("key2.bin") && $0.contains("IV=0x1234") })
        // METHOD=NONE 后只剩 MAP
        XCTAssertEqual(parsed.headerLines[3].count, 1)
        XCTAssertTrue(parsed.headerLines[3][0]
            .hasPrefix("#EXT-X-MAP:"))
    }

    func testSingleSegmentPreviewPlaylistKeepsSequence() {
        // MEDIA-SEQUENCE 必须原片序号（AES IV 派生），
        // fMP4 带 MAP 时 VERSION 7。
        let playlist = SparseMediaCache
            .singleSegmentPreviewPlaylist(
                upstream: "https://cdn.example.com/vod/seg9.ts",
                index: 9, durationSeconds: 6.006,
                headerLines: [
                    "#EXT-X-KEY:METHOD=AES-128,"
                        + "URI=\"https://cdn.example.com/vod/key.bin\"",
                ])
        XCTAssertTrue(playlist.contains("#EXT-X-MEDIA-SEQUENCE:9"))
        XCTAssertTrue(playlist.contains("#EXT-X-TARGETDURATION:7"))
        XCTAssertTrue(playlist.contains("#EXT-X-VERSION:3"))
        XCTAssertTrue(playlist.contains("seg9.ts"))
        let fmp4 = SparseMediaCache.singleSegmentPreviewPlaylist(
            upstream: "https://cdn.example.com/vod/seg1.m4s",
            index: 1, durationSeconds: 6,
            headerLines: [
                "#EXT-X-MAP:URI=\"https://cdn.example.com/vod/init.mp4\"",
            ])
        XCTAssertTrue(fmp4.contains("#EXT-X-VERSION:7"))
    }

    func testHeadSegmentStartIndexAlignsIntroPoint() {
        let durations = [Double](repeating: 6, count: 432)
        // 无片头从 0；片头 147s 落在第 24 片（144-150s）
        XCTAssertEqual(
            PrebufferCacheService.headSegmentStartIndex(
                durations: durations, introSeconds: 0), 0)
        XCTAssertEqual(
            PrebufferCacheService.headSegmentStartIndex(
                durations: durations, introSeconds: 147), 24)
        // 片头越过总时长钳到末片；空清单回 0
        XCTAssertEqual(
            PrebufferCacheService.headSegmentStartIndex(
                durations: durations, introSeconds: 99999), 431)
        XCTAssertEqual(
            PrebufferCacheService.headSegmentStartIndex(
                durations: [], introSeconds: 147), 0)
    }

    func testIsHLSDetection() {
        XCTAssertTrue(PrebufferCacheService.isHLS(
            "https://cdn.example.com/vod/index.m3u8?token=1"))
        XCTAssertFalse(PrebufferCacheService.isHLS(
            "https://cdn.example.com/movie.mp4"))
        XCTAssertFalse(PrebufferCacheService.isHLS(
            "http://127.0.0.1:18080/playlist.m3u8?u=abc"))
        XCTAssertFalse(PrebufferCacheService.isHLS("file:///tmp/a.m3u8"))
    }

    func testLimitTitles() {
        XCTAssertEqual(AppSettings.prebufferLimitTitle(256), "256 MB")
        XCTAssertEqual(AppSettings.prebufferLimitTitle(2048), "2 GB")
    }

    func testLoopbackHostExactMatchNotSubstring() {
        // spider 回环 HLS 是 HLS 内容且要套 playlist 代理
        // 落盘分片（旧版判直链致预缓存空转/预览全灭）；
        // 自家代理 playlist 不再套自己，内容判定仍 true。
        XCTAssertTrue(PrebufferCacheService.isHLS(
            "http://localhost:9988/proxy/player/wexYueYue/3/proxy/yueyue/m3u8?domain=a&path=b&ck=c&type=1"))
        XCTAssertTrue(PrebufferCacheService.isHLS(
            "http://127.0.0.1:9988/spider/wexYueYue/3/proxy/yueyue/m3u8?domain=a"))
        XCTAssertTrue(PrebufferCacheService.isHLS(
            "http://[::1]:9988/a.m3u8"))
        XCTAssertFalse(PrebufferCacheService.isHLS(
            "http://127.0.0.1:18080/playlist.m3u8?u=abc"))
        XCTAssertTrue(PrebufferCacheService.isHLSContent(
            "http://127.0.0.1:18080/playlist.m3u8?u=abc"))
        // 网盘回环直链无 m3u8 标记仍非 HLS。
        XCTAssertFalse(PrebufferCacheService.isHLSContent(
            "http://127.0.0.1:9988/spider/wogg/3/proxy/baidu/abc"))
        // localhost 打头的远端 host 不是本机，正常走代理判定。
        XCTAssertTrue(PrebufferCacheService.isHLS(
            "https://localhoster.example.com/vod/index.m3u8"))
        XCTAssertTrue(PrebufferCacheService.isHLS(
            "https://localhost.example.com/vod/index.m3u8"))
        // 路径/query 含 127.0.0.1 的远端地址不误排除。
        XCTAssertTrue(PrebufferCacheService.isHLS(
            "https://cdn.example.com/127.0.0.1/index.m3u8"))
        // userinfo 里的 localhost 不是 host。
        XCTAssertTrue(PrebufferCacheService.isHLS(
            "https://localhost@cdn.example.com/index.m3u8"))
    }

    func testShouldProxyPlaylistUpstreamAllowsSpiderLoopback() {
        // spider 回环 HLS 必须能套自家 playlist 代理：
        // 旧版 playlistURL 拒一切回环，正式播放绕代理、
        // 预缓存上下文无 playlist 地址轮轮 0MB 假结束
        // （2026-12-21 免费分享线）。只挡自家代理套自己。
        XCTAssertTrue(PrebufferCacheService
            .shouldProxyPlaylistUpstream(
                "http://127.0.0.1:9988/spider/x/3/proxy/y/m3u8?domain=a&path=b&ck=c&type=1"))
        XCTAssertTrue(PrebufferCacheService
            .shouldProxyPlaylistUpstream(
                "https://cdn.example.com/vod/index.m3u8"))
        XCTAssertFalse(PrebufferCacheService
            .shouldProxyPlaylistUpstream(
                "http://127.0.0.1:18080/playlist.m3u8?u=abc&t=tok"))
        XCTAssertFalse(PrebufferCacheService
            .shouldProxyPlaylistUpstream("file:///tmp/a.m3u8"))
    }

    func testValidatedHTTPURLRejectsBadAddresses() {
        XCTAssertNil(PrebufferCacheService.validatedHTTPURL(
            "https://cdn.example.com:99999/index.m3u8"))
        XCTAssertNil(PrebufferCacheService.validatedHTTPURL(
            "https://cdn.example.com:0/index.m3u8"))
        XCTAssertNil(PrebufferCacheService.validatedHTTPURL(
            "https:///index.m3u8"))
        XCTAssertNil(PrebufferCacheService.validatedHTTPURL(
            "file:///tmp/index.m3u8"))
        XCTAssertNil(PrebufferCacheService.validatedHTTPURL(
            "https://cdn.example.com/index .m3u8"))
        XCTAssertNotNil(PrebufferCacheService.validatedHTTPURL(
            "http://localhost:9988/proxy/a.m3u8"))
        // 坏地址不进代理改写（调用方回退原地址直连）。
        XCTAssertFalse(PrebufferCacheService.isHLS(
            "https://cdn.example.com:99999/index.m3u8"))
    }

    func testProxyURLValidation() {
        XCTAssertTrue(PrebufferCacheService.isValidProxyURL(
            "http://127.0.0.1:18080/playlist.m3u8?u=abc&t=tok",
            expectedPort: 18080))
        XCTAssertFalse(PrebufferCacheService.isValidProxyURL(
            "http://127.0.0.1:18081/playlist.m3u8?u=abc",
            expectedPort: 18080))
        XCTAssertFalse(PrebufferCacheService.isValidProxyURL(
            "http://127.0.0.1:0/playlist.m3u8?u=abc"))
        XCTAssertFalse(PrebufferCacheService.isValidProxyURL(
            "http://localhost:18080/playlist.m3u8?u=abc"))
        XCTAssertFalse(PrebufferCacheService.isValidProxyURL(
            "https://cdn.example.com/playlist.m3u8?u=abc"))
        // 百度直链本地代理路由（保留扩展名）。
        XCTAssertTrue(PrebufferCacheService.isValidProxyURL(
            "http://127.0.0.1:18080/direct.mkv?u=abc&t=tok",
            expectedPort: 18080))
        XCTAssertTrue(PrebufferCacheService.isValidProxyURL(
            "http://127.0.0.1:18080/direct?u=abc&t=tok",
            expectedPort: 18080))
        XCTAssertFalse(PrebufferCacheService.isValidProxyURL(
            "http://127.0.0.1:18080/directx.mkv?u=abc",
            expectedPort: 18080))
    }

    func testRewriteLeavesLocalAndDataURIsDirect() {
        let base = URL(string: "https://cdn.example.com/vod/index.m3u8")!
        let content = """
        #EXTM3U
        #EXT-X-KEY:METHOD=AES-128,URI="data:text/plain;base64,AAAA"
        #EXTINF:10.000,
        http://localhost:9988/proxy/seg1.ts
        #EXTINF:10.000,
        seg2.ts
        #EXT-X-ENDLIST
        """
        let rewritten = PrebufferProxyServer.rewritePlaylist(
            content, base: base, port: 18080, token: "tok")
        XCTAssertTrue(rewritten.contains(
            "URI=\"data:text/plain;base64,AAAA\""))
        XCTAssertTrue(rewritten.contains(
            "\nhttp://localhost:9988/proxy/seg1.ts\n"))
        XCTAssertTrue(rewritten.contains("http://127.0.0.1:18080/seg?u="))
        // 端口非法整表不改写，不产出 127.0.0.1:0 坏地址。
        XCTAssertEqual(PrebufferProxyServer.rewritePlaylist(
            content, base: base, port: 0, token: "tok"), content)
    }

    func testMaskedURLKeepsHostPortAndFirstSegment() {
        // 回归：旧版打码成 http://localhoster/wexYueYue/...
        let masked = AppDiagnosticStore.maskedURL(
            "http://localhost:9988/proxy/player/wexYueYue/3/proxy/yueyue/m3u8?domain=a&path=b&ck=c&type=1")
        XCTAssertEqual(masked,
            "http://localhost:9988/proxy/…/m3u8?键:domain,path,ck,type")
        XCTAssertFalse(masked.contains("localhoster"))
        // 预缓冲代理与引擎代理可区分（127 不打码）。
        XCTAssertEqual(AppDiagnosticStore.maskedURL(
            "http://127.0.0.1:18080/playlist.m3u8?u=abc&t=tok"),
            "http://127.0.0.1:18080/playlist.m3u8?键:u,t")
        // 远端 host 打码但保留端口/首段。
        XCTAssertEqual(AppDiagnosticStore.maskedURL(
            "https://cdn.example.com:8443/vod/seg1.ts?token=x"),
            "https://c***.e***.com:8443/vod/…/seg1.ts?键:token")
        // IPv6 带括号、file 不拼假 host、data 只报长度。
        XCTAssertTrue(AppDiagnosticStore.maskedURL(
            "http://[::1]:9988/proxy/a.m3u8")
            .hasPrefix("http://[::1]:9988/proxy/"))
        XCTAssertTrue(AppDiagnosticStore.maskedURL(
            "file:///tmp/M3u8Purify/abc.m3u8").hasPrefix("file:/tmp/"))
        XCTAssertTrue(AppDiagnosticStore.maskedURL(
            "data:text/plain;base64,AAAA").hasPrefix("data:（长"))
    }

    func testRewriteEncodesSpacesInSegmentURI() {
        let base = URL(string: "https://cdn.example.com/vod/index.m3u8")!
        let content = "#EXTM3U\n#EXTINF:10,\nseg 1.ts\n#EXT-X-ENDLIST\n"
        let rewritten = PrebufferProxyServer.rewritePlaylist(
            content, base: base, port: 18080, token: "tok")
        let encoded = PrebufferProxyServer.base64URL(
            Data("https://cdn.example.com/vod/seg%201.ts".utf8))
        XCTAssertTrue(rewritten.contains(encoded))
    }

    func testHeaderNamesNoteOnlyNamesWithDefaultUA() {
        // 极速已改回走代理（2026-12-21），无直连判定；
        // 头名清单只记名、补默认 UA，供分片失败定性。
        XCTAssertEqual(PrebufferCacheService.headerNamesNote(
            ["Referer": "https://a/", "Cookie": "x"]),
            "cookie,referer,user-agent UA类=浏览器")
    }

    func testHeaderShapeNoteLengthsAndCookieKeysOnly() {
        // 只记长度与 cookie 键名，值不得进诊断。
        let note = PrebufferCacheService.headerShapeNote(
            ["Cookie": "__pus=secretvalue; __puus=anothersecret",
             "Referer": "https://pan.quark.cn/"])
        XCTAssertTrue(note.contains("cookie长"))
        XCTAssertTrue(note.contains("cookie键[__pus,__puus]"))
        XCTAssertFalse(note.contains("secretvalue"))
        XCTAssertFalse(note.contains("anothersecret"))
        // jar 形态（JSON）无可辨键，明说不冒充键值串。
        let jar = PrebufferCacheService.headerShapeNote(
            ["Cookie": "[{\"name\":\"__pus\"}]"])
        XCTAssertTrue(jar.contains("cookie键[无可辨键]"))
    }

    func testEffectiveHeadersAddsBrowserUAOnlyWhenMissing() {
        let filled = PrebufferCacheService.effectiveHeaders([:])
        XCTAssertEqual(filled["User-Agent"],
                       PrebufferCacheService.defaultBrowserUserAgent)
        let kept = PrebufferCacheService.effectiveHeaders(
            ["user-agent": "Custom/1.0", "Referer": "https://a/"])
        XCTAssertEqual(kept["user-agent"], "Custom/1.0")
        XCTAssertNil(kept["User-Agent"])
    }

    func testCollectionHeadersAddsOkhttpOnlyWhenMissing() {
        let filled = PrebufferCacheService.collectionHeaders([:])
        XCTAssertEqual(filled["User-Agent"], "okhttp/3.15")
        let kept = PrebufferCacheService.collectionHeaders(
            ["User-Agent": "Custom/1.0"])
        XCTAssertEqual(kept["User-Agent"], "Custom/1.0")
    }

    func testPlaybackHeadersHLSGetsOkhttpDirectUntouched() {
        // 蜘蛛采集 HLS 线（非 CMS）无 UA 补 okhttp；
        // 已有 UA 不覆盖；网盘直链不补（后续浏览器）。
        let hls = PrebufferCacheService.playbackHeaders(
            url: "https://cdn.example.com/v/index.m3u8",
            headers: [:], collection: false)
        XCTAssertEqual(hls.headers["User-Agent"], "okhttp/3.15")
        let kept = PrebufferCacheService.playbackHeaders(
            url: "https://cdn.example.com/v/index.m3u8@Referer=https://a/",
            headers: ["User-Agent": "Custom/1.0"],
            collection: false)
        XCTAssertEqual(kept.headers["User-Agent"], "Custom/1.0")
        XCTAssertEqual(kept.headers["Referer"], "https://a/")
        XCTAssertEqual(kept.url, "https://cdn.example.com/v/index.m3u8")
        let direct = PrebufferCacheService.playbackHeaders(
            url: "https://pan.example.com/movie.mkv",
            headers: [:], collection: false)
        XCTAssertNil(direct.headers["User-Agent"])
        // 夸克极速签名 HLS 保原头（摘头全 412），
        // fetch 阶梯逐档试；原画直链不动。
        let quarkHLS = PrebufferCacheService.playbackHeaders(
            url: "https://video-play.example.drive.quark.cn/qv/x/media.m3u8?auth_key=1",
            headers: ["User-Agent": "Mozilla/5.0",
                      "Cookie": "a=b", "Referer": "https://a/"],
            collection: false)
        XCTAssertEqual(quarkHLS.headers["Cookie"], "a=b")
        let variants = PrebufferCacheService.headerVariants(
            quarkHLS.headers)
        XCTAssertEqual(variants.count, 4)
        XCTAssertEqual(variants[1]["User-Agent"], "okhttp/3.15")
        XCTAssertEqual(variants[1]["Cookie"], "a=b")
        XCTAssertNil(variants[2]["Cookie"])
        XCTAssertEqual(variants[3], ["User-Agent": "okhttp/3.15"])
        let quarkDirect = PrebufferCacheService.playbackHeaders(
            url: "https://drive.quark.cn/movie.mkv",
            headers: ["Cookie": "a=b"], collection: false)
        XCTAssertEqual(quarkDirect.headers["Cookie"], "a=b")
        XCTAssertEqual(PrebufferCacheService.userAgentKindNote(
            ["User-Agent": "okhttp/3.15"]), "okhttp")
        XCTAssertEqual(PrebufferCacheService.userAgentKindNote(
            [:]), "浏览器")
    }

    func testParseHeaderSuffixStripsTailIntoHeaders() {
        let parsed = PrebufferCacheService.parseHeaderSuffix(
            "https://cdn.example.com/v/index.m3u8@Referer=https://site.example/@User-Agent=okhttp/3.15")
        XCTAssertEqual(parsed.url,
                       "https://cdn.example.com/v/index.m3u8")
        XCTAssertEqual(parsed.headers["Referer"],
                       "https://site.example/")
        XCTAssertEqual(parsed.headers["User-Agent"], "okhttp/3.15")
        let plain = PrebufferCacheService.parseHeaderSuffix(
            "https://cdn.example.com/v/index.m3u8?sign=abc")
        XCTAssertEqual(plain.url,
                       "https://cdn.example.com/v/index.m3u8?sign=abc")
        XCTAssertTrue(plain.headers.isEmpty)
    }

    func testParseHeaderSuffixHeadersJSON() {
        let parsed = PrebufferCacheService.parseHeaderSuffix(
            "https://cdn.example.com/v.m3u8@Headers={\"Referer\":\"https://a/\",\"Cookie\":\"x=1\"}")
        XCTAssertEqual(parsed.url, "https://cdn.example.com/v.m3u8")
        XCTAssertEqual(parsed.headers["Referer"], "https://a/")
        XCTAssertEqual(parsed.headers["Cookie"], "x=1")
    }

    func testIsPlaylistTextRejectsHTMLErrorPage() {
        XCTAssertTrue(PrebufferCacheService.isPlaylistText(
            "#EXTM3U\n#EXTINF:2,\na.ts"))
        XCTAssertTrue(PrebufferCacheService.isPlaylistText(
            "\u{FEFF}#EXTM3U\n#EXTINF:2,\na.ts"))
        XCTAssertFalse(PrebufferCacheService.isPlaylistText(
            "<pre>error</pre>"))
        let parsed = SparseMediaCache.parsePlaylistLines(
            "<pre>error</pre>\n<html>no</html>",
            base: URL(string: "http://127.0.0.1/playlist.m3u8")!)
        XCTAssertTrue(parsed.urls.isEmpty)
    }

    func testFetchAcceptablePlaylistRejectsHTML200() {
        // 热播 getM3u8 错头档回 200 HTML：阶梯不许
        // 见 2xx 就胜出，须继续试下一档。
        XCTAssertFalse(PrebufferProxyServer.fetchAcceptable(
            route: "playlist", status: 200,
            data: Data("<html><title>error</title></html>".utf8)))
        XCTAssertTrue(PrebufferProxyServer.fetchAcceptable(
            route: "playlist", status: 200,
            data: Data("#EXTM3U\n#EXTINF:2,\na.ts".utf8)))
        XCTAssertFalse(PrebufferProxyServer.fetchAcceptable(
            route: "playlist", status: 412,
            data: Data("#EXTM3U".utf8)))
        XCTAssertTrue(PrebufferProxyServer.fetchAcceptable(
            route: "seg", status: 200, data: Data([0x47])))
        XCTAssertEqual(PrebufferProxyServer.nonPlaylistTitleNote(
            Data("<html><head><title>签名过期</title></head>".utf8)),
            "标题「签名过期」")
        XCTAssertEqual(PrebufferProxyServer.nonPlaylistTitleNote(
            Data("<pre>x</pre>".utf8)), "无标题")
    }

    func testHeadersFingerprintStableAcrossOrderAndCase() {
        let a = PrebufferCacheService.headersFingerprint(
            ["Referer": "https://a/", "User-Agent": "okhttp/3.15"])
        let b = PrebufferCacheService.headersFingerprint(
            ["user-agent": "okhttp/3.15", "referer": "https://a/"])
        XCTAssertEqual(a, b)
    }
}

/// 代理保活（2026-12-21 优化代理）：1.1 默认保活、
/// close 关、1.0 显式 keep-alive 才保活。
extension PrebufferCacheTests {
    func testShouldKeepAlive() {
        XCTAssertTrue(PrebufferProxyServer.shouldKeepAlive(
            httpVersion: "HTTP/1.1", connection: nil))
        XCTAssertTrue(PrebufferProxyServer.shouldKeepAlive(
            httpVersion: "HTTP/1.1", connection: "keep-alive"))
        XCTAssertFalse(PrebufferProxyServer.shouldKeepAlive(
            httpVersion: "HTTP/1.1", connection: "close"))
        XCTAssertFalse(PrebufferProxyServer.shouldKeepAlive(
            httpVersion: "HTTP/1.1",
            connection: "keep-alive, close"))
        XCTAssertFalse(PrebufferProxyServer.shouldKeepAlive(
            httpVersion: "HTTP/1.0", connection: nil))
        XCTAssertTrue(PrebufferProxyServer.shouldKeepAlive(
            httpVersion: "HTTP/1.0", connection: "Keep-Alive"))
    }

    func testQuarkSignedHLSDetection() {
        XCTAssertTrue(PrebufferCacheService.isQuarkSignedHLS(
            "https://v.example.quark.cn/a/media.m3u8?sign=1"))
        XCTAssertFalse(PrebufferCacheService.isQuarkSignedHLS(
            "https://v.example.quark.cn/a/movie.mp4"))
        XCTAssertFalse(PrebufferCacheService.isQuarkSignedHLS(
            "https://cdn.example.com/a/media.m3u8"))
        // 2026-12-26 nativeRemoteHLS 直交实验：
        // 夸克签名 HLS 直交，非 HLS/非夸克不直交。
        XCTAssertTrue(PrebufferCacheService
            .isQuarkFastURL(
                "https://v.example.quark.cn/a/media.m3u8?sign=1"))
        XCTAssertFalse(PrebufferCacheService
            .isQuarkFastURL(
                "https://v.example.quark.cn/a/movie.mp3?sign=1"))
        XCTAssertFalse(PrebufferCacheService
            .isQuarkFastURL(
                "https://cdn.example.com/a/media.m3u8"))
        // 2026-12-26 07:20 诊断：蜘蛛极速地址非
        // quark host .m3u8 形态，线路名判极速直交，
        // 登记后播放器层按址查表；原画/mp3 不直交。
        let spiderProxy = "http://127.0.0.1:9988/spider"
            + "/wogg/3/proxy/quark/fixture-token"
        XCTAssertTrue(PrebufferCacheService
            .isQuarkFastLine(
                spiderProxy, flag: "夸克极速"))
        XCTAssertFalse(PrebufferCacheService
            .isQuarkFastLine(
                spiderProxy, flag: "夸克原画"))
        XCTAssertFalse(PrebufferCacheService
            .isQuarkFastLine(
                "https://v.example.quark.cn/a/movie.mp3",
                flag: "夸克极速"))
        XCTAssertFalse(PrebufferCacheService
            .isQuarkFastURL(spiderProxy))
        PrebufferCacheService
            .markQuarkFastURL(spiderProxy)
        XCTAssertTrue(PrebufferCacheService
            .isQuarkFastURL(spiderProxy))
    }

    func testQuarkPlaylistSingleFlightNeverSelfPulls() {
        typealias Action =
            PrebufferCacheService.PlaylistSingleFlightAction
        func action(quark: Bool, waited: Double,
                    inFlight: Bool,
                    failed: Bool = false) -> Action {
            PrebufferCacheService
                .playlistSingleFlightAction(
                    quarkFast: quark,
                    waitedSeconds: waited,
                    inFlight: inFlight, hasCache: false,
                    previouslyFailed: failed)
        }
        // 首拉者 claim；后到者等满旧 5 秒仍等，
        // 不兜底自拉第二遍上游。
        XCTAssertEqual(action(quark: true, waited: 0,
                              inFlight: false),
                       .claimFetch)
        XCTAssertEqual(action(quark: true, waited: 5,
                              inFlight: true),
                       .wait)
        XCTAssertEqual(action(quark: true, waited: 19,
                              inFlight: true),
                       .wait)
        // 首拉结束无缓存/已登记失败：共享失败。
        XCTAssertEqual(action(quark: true, waited: 6,
                              inFlight: false),
                       .sharedFailure)
        XCTAssertEqual(action(quark: true, waited: 0,
                              inFlight: false,
                              failed: true),
                       .sharedFailure)
        XCTAssertEqual(action(quark: true, waited: 21,
                              inFlight: true),
                       .sharedFailure)
        // 非极速保持旧口径：等满 5 秒兜底自拉。
        XCTAssertEqual(action(quark: false, waited: 4,
                              inFlight: true),
                       .wait)
        XCTAssertEqual(action(quark: false, waited: 5,
                              inFlight: true),
                       .fallbackFetch)
        XCTAssertEqual(action(quark: false, waited: 6,
                              inFlight: false),
                       .claimFetch)
    }

    func testQuarkPlaylistFailureTTLAndDeadline() {
        // 硬截止必须小于单飞等待上限 20s，等待者
        // 不再被等待上限误杀（3d568fb 首拉挂
        // 60s 资源超时、等待者 20s 先 502）。
        XCTAssertLessThan(
            PrebufferCacheService
                .playlistFetchDeadlineSeconds, 20)
        XCTAssertGreaterThan(
            PrebufferCacheService
                .playlistClaimStaleSeconds,
            PrebufferCacheService
                .playlistFetchDeadlineSeconds)
        // 失败负缓存 TTL 内挡重试、过期放行重解析
        // 新一轮（同地址重解析不再永久 502）。
        let failedAt = Date(timeIntervalSince1970: 1000)
        XCTAssertTrue(PrebufferCacheService
            .quarkPlaylistFailureActive(
                failedAt: failedAt,
                now: failedAt.addingTimeInterval(3)))
        XCTAssertFalse(PrebufferCacheService
            .quarkPlaylistFailureActive(
                failedAt: failedAt,
                now: failedAt.addingTimeInterval(6)))
        // 发起者类别只报类不报 UA 值。
        XCTAssertEqual(PrebufferCacheService
            .proxyRequesterClassNote(
                userAgent: "Lavf/60.16.100"),
            "引擎reader")
        XCTAssertEqual(PrebufferCacheService
            .proxyRequesterClassNote(
                userAgent: "CFNetwork/1498 Darwin/23"),
            "宿主URLSession")
        XCTAssertEqual(PrebufferCacheService
            .proxyRequesterClassNote(userAgent: nil),
            "无UA")
    }

    func testQuarkPlaylistStallRetryOnce() {
        // 收体停滞只重试一次且只限极速 playlist：
        // 分片慢速线不误杀、非极速不改口径。
        XCTAssertTrue(PrebufferCacheService
            .shouldRetryQuarkPlaylistStall(
                quarkFast: true, route: "playlist",
                attempt: 0, stalled: true))
        XCTAssertFalse(PrebufferCacheService
            .shouldRetryQuarkPlaylistStall(
                quarkFast: true, route: "playlist",
                attempt: 1, stalled: true))
        XCTAssertFalse(PrebufferCacheService
            .shouldRetryQuarkPlaylistStall(
                quarkFast: true, route: "seg",
                attempt: 0, stalled: true))
        XCTAssertFalse(PrebufferCacheService
            .shouldRetryQuarkPlaylistStall(
                quarkFast: false, route: "playlist",
                attempt: 0, stalled: true))
        XCTAssertFalse(PrebufferCacheService
            .shouldRetryQuarkPlaylistStall(
                quarkFast: true, route: "playlist",
                attempt: 0, stalled: false))
        // 停滞阈值须远小于硬截止/看门狗 15s，
        // 重试才赶得上首帧窗。
        XCTAssertLessThan(
            PrebufferCacheService
                .quarkPlaylistBodyStallSeconds
                + PrebufferCacheService
                    .quarkPlaylistResponseStallSeconds,
            PrebufferCacheService
                .playlistFetchDeadlineSeconds)
    }

    func testQuarkSegGatewayRouting() {
        // 实验单变量：只换极速分片拉取执行者，
        // playlist 仍宿主拉、非夸克分片不动。
        XCTAssertFalse(PrebufferCacheService
            .shouldRouteQuarkSegViaGateway(
                host: "v.example.quark.cn", route: "seg"))
        XCTAssertFalse(PrebufferCacheService
            .shouldRouteQuarkSegViaGateway(
                host: "v.example.quark.cn", route: "playlist"))
        XCTAssertFalse(PrebufferCacheService
            .shouldRouteQuarkSegViaGateway(
                host: "cdn.example.com", route: "seg"))
        XCTAssertFalse(PrebufferCacheService
            .shouldRouteQuarkSegViaGateway(
                host: nil, route: "seg"))
    }
}
