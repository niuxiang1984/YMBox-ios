import XCTest
@testable import TVBox

#if os(macOS)
import Darwin
#endif

@MainActor
final class SpiderGatewayTests: XCTestCase {
    func testSiteJarOverridesTopLevelSpiderJar() {
        XCTAssertEqual(
            ApiConfig.resolvedSpiderJar(
                siteJar: " https://example.com/site.jar ",
                defaultJar: "https://example.com/default.jar"
            ),
            "https://example.com/site.jar"
        )
    }

    func testTopLevelSpiderJarIsUsedWhenSiteJarIsEmpty() {
        XCTAssertEqual(
            ApiConfig.resolvedSpiderJar(
                siteJar: "  ",
                defaultJar: " https://example.com/default.jar "
            ),
            "https://example.com/default.jar"
        )
    }

    func testTypeThreeAvailabilityRequiresNodeSource() {
        // 外部 Gateway 入口已删：csp_ JAR 源不支持，Node 源走内置引擎。
        let jarSource = SourceBean(api: "csp_Demo", type: 3, jar: "https://example.com/spider.jar")
        XCTAssertFalse(jarSource.isSupportedInSwift)
        let nodeSource = SourceBean(api: "/spider/demo/3", type: 3, jar: "https://example.com/index.js.md5")
        XCTAssertTrue(nodeSource.isSupportedInSwift)
    }

    func testCatVodBundleURLRecognition() {
        XCTAssertTrue(SpiderGatewayService.isCatVodBundleURL("https://example.com/cat/index.js"))
        XCTAssertTrue(SpiderGatewayService.isCatVodBundleURL("https://example.com/cat/index.js.md5"))
        XCTAssertTrue(
            SpiderGatewayService.isCatVodBundleURL(
                "http://demo:secret@example.com/cat/index.js.md5"
            )
        )
        XCTAssertFalse(SpiderGatewayService.isCatVodBundleURL("https://example.com/config.json"))
        // 本地导入包：相对标识与旧绝对 file 路径都认。
        XCTAssertTrue(SpiderGatewayService.isCatVodBundleURL("file:///tmp/index.js"))
        XCTAssertTrue(SpiderGatewayService.isCatVodBundleURL(
            "local-bundle://index.js?sha256=" + String(repeating: "a", count: 64)))
    }

    func testRecommendationCatalogIsBrowsableWithoutAdvertisingResourceSearch() {
        let source = SourceBean(key: "catalog", api: "/spider/douban/3",
                                searchable: 1, quickSearch: 1, type: 3,
                                jar: "https://example.com/index.js.md5")
        XCTAssertTrue(source.isRecommendationCatalog)
        XCTAssertFalse(source.isSearchable)
        XCTAssertFalse(source.isQuickSearchEnabled)
    }

    func testRecommendationCatalogClassificationDoesNotUseDisplayName() {
        let playable = SourceBean(name: "豆瓣", api: "/spider/playable/3", quickSearch: 1,
                                  type: 3, jar: "https://example.com/index.js.md5")
        XCTAssertFalse(playable.isRecommendationCatalog)
        XCTAssertTrue(playable.isSearchable)
        XCTAssertTrue(playable.isQuickSearchEnabled)
        XCTAssertFalse(SourceBean(api: "/spider/douban/3", type: 4).isRecommendationCatalog)
    }

    func testDateNoticeAndDisabledSourcesDoNotConsumeSearchSlots() {
        let notice = SourceBean(key: "notice", api: "/spider/gengxin/3", quickSearch: 1,
                                type: 3, jar: SourceBean.cloudPanBundleURL)
        let disabled = SourceBean(key: "disabled", api: "https://example.test/disabled", searchable: 0)
        let movie = SourceBean(key: "movie", api: "https://example.test/movies")
        XCTAssertFalse(notice.isSearchable)
        XCTAssertEqual(SourceService.prioritizedSearchSources(
            [notice, disabled, movie], homeSource: nil, limit: 1
        ).map(\.key), [movie.key])
    }

    func testVerificationFailedSourcesSearchLast() {
        let home = SourceBean(key: "home", api: "https://example.test/home")
        let bad = SourceBean(key: "bad", api: "https://example.test/bad")
        let good = SourceBean(key: "good", api: "https://example.test/good")
        let unknown = SourceBean(key: "unknown", api: "https://example.test/unknown")
        let ordered = SourceService.prioritizedSearchSources(
            [home, bad, good, unknown], homeSource: home,
            verificationRanks: ["bad": 3, "good": 0])
        XCTAssertEqual(ordered.map(\.key), ["home", "good", "unknown", "bad"])
    }

    func testSearchAggregatorsRunEarlyDespiteQuickSearchOff() {
        // TG搜/盘搜配置 quickSearch=0：按普通站排序会被快搜站整批
        // 插队排到后面批次；聚合站须进网盘优先队靠前开跑。
        let streaming = (0..<20).map {
            SourceBean(key: "stream-\($0)", api: "/spider/appv7fixture\($0)/3",
                       quickSearch: 1, type: 3, jar: SourceBean.cloudPanBundleURL)
        }
        let tgSou = SourceBean(key: "nodejs_tgsou", name: "🔍 TG搜",
                               api: "/spider/tgsou/3", quickSearch: 0,
                               type: 3, jar: SourceBean.cloudPanBundleURL)
        let panSou = SourceBean(key: "nodejs_pansou", name: "🔍 盘搜",
                                api: "/spider/pansou/3", quickSearch: 0,
                                type: 3, jar: SourceBean.cloudPanBundleURL)
        let ordered = SourceService.prioritizedSearchSources(
            streaming + [tgSou, panSou], homeSource: streaming[0])
        XCTAssertTrue(tgSou.isSearchAggregator)
        XCTAssertEqual(Set(ordered.map(\.key)).count, ordered.count)
        let tgIndex = ordered.firstIndex { $0.key == tgSou.key } ?? .max
        let panIndex = ordered.firstIndex { $0.key == panSou.key } ?? .max
        XCTAssertLessThan(tgIndex, 6)
        XCTAssertLessThan(panIndex, 9)
    }

