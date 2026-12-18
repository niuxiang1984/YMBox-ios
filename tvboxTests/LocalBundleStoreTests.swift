import XCTest
@testable import TVBox

/// 本地导入相对标识：旧绝对路径迁移、SHA 副本兜底恢复。
@MainActor
final class LocalBundleStoreTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(
                "LocalBundleStoreTests-\(UUID().uuidString)",
                isDirectory: true)
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    func testImportStoresRelativeIdentifierAndSHACopy() throws {
        let picked = directory.appendingPathComponent("picked.js")
        try Data("globalThis.fixture = 1;".utf8).write(to: picked)
        let store = directory.appendingPathComponent("LocalBundles")

        let identifier = try LocalBundleStore.importFile(
            at: picked, directory: store)

        let reference = try XCTUnwrap(LocalBundleStore.parse(identifier))
        XCTAssertEqual(reference.fileName, "picked.js")
        let digest = try XCTUnwrap(reference.sha256)
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: store.appendingPathComponent("picked.js").path))
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: store.appendingPathComponent(
                ".sha256/\(digest).js").path))
        XCTAssertFalse(identifier.contains(directory.path))
    }

    func testLegacyAbsolutePathMigratesToRelativeIdentifier() throws {
        let store = directory.appendingPathComponent("LocalBundles")
        try FileManager.default.createDirectory(
            at: store, withIntermediateDirectories: true)
        try Data("globalThis.fixture = 2;".utf8).write(
            to: store.appendingPathComponent("聚合音乐.js"))
        let legacy = "file:///var/mobile/Containers/Data/Application/"
            + "OLD-UUID/Library/Application%20Support/TVBox/"
            + "MobileSpiderConfig/LocalBundles/"
            + "%E8%81%9A%E5%90%88%E9%9F%B3%E4%B9%90.js"

        let migrated = LocalBundleStore.migratedReference(
            legacy, directory: store)

        let reference = try XCTUnwrap(LocalBundleStore.parse(migrated))
        XCTAssertEqual(reference.fileName, "聚合音乐.js")
        XCTAssertNotNil(reference.sha256)
        XCTAssertEqual(
            LocalBundleStore.identity(for: legacy),
            LocalBundleStore.identity(for: migrated))
        XCTAssertEqual(
            ApiConfig.normalizeConfigUrl(legacy),
            ApiConfig.normalizeConfigUrl(migrated))
    }

    func testMissingNamedFileRestoresFromSHACopy() throws {
        let store = directory.appendingPathComponent("LocalBundles")
        let picked = directory.appendingPathComponent("喜马拉雅听书.js")
        let content = Data("globalThis.fixture = 3;".utf8)
        try content.write(to: picked)
        let identifier = try LocalBundleStore.importFile(
            at: picked, directory: store)
        try FileManager.default.removeItem(
            at: store.appendingPathComponent("喜马拉雅听书.js"))

        let prepared = LocalBundleStore.prepareForLoading(
            identifier, directory: store)

        XCTAssertEqual(
            try Data(contentsOf: XCTUnwrap(prepared?.fileURL)), content)
    }

    func testImportZipPackageStoresRelativeIdentifierAndSHACopy() throws {
        let picked = directory.appendingPathComponent("猫源包.zip")
        // PK\x03\x04 魔数即可过 Swift 侧校验，解压在网关。
        try Data([0x50, 0x4B, 0x03, 0x04, 0x14, 0x00]).write(to: picked)
        let store = directory.appendingPathComponent("LocalBundles")

        let identifier = try LocalBundleStore.importFile(
            at: picked, directory: store)

        let reference = try XCTUnwrap(LocalBundleStore.parse(identifier))
        XCTAssertEqual(reference.fileName, "猫源包.zip")
        XCTAssertTrue(reference.isZipPackage)
        let digest = try XCTUnwrap(reference.sha256)
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: store.appendingPathComponent(
                ".sha256/\(digest).zip").path))
        XCTAssertTrue(SpiderGatewayService.isCatVodBundleURL(identifier))
        XCTAssertEqual(
            SavedVodConfig.displayName(for: identifier), "猫源包")
    }

    func testImportRejectsFakeZip() throws {
        let picked = directory.appendingPathComponent("fake.zip")
        try Data("not a zip".utf8).write(to: picked)
        let store = directory.appendingPathComponent("LocalBundles")

        XCTAssertThrowsError(
            try LocalBundleStore.importFile(at: picked, directory: store))
    }

    func testNonLocalReferencesAreUntouched() {
        XCTAssertNil(LocalBundleStore.parse("https://example.com/index.js"))
        XCTAssertNil(LocalBundleStore.parse("file:///tmp/index.js"))
        XCTAssertEqual(
            LocalBundleStore.migratedReference(
                " https://example.com/index.js.md5 "),
            "https://example.com/index.js.md5")
        XCTAssertTrue(SpiderGatewayService.isCatVodBundleURL(
            "local-bundle://%E8%81%9A%E5%90%88%E9%9F%B3%E4%B9%90.js"))
    }
}