    func testSearchAggregatorApiVariants() {
        // 各接口 api 形态不一：nodejs_ 前缀、尾斜杠、
        // 大小写都须识别为聚合站进优先队，精确匹配漏判
        // 会让 TG搜又排到普通站后面。
        for api in ["/spider/tgsou/3", "/spider/nodejs_tgsou/3",
                    "/spider/TGSOU/3/", " /spider/tgsou/3 "] {
            let source = SourceBean(
                key: "x", name: "聚合", api: api, type: 3)
            XCTAssertEqual(source.searchAggregatorKind, "tgsou", api)
        }
        let byName = SourceBean(
            key: "nodejs_abc", name: "🔍 TG搜",
            api: "/spider/abc/3", type: 3)
        XCTAssertEqual(byName.searchAggregatorKind, "tgsou")
        let regular = SourceBean(
            key: "nodejs_muou", name: "木偶|4K",
            api: "/spider/muou/3", type: 3)
        XCTAssertNil(regular.searchAggregatorKind)
    }

    func testCatVodShareCatalogsCannotCrowdStreamingSourcesOutOfSearch() {
        let shares = (0..<12).map {
            SourceBean(key: "share-\($0)", api: "/spider/kuaiying/3", quickSearch: 1,
                       type: 3, jar: SourceBean.cloudPanBundleURL)
        }
        let streaming = (0..<12).map {
            SourceBean(key: "stream-\($0)", api: "/spider/appv7fixture\($0)/3", quickSearch: 1,
                       type: 3, jar: SourceBean.cloudPanBundleURL)
        }
        let sources = SourceService.prioritizedSearchSources(
            shares + streaming + [.cloudPan, .kkPanSearch], homeSource: shares[0], limit: 12
        )
        XCTAssertEqual(sources.count, 12)
        XCTAssertEqual(sources.first?.key, shares[0].key)
        XCTAssertTrue(sources.contains { $0.key == SourceBean.cloudPanKey })
        XCTAssertTrue(sources.contains { $0.key == SourceBean.kkPanSearchKey })
        XCTAssertGreaterThanOrEqual(sources.filter { $0.key.hasPrefix("stream-") }.count, 6)
        XCTAssertGreaterThan(sources.filter { $0.key.hasPrefix("share-") }.count, 1)
        XCTAssertEqual(Set(sources.map(\.key)).count, sources.count)
    }

    func testQuarkPlaybackNoticeIsKnownAndDoesNotDisplayArbitraryUpstreamText() {
        XCTAssertEqual(SpiderGatewayService.playbackNotice(from: [
            "playbackNotice": "quark-original-size-limit"
        ]), .quarkOriginalSizeLimit)
        XCTAssertNil(SpiderGatewayService.playbackNotice(from: ["playbackNotice": "remote-secret"]))
    }

    func testPlaybackDiagnosticAndLocalProxyParsing() {
        // 百度探活诊断透传：去控制字符、限长；localProxy 布尔/数字。
        XCTAssertEqual(SpiderGatewayService.playbackDiagnostic(from: [
            "diagnostic": "百度直链探活 胜出=无\n伪造段"
        ]), "百度直链探活 胜出=无伪造段")
        XCTAssertNil(SpiderGatewayService.playbackDiagnostic(from: [:]))
        XCTAssertEqual(
            SpiderGatewayService.playbackDiagnostic(from: [
                "diagnostic": String(repeating: "x", count: 900)
            ])?.count, 600)
        XCTAssertTrue(SpiderGatewayService.playbackLocalProxy(from: [
            "localProxy": true]))
        XCTAssertTrue(SpiderGatewayService.playbackLocalProxy(from: [
            "localProxy": NSNumber(value: 1)]))
        XCTAssertFalse(SpiderGatewayService.playbackLocalProxy(from: [:]))
    }

    func testSpiderPlaybackQualityOptionsAreParsedAndDeduplicated() {
        let options = SpiderGatewayService.playbackQualityOptions(from: [
            "qualityOptions": [
                ["name": "4K", "url": "https://video.example/4k.mp4"],
                ["name": "高清", "url": "https://video.example/high.mp4"],
                ["name": "重复", "url": "https://video.example/4k.mp4"],
                ["name": "", "url": "https://video.example/invalid.mp4"]
            ]
        ])

        XCTAssertEqual(options, [
            SpiderPlaybackQualityOption(name: "4K", url: "https://video.example/4k.mp4"),
            SpiderPlaybackQualityOption(name: "高清", url: "https://video.example/high.mp4")
        ])
    }

    func testPlaybackHeadersAllFormsAndSiteMerge() {
        // header JSON 字符串 + headers 对象覆盖 + 顶层 UA +
        // 站点头补缺（Android extractPlayHeaders/mergeSiteHeaders）。
        let headers = SpiderGatewayService.playbackHeaders(from: [
            "header": "{\"Referer\":\"https://a.example/\",\"Cookie\":\"c=1\"}",
            "headers": ["referer": "https://b.example/"],
            "user-agent": "FixtureUA"
        ], siteHeader: ["User-Agent": "SiteUA", "X-Site": "1"])
        XCTAssertEqual(headers["referer"], "https://b.example/")
        XCTAssertEqual(headers["Cookie"], "c=1")
        XCTAssertEqual(headers["User-Agent"], "FixtureUA")
        XCTAssertEqual(headers["X-Site"], "1")
        // 非字符串值强转、成对数组形态。
        XCTAssertEqual(
            SpiderGatewayService.sanitizedHeaders(["X-Num": 42])["X-Num"], "42")
        XCTAssertEqual(
            SpiderGatewayService.sanitizedHeaders(
                ["User-Agent", "PairUA"])["User-Agent"], "PairUA")
    }

    func testNormalizedPlaybackURLPairsAndPrefixes() {
        XCTAssertEqual(
            SpiderGatewayService.normalizedPlaybackURL(from: [
                "url": ["高清", "https://v.example/a.m3u8",
                        "标清", "https://v.example/b.m3u8"]
            ]), "https://v.example/a.m3u8")
        XCTAssertEqual(
            SpiderGatewayService.normalizedPlaybackURL(from: [
                "url": "//v.example/a.m3u8"
            ]), "http://v.example/a.m3u8")
        XCTAssertEqual(
            SpiderGatewayService.normalizedPlaybackURL(from: [
                "url": "[\"高清\",\"https://v.example/a.m3u8\"]"
            ]), "https://v.example/a.m3u8")
    }

#if os(macOS)
    func testEmbeddedGatewayCanStartAndStop() async throws {
        defer {
            EmbeddedSpiderGateway.shared.stop()
        }
        SpiderGatewaySettings.useEmbeddedGateway(at: nil)
        XCTAssertEqual(SpiderGatewaySettings.baseURL, "")

        let url = try await EmbeddedSpiderGateway.shared.ensureStarted()
        XCTAssertTrue(url.hasPrefix("http://127.0.0.1:"))
        XCTAssertEqual(SpiderGatewaySettings.baseURL, url)
        XCTAssertEqual(SpiderGatewaySettings.token.count, 64)

        SpiderGatewaySettings.useEmbeddedGateway(at: nil)
        XCTAssertEqual(SpiderGatewaySettings.baseURL, "")
        let reusedURL = try await EmbeddedSpiderGateway.shared.ensureStarted()
        XCTAssertEqual(reusedURL, url)
        XCTAssertEqual(SpiderGatewaySettings.baseURL, url)
        XCTAssertEqual(SpiderGatewaySettings.token.count, 64)

        EmbeddedSpiderGateway.shared.stop()
        XCTAssertEqual(SpiderGatewaySettings.baseURL, "")
        XCTAssertEqual(SpiderGatewaySettings.token, "")
    }

    func testEmbeddedGatewayAuthenticationTokensAreUnique() throws {
        let first = try EmbeddedSpiderGateway.makeAuthenticationToken()
        let second = try EmbeddedSpiderGateway.makeAuthenticationToken()

        XCTAssertEqual(first.count, 64)
        XCTAssertEqual(second.count, 64)
        XCTAssertNotEqual(first, second)
        XCTAssertTrue(first.allSatisfy { $0.isHexDigit })
    }

    func testEmbeddedGatewayBootstrapEncodesSecretsWithoutEnvironmentSyntax() throws {
        let data = try EmbeddedSpiderGateway.bootstrapData(
            authenticationToken: "ephemeral-token",
            cloudConfig: ["quarkCookie": "private-cookie"],
            allowedBundleURLs: ["https://example.com/cat.js?token=private"]
        )
        let value = try XCTUnwrap(
            JSONSerialization.jsonObject(with: data) as? [String: Any]
        )
        let cloudConfig = try XCTUnwrap(value["cloudConfig"] as? [String: String])

        XCTAssertEqual(value["token"] as? String, "ephemeral-token")
        XCTAssertEqual(value["nodeBundleAllowChecksumRedirects"] as? Bool, true)
        XCTAssertEqual(cloudConfig["quarkCookie"], "private-cookie")
        XCTAssertEqual(
            value["nodeBundleAllowedURLs"] as? [String],
            ["https://example.com/cat.js?token=private"]
        )
        XCTAssertFalse(String(decoding: data, as: UTF8.self).contains("SPIDER_GATEWAY_TOKEN="))
    }

    func testEmbeddedGatewayRejectsOversizedBootstrap() {
        XCTAssertThrowsError(
            try EmbeddedSpiderGateway.bootstrapData(
                authenticationToken: "token",
                cloudConfig: [
                    "quarkCookie": String(
                        repeating: "x",
                        count: EmbeddedSpiderGateway.maximumBootstrapBytes
                    )
                ]
            )
        ) { error in
            guard case EmbeddedSpiderGatewayError.bootstrapTooLarge(let maximumBytes) = error else {
                return XCTFail("Unexpected error: \(error)")
            }
            XCTAssertEqual(maximumBytes, EmbeddedSpiderGateway.maximumBootstrapBytes)
        }
    }

    func testEmbeddedGatewayOnlyInheritsNonSensitiveProcessEnvironment() {
        let environment = EmbeddedSpiderGateway.sanitizedProcessEnvironment([
            "PATH": "/usr/bin:/bin",
            "TMPDIR": "/private/tmp/example",
            "LANG": "zh_CN.UTF-8",
            "GITHUB_TOKEN": "private-token",
            "TVBOX_CLOUD_CONFIG": "private-cookie",
            "SPIDER_GATEWAY_TOKEN": "private-gateway-token"
        ])

        XCTAssertEqual(environment["PATH"], "/usr/bin:/bin")
        XCTAssertEqual(environment["TMPDIR"], "/private/tmp/example")
        XCTAssertEqual(environment["LANG"], "zh_CN.UTF-8")
        XCTAssertNil(environment["GITHUB_TOKEN"])
        XCTAssertNil(environment["TVBOX_CLOUD_CONFIG"])
        XCTAssertNil(environment["SPIDER_GATEWAY_TOKEN"])
    }

    func testEmbeddedGatewayForceKillsProcessThatIgnoresTermination() async throws {
        let process = Process()
        let readyPipe = Pipe()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = [
            "-c",
            "trap '' TERM; echo ready; exec /usr/bin/yes >/dev/null"
        ]
        process.standardOutput = readyPipe
        process.standardError = FileHandle.nullDevice
        let terminated = expectation(description: "unresponsive process terminated")
        process.terminationHandler = { _ in terminated.fulfill() }
        try process.run()
        defer {
            if process.isRunning {
                process.interrupt()
            }
        }
        let readyData = try XCTUnwrap(
            try readyPipe.fileHandleForReading.read(upToCount: 6)
        )
        XCTAssertEqual(String(decoding: readyData, as: UTF8.self), "ready\n")

        EmbeddedSpiderGateway.terminateProcess(process, forceAfter: 0.05)
        await fulfillment(of: [terminated], timeout: 2)

        XCTAssertFalse(process.isRunning)
        XCTAssertEqual(process.terminationReason, .uncaughtSignal)
        XCTAssertEqual(process.terminationStatus, SIGKILL)
    }

    func testGatewayStartupWaiterRejectsUnboundedOutput() async {
        let waiter = GatewayStartupWaiter(maximumOutputBytes: 4)
        waiter.consume(Data("12345".utf8))

        do {
            _ = try await waiter.wait(timeoutNanoseconds: 1_000_000_000)
            XCTFail("Expected startup output limit failure")
        } catch EmbeddedSpiderGatewayError.startupOutputTooLarge(let maximumBytes) {
            XCTAssertEqual(maximumBytes, 4)
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    func testEmbeddedGatewayListeningURLParsing() {
        XCTAssertEqual(
            EmbeddedSpiderGateway.listeningURL(
                in: "log line\nSpider Gateway listening on http://127.0.0.1:54321\n"
            ),
            "http://127.0.0.1:54321"
        )
        XCTAssertNil(
            EmbeddedSpiderGateway.listeningURL(
                in: "Spider Gateway listening on http://0.0.0.0:54321"
            )
        )
    }

    func testEmbeddedGatewayAllowlistStripsCredentialsAndScopesManifestPair() {
        let urls = EmbeddedSpiderGateway.allowedCatVodBundleURLs(
            for: "http://demo:secret@example.com/cat/index.js.md5#fragment"
        )

        XCTAssertTrue(urls.contains(SourceBean.cloudPanBundleURL))
        XCTAssertTrue(urls.contains(SourceBean.cloudPanBundleURL + ".md5"))
        XCTAssertTrue(urls.contains("http://example.com/cat/index.js.md5"))
        XCTAssertTrue(urls.contains("http://example.com/cat/index.js"))
        XCTAssertFalse(urls.contains { $0.contains("demo") || $0.contains("secret") })
    }
#endif

    func testNodeCatVodSourceIsGatewayCompatible() {
        let source = SourceBean(
            api: "/spider/douban/3",
            type: 3,
            jar: "https://example.com/cat/index.js.md5"
        )
        XCTAssertTrue(source.isSpiderGatewayCompatible)
        XCTAssertEqual(source.typeDescription, "Node")
    }

    func testBuiltInCloudPanSourceIsSearchOnlyAndSupportedOnMacOS() {
        let source = SourceBean.cloudPan
        XCTAssertEqual(source.key, "builtin_cloudpan")
        XCTAssertEqual(source.api, "/spider/cloudpan/3")
        XCTAssertTrue(source.isSearchable)
        XCTAssertTrue(source.isQuickSearchEnabled)
        XCTAssertTrue(source.isSearchOnly)
        XCTAssertFalse(source.isFilterable)
#if os(macOS)
        XCTAssertTrue(source.isSupportedInSwift)
        XCTAssertFalse(source.isHomeEligible)
#endif
    }

    func testFanTaiYingSixVGuardUsesNodeCompatibilitySource() {
        let source = SourceBean(
            key: "新6V",
            name: "新6V",
            api: "csp_SixVGuard",
            type: 3,
            ext: "https://www.xb6v.com/",
            jar: "https://example.com/fan.txt"
        ).applyingNodeCompatibility()

        XCTAssertEqual(source.api, "/spider/xb6v/3")
        XCTAssertEqual(source.jar, "https://raw.githubusercontent.com/qist/tvbox/master/cat/dist/index.js")
        XCTAssertEqual(source.ext, "https://www.xb6v.com/")
        XCTAssertTrue(source.isSupportedInSwift)
    }

    func testFanTaiYingKuafuSearchUsesNodeCompatibilitySource() {
        let source = SourceBean(
            key: "YpanSo",
            name: "盘她｜夸父",
            api: "csp_YpanSoGuard",
            type: 3,
            jar: "https://example.com/fan.txt"
        ).applyingNodeCompatibility()

        XCTAssertEqual(source.api, SourceBean.panSearchAPI)
        XCTAssertEqual(source.jar, SourceBean.cloudPanBundleURL)
        XCTAssertTrue(source.ext?.contains("\"engine\":\"kuafu\"") == true)
        XCTAssertTrue(source.isSearchOnly)
        XCTAssertFalse(source.isHomeEligible)
    }

    func testFanTaiYingPanSouPreservesObjectExtension() {
        let source = SourceBean(
            key: "JPan",
            name: "易搜｜四盘",
            api: "csp_S_zpsGuard",
            type: 3,
            ext: #"{"siteUrl":"https://so.252035.xyz/"}"#,
            jar: "https://example.com/fan.txt"
        ).applyingNodeCompatibility()

        XCTAssertEqual(source.api, SourceBean.panSearchAPI)
        XCTAssertTrue(source.ext?.contains("\"engine\":\"pansou\"") == true)
        XCTAssertTrue(source.ext?.contains("https:\\/\\/so.252035.xyz\\/") == true)
    }

    func testQistQuarkGuardAliasesUseNativePanSearchImplementations() {
        let miPan = SourceBean(
            key: "米搜",
            api: "csp_MIPanSoGuard",
            type: 3,
            jar: "https://example.com/fan.txt"
        ).applyingNodeCompatibility()
        let quarkSearch = SourceBean(
            key: "夸搜",
            api: "csp_PanSearchGuard",
            type: 3,
            ext: #"{"pan":"quark"}"#,
            jar: "https://example.com/fan.txt"
        ).applyingNodeCompatibility()
        let quarkPanSo = SourceBean(
            key: "QuarkPanso",
            api: "csp_QuarkPanso",
            type: 3,
            jar: "https://example.com/fan.txt"
        ).applyingNodeCompatibility()

        XCTAssertTrue(miPan.ext?.contains("\"engine\":\"kuafu\"") == true)
        XCTAssertTrue(quarkSearch.ext?.contains("\"engine\":\"pansou\"") == true)
        XCTAssertTrue(quarkPanSo.ext?.contains("\"engine\":\"pansou\"") == true)
        XCTAssertTrue([miPan, quarkSearch, quarkPanSo].allSatisfy(\.isSearchOnly))
    }

    func testQistFunletuJarAndDRPYScriptsUseNativePanSearchImplementations() {
        let jarSource = SourceBean(
            key: "Funletu",
            api: "csp_Funletu",
            type: 3,
            ext: "./lib/token.json",
            jar: "https://example.com/fan.txt"
        ).applyingNodeCompatibility()
        let drpySource = SourceBean(
            key: "drpy_js_趣盤搜",
            api: "./lib/drpy2.min.js",
            type: 3,
            ext: "./js/funletu.js",
            jar: "https://example.com/fan.txt"
        ).applyingNodeCompatibility()
        let yyetsSource = SourceBean(
            key: "drpy_js_yyets",
            api: "./lib/drpy2.min.js",
            type: 3,
            ext: "./js/yyets.js",
            jar: "https://example.com/fan.txt"
        ).applyingNodeCompatibility()

        XCTAssertTrue(jarSource.ext?.contains("\"engine\":\"funletu\"") == true)
        XCTAssertTrue(drpySource.ext?.contains("\"engine\":\"funletu\"") == true)
        XCTAssertTrue(yyetsSource.ext?.contains("\"engine\":\"yyets\"") == true)
        XCTAssertTrue([jarSource, drpySource, yyetsSource].allSatisfy(\.isSearchOnly))
    }

    func testQistKKPansScriptAndBuiltInSourceUseNativeQuarkSearch() {
        let source = SourceBean(
            key: "drpy_js_KK網盤",
            name: "KK網盤｜磁力",
            api: "./lib/drpy2.min.js",
            type: 3,
            ext: "./js/kkpans.js",
            jar: "https://example.com/fan.txt"
        ).applyingNodeCompatibility()

        XCTAssertEqual(source.api, SourceBean.panSearchAPI)
        XCTAssertTrue(source.ext?.contains("\"engine\":\"kkpans\"") == true)
        XCTAssertTrue(source.isSearchOnly)
        XCTAssertFalse(source.isHomeEligible)

        let builtIn = SourceBean.kkPanSearch
        XCTAssertEqual(builtIn.key, SourceBean.kkPanSearchKey)
        XCTAssertEqual(builtIn.api, SourceBean.panSearchAPI)
        XCTAssertTrue(builtIn.ext?.contains("\"engine\":\"kkpans\"") == true)
        XCTAssertTrue(builtIn.isSupportedInSwift)
    }

    func testQistQuarkShareResolvesCatalogRelativeToLoadedConfig() {
        let source = SourceBean(
            key: "QuarkShare",
            api: "csp_QuarkShare",
            type: 3,
            ext: "./lib/token.json$$$./json/quarkshare.txt",
            jar: "https://example.com/fan.txt"
        ).applyingNodeCompatibility(
            baseConfigURL: "https://raw.githubusercontent.com/qist/tvbox/master/js.json"
        )

        XCTAssertEqual(source.api, SourceBean.panSearchAPI)
        XCTAssertTrue(source.ext?.contains("\"engine\":\"quarkshare\"") == true)
        XCTAssertTrue(
            source.ext?.contains(
                "https:\\/\\/raw.githubusercontent.com\\/qist\\/tvbox\\/master\\/json\\/quarkshare.txt"
            ) == true
        )
        XCTAssertTrue(source.isSearchOnly)
    }

    func testSearchSourcesPrioritizeHomeThenQuickSourcesAndApplyLimit() {
        let regular = SourceBean(key: "regular", api: "https://example.com/regular", type: 1)
        let quick = SourceBean(key: "quick", api: "https://example.com/quick", quickSearch: 1, type: 1)
        let home = SourceBean(key: "home", api: "https://example.com/home", type: 1)
        let invalid = SourceBean(key: "invalid", api: "relative/path", quickSearch: 1, type: 1)

        let sources = SourceService.prioritizedSearchSources(
            [regular, quick, invalid, home],
            homeSource: home,
            limit: 2
        )

        XCTAssertEqual(sources.map(\.key), ["home", "quick"])
    }

    func testBuiltInCloudSearchIsNotDroppedBySearchFanoutLimit() {
        let home = SourceBean(key: "home", api: "https://example.com/home", type: 1)
        let quickSources = (0..<20).map {
            SourceBean(key: "quick-\($0)", api: "https://example.com/\($0)", quickSearch: 1, type: 1)
        }

        let sources = SourceService.prioritizedSearchSources(
            quickSources + [.cloudPan, home],
            homeSource: home,
            limit: 2
        )

        XCTAssertEqual(sources.map(\.key), ["home", SourceBean.cloudPanKey])
    }

    func testPanSearchSourcesCannotCrowdOnlineVideoSourcesOutOfNormalFanout() {
        let home = SourceBean(key: "home", api: "https://example.com/home", type: 1)
        let onlineSources = (0..<10).map {
            SourceBean(
                key: "online-\($0)",
                api: "https://example.com/\($0)",
                quickSearch: 1,
                type: 1
            )
        }
        let configuredPanSources = (0..<10).map {
            SourceBean(
                key: "pan-\($0)",
                api: SourceBean.panSearchAPI,
                quickSearch: 1,
                type: 3,
                ext: #"{"engine":"kuafu"}"#,
                jar: SourceBean.cloudPanBundleURL
            )
        }

        let sources = SourceService.prioritizedSearchSources(
            configuredPanSources + onlineSources + [.kkPanSearch, .cloudPan, home],
            homeSource: home,
            limit: 12
        )

        XCTAssertEqual(sources.first?.key, "home")
        XCTAssertEqual(
            Array(sources.dropFirst().prefix(2).map(\.key)),
            [SourceBean.cloudPanKey, SourceBean.kkPanSearchKey]
        )
        XCTAssertEqual(sources.filter { !$0.isSearchOnly }.count, 9)
        XCTAssertEqual(sources.filter(\.isSearchOnly).count, 3)
    }

    func testBuiltInCloudSearchAllowsAsyncAggregationToFinish() {
        // Spider 搜索预算 40 秒（网关同下限），慢上游不被先掐断。
        XCTAssertEqual(
            SourceService.searchTimeoutNanoseconds(for: .cloudPan),
            40_000_000_000
        )
        XCTAssertEqual(
            SourceService.searchTimeoutNanoseconds(
                for: SourceBean(key: "spider", api: "/spider/demo/3", type: 3,
                                jar: SourceBean.cloudPanBundleURL)
            ),
            40_000_000_000
        )
        XCTAssertEqual(
            SourceService.searchTimeoutNanoseconds(
                for: SourceBean(key: "regular", api: "https://example.com/api", type: 1)
            ),
            12_000_000_000
        )
        XCTAssertEqual(SourceService.searchMaxConcurrency, 8)
        XCTAssertEqual(SourceService.searchHTTPMaxConcurrency, 10)
    }

    func testGlobalSearchCoversAllSearchableSourcesWithoutLimit() {
        // 全站搜：远超旧 12 个上限的站源一个不落，主页源排最前。
        let home = SourceBean(key: "home", api: "https://example.com/home", type: 1)
        let online = (0..<40).map {
            SourceBean(key: "online-\($0)", api: "https://example.com/\($0)",
                       quickSearch: 1, type: 1)
        }
        let pan = (0..<10).map {
            SourceBean(key: "pan-\($0)", api: SourceBean.panSearchAPI, quickSearch: 1,
                       type: 3, ext: #"{"engine":"kuafu"}"#, jar: SourceBean.cloudPanBundleURL)
        }
        let sources = SourceService.prioritizedSearchSources(
            pan + online + [.kkPanSearch, .cloudPan, home], homeSource: home
        )
        XCTAssertEqual(sources.count, 53)
        XCTAssertEqual(Set(sources.map(\.key)).count, 53)
        XCTAssertEqual(sources.first?.key, "home")
        // 首波 8 站：主页 + 网盘聚合至多 3 站（cloudPan >
        // kkPanSearch > 配置盘搜）+ 快搜在线站，网盘慢站
        // 不堵满首波；其余站原序后台继续，一个不落。
        XCTAssertEqual(sources[1].key, SourceBean.cloudPanKey)
        XCTAssertEqual(sources[2].key, SourceBean.kkPanSearchKey)
        let firstWave = Array(sources.prefix(SourceService.searchFirstWaveCount))
        XCTAssertLessThanOrEqual(
            firstWave.filter { $0.isSearchOnly || $0.isSearchAggregator }.count, 3)
    }

    func testGlobalSearchDeduplicatesSameKeyAndDropsIneligible() {
        let first = SourceBean(key: "dup", api: "https://example.com/first", type: 1)
        let second = SourceBean(key: "dup", api: "https://example.com/second", type: 1)
        let disabled = SourceBean(key: "disabled", api: "https://example.com/off",
                                  searchable: 0, type: 1)
        let invalid = SourceBean(key: "invalid", api: "relative/path", type: 1)
        let sources = SourceService.prioritizedSearchSources(
            [first, second, disabled, invalid], homeSource: nil
        )
        XCTAssertEqual(sources.map(\.key), ["dup"])
        XCTAssertEqual(sources.first?.api, "https://example.com/first")
    }

    func testSearchWatchdogScalesWithSourceCount() {
        // 小站数保留 60 秒下限；全站搜按波次推导，不被固定时限腰斩。
        XCTAssertEqual(SourceService.searchWatchdogNanoseconds(sourceCount: 0), 60_000_000_000)
        XCTAssertEqual(SourceService.searchWatchdogNanoseconds(sourceCount: 4), 60_000_000_000)
        // Spider 车道 8 路：12 站 2 波、60 站 8 波。
        XCTAssertEqual(SourceService.searchWatchdogNanoseconds(sourceCount: 12), 95_000_000_000)
        XCTAssertEqual(SourceService.searchWatchdogNanoseconds(sourceCount: 60), 335_000_000_000)
    }

    func testSearchFirstWavePromotesPlayedQuickAndFastSources() {
        // 首波选站：播放成功 > 快搜+历史快 > 未知 > 已知慢；
        // 其余站一个不落、保持原序后台继续（全站口径不变）。
        let home = SourceBean(key: "home", api: "https://example.com/home", type: 1)
        let played = SourceBean(key: "played", api: "/spider/played/3", type: 3,
                                jar: SourceBean.cloudPanBundleURL)
        let fast = SourceBean(key: "fast", api: "/spider/fast/3", quickSearch: 1,
                              type: 3, jar: SourceBean.cloudPanBundleURL)
        let slow = SourceBean(key: "slow", api: "/spider/slow/3", quickSearch: 1,
                              type: 3, jar: SourceBean.cloudPanBundleURL)
        let fillers = (0..<16).map {
            SourceBean(key: "filler-\($0)", api: "/spider/filler\($0)/3",
                       type: 3, jar: SourceBean.cloudPanBundleURL)
        }
        let signals: [String: SourceSearchSignal] = [
            "played": .init(played: true, latencyMs: 4000),
            "fast": .init(played: false, latencyMs: 1000),
            "slow": .init(played: false, latencyMs: 20000)
        ]
        let ordered = SourceService.prioritizedSearchSources(
            fillers + [slow, fast, played, home], homeSource: home,
            searchSignals: signals)
        XCTAssertEqual(ordered.count, 20)
        XCTAssertEqual(Set(ordered.map(\.key)).count, 20)
        let firstWaveKeys = ordered.prefix(SourceService.searchFirstWaveCount).map(\.key)
        XCTAssertEqual(firstWaveKeys.first, "played")
        XCTAssertTrue(firstWaveKeys.contains("home"))
        XCTAssertTrue(firstWaveKeys.contains("fast"))
        XCTAssertFalse(firstWaveKeys.contains("slow"))
        // 首波依据可诊断：播放/快搜/耗时都记进描述。
        let description = SourceService.searchFirstWaveDescription(
            Array(ordered.prefix(3)), homeKey: home.key, signals: signals)
        XCTAssertTrue(description.contains("播"))
        XCTAssertTrue(description.contains("耗时"))
    }

    func testSearchFirstWaveCapsPanAggregators() {
        // 网盘聚合再多也只占首波 3 席，在线站进得来首屏。
        let home = SourceBean(key: "home", api: "https://example.com/home", type: 1)
        let pan = (0..<10).map {
            SourceBean(key: "pan-\($0)", api: SourceBean.panSearchAPI, quickSearch: 1,
                       type: 3, ext: #"{"engine":"kuafu"}"#,
                       jar: SourceBean.cloudPanBundleURL)
        }
        let online = (0..<10).map {
            SourceBean(key: "online-\($0)", api: "https://example.com/\($0)",
                       quickSearch: 1, type: 1)
        }
        let ordered = SourceService.prioritizedSearchSources(
            pan + online + [home], homeSource: home)
        XCTAssertEqual(ordered.count, 21)
        let firstWave = Array(ordered.prefix(SourceService.searchFirstWaveCount))
        XCTAssertEqual(firstWave.filter(\.isSearchOnly).count, 3)
        XCTAssertGreaterThanOrEqual(firstWave.filter { !$0.isSearchOnly }.count, 5)
    }

    func testRecommendationAndUpdateCatalogsAreNotHomeEligible() {
        let douban = SourceBean(key: "douban", api: "/spider/douban/3", type: 3,
                                jar: SourceBean.cloudPanBundleURL)
        let gengxin = SourceBean(key: "gengxin", api: "/spider/gengxin/3", type: 3,
                                 jar: SourceBean.cloudPanBundleURL)
        XCTAssertFalse(douban.isHomeEligible)
        XCTAssertFalse(gengxin.isHomeEligible)
        XCTAssertFalse(douban.isSearchable)
        XCTAssertFalse(gengxin.isSearchable)
    }

    func testFlexibleIntAcceptsBoolAndStringBool() throws {
        func decode(_ json: String) throws -> Int {
            try JSONDecoder().decode(FlexibleInt.self, from: Data(json.utf8)).value
        }
        XCTAssertEqual(try decode("true"), 1)
        XCTAssertEqual(try decode("false"), 0)
        XCTAssertEqual(try decode("\"true\""), 1)
        XCTAssertEqual(try decode("1"), 1)
        XCTAssertEqual(try decode("\"0\""), 0)
    }

    func testPruneSearchSelectedSourceKeysDropsStaleKeys() {
        let defaults = UserDefaults.standard
        let previous = defaults.string(forKey: "search_selected_source_keys")
        defer {
            if let previous {
                defaults.set(previous, forKey: "search_selected_source_keys")
            } else {
                defaults.removeObject(forKey: "search_selected_source_keys")
            }
        }
        defaults.set("keep,stale,also-keep", forKey: "search_selected_source_keys")
        ApiConfig.pruneSearchSelectedSourceKeys(validKeys: ["keep", "also-keep"])
        XCTAssertEqual(
            defaults.string(forKey: "search_selected_source_keys"), "keep,also-keep"
        )
        ApiConfig.pruneSearchSelectedSourceKeys(validKeys: [])
        XCTAssertEqual(defaults.string(forKey: "search_selected_source_keys"), "")
    }

    func testRecommendationSortDoesNotCollideWithProviderHomeCategory() {
        let recommendation = MovieSort.SortData.home()
        let providerCategory = MovieSort.SortData(id: "home", name: "首页")

        XCTAssertTrue(recommendation.isRecommendation)
        XCTAssertFalse(providerCategory.isRecommendation)
        XCTAssertNotEqual(recommendation.id, providerCategory.id)
    }

    func testLocalConfigPresetDecoding() throws {
        let json = #"[{"id":"example","name":"示例","url":"https://example.com/config.json","compatibility":"原生可用","note":"仅用于测试"}]"#
        let preset = try XCTUnwrap(TVBoxConfigPreset.decode(from: Data(json.utf8)).first)

        XCTAssertEqual(preset.id, "example")
        XCTAssertEqual(preset.url, "https://example.com/config.json")
        XCTAssertTrue(preset.compatibility.isSelectable)
    }

    func testLocalConfigPresetAcceptsMacOSNativeCompatibilityAlias() throws {
        let json = #"[{"id":"node","name":"Node","url":"https://example.com/index.js","compatibility":"macOS 原生运行","note":"仅用于测试"}]"#
        let preset = try XCTUnwrap(TVBoxConfigPreset.decode(from: Data(json.utf8)).first)

        XCTAssertEqual(preset.compatibility, .native)
        XCTAssertTrue(preset.compatibility.isSelectable)
    }

    func testMalformedPresetDoesNotHideOtherPresets() throws {
        let json = """
        [
          {"id":"broken","name":"坏数据","url":"https://example.com/broken","compatibility":"未知状态","note":"忽略"},
          {"id":"valid","name":"可用","url":"https://example.com/valid","compatibility":"部分兼容","note":"保留"}
        ]
        """
        let presets = TVBoxConfigPreset.decode(from: Data(json.utf8))

        XCTAssertEqual(presets.map(\.id), ["valid"])
    }

    @MainActor
    func testMatchingPresetUsesNormalizedURL() throws {
        let json = #"[{"id":"demo","name":"示例","url":"https://example.com/config.json","compatibility":"原生可用","note":"仅用于测试"}]"#
        let preset = try XCTUnwrap(TVBoxConfigPreset.decode(from: Data(json.utf8)).first)

        let match = SettingsViewModel.matchingPreset(
            for: "https://example.com/config.json ",
            in: [preset]
        )

        XCTAssertEqual(match?.id, "demo")
    }

    @MainActor
    func testManualURLDoesNotMatchBuiltInPreset() throws {
        let json = #"[{"id":"demo","name":"示例","url":"https://example.com/config.json","compatibility":"原生可用","note":"仅用于测试"}]"#
        let preset = try XCTUnwrap(TVBoxConfigPreset.decode(from: Data(json.utf8)).first)

        let match = SettingsViewModel.matchingPreset(
            for: "https://example.com/manual.json",
            in: [preset]
        )

        XCTAssertNil(match)
    }

    @MainActor
    func testLoadedConfigInspectionReportsPartialCompatibility() {
        let sources = [
            SourceBean(key: "json", name: "JSON", api: "https://example.com/api", type: 1),
            SourceBean(key: "unknown", name: "未知", api: "custom", type: 99)
        ]

        let result = SettingsViewModel.inspectLoadedConfig(
            entryURL: "https://example.com/config.json",
            sources: sources
        )

        XCTAssertEqual(result.configurationProtocol, "TVBox JSON")
        XCTAssertEqual(result.compatibility, .partial)
        XCTAssertEqual(result.supportedSourceCount, 1)
        XCTAssertEqual(result.totalSourceCount, 2)
        XCTAssertEqual(result.sourceProtocols, ["JSON", "未知"])
    }

    @MainActor
    func testConfigurationProtocolCanBeInferredBeforeLoading() {
        XCTAssertEqual(
            SettingsViewModel.inferredConfigurationProtocol(
                for: "https://example.com/config.json"
            ),
            "TVBox JSON"
        )
        XCTAssertEqual(
            SettingsViewModel.inferredConfigurationProtocol(
                for: "https://example.com/index.js.md5"
            ),
            "CatVod JavaScript"
        )
    }

    func testSavedVodConfigRoundTripKeepsPrivateListMetadata() throws {
        let config = SavedVodConfig(
            name: "示例配置",
            url: "https://example.com/config.json",
            configurationProtocol: "TVBox JSON",
            sourceProtocols: ["JSON", "Node"],
            compatibility: .compatible,
            supportedSourceCount: 8,
            totalSourceCount: 8
        )

        let encoded = try SavedVodConfig.encode([config])
        let decoded = try XCTUnwrap(SavedVodConfig.decode(from: encoded).first)

        XCTAssertEqual(decoded.id, config.id)
        XCTAssertEqual(decoded.url, config.url)
        XCTAssertEqual(decoded.sourceProtocols, ["JSON", "Node"])
        XCTAssertEqual(decoded.compatibility, .compatible)
    }

    func testCMSRequestQueryOverridesPresetDefaults() {
        let merged = SourceService.mergingQueryItems(
            existing: [
                URLQueryItem(name: "ac", value: "list"),
                URLQueryItem(name: "token", value: "demo")
            ],
            incoming: [
                URLQueryItem(name: "ac", value: "class"),
                URLQueryItem(name: "pg", value: "1")
            ]
        )

        XCTAssertEqual(merged.filter { $0.name == "ac" }.map(\.value), ["class"])
        XCTAssertEqual(merged.first(where: { $0.name == "token" })?.value, "demo")
        XCTAssertEqual(merged.first(where: { $0.name == "pg" })?.value, "1")
    }

    func testObjectExtIsPreservedAsJSONString() throws {
        let json = #"{"sites":[{"key":"demo","type":3,"api":"csp_Demo","ext":{"token":"abc","enabled":true}}]}"#
        let config = try JSONDecoder().decode(AppConfigData.self, from: Data(json.utf8))
        let ext = try XCTUnwrap(config.sites?.first?.ext?.stringValue)
        let data = try XCTUnwrap(ext.data(using: .utf8))
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(object["token"] as? String, "abc")
        XCTAssertEqual(object["enabled"] as? Bool, true)
    }
}
