import XCTest
@testable import Kite

/// The start page: grid sizes per page size (iPhone, iPad, iPhone Duo), the picture's crop,
/// cell identities, reordering favorites, settings, the picture's decode and storage.
@MainActor
final class StartPageTests: XCTestCase {
    // MARK: Grid

    private func metrics(_ width: CGFloat, _ height: CGFloat, safe: CGFloat = 0) -> StartPageMetrics {
        StartPageMetrics.make(width: width, height: height, safeLeft: safe, safeRight: safe)
    }

    private func assertSane(_ m: StartPageMetrics, width: CGFloat, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertGreaterThanOrEqual(m.columns, 4, file: file, line: line)
        XCTAssertLessThanOrEqual(m.columns, StartPageMetrics.maxColumns, file: file, line: line)
        XCTAssertGreaterThanOrEqual(m.columnWidth, m.box, "a column holds its square", file: file, line: line)
        XCTAssertEqual(m.contentWidth, m.columnWidth * CGFloat(m.columns), file: file, line: line)
        XCTAssertGreaterThanOrEqual(m.contentX, 0, file: file, line: line)
        XCTAssertLessThanOrEqual(m.contentX + m.contentWidth, width, file: file, line: line)
    }

    func testPhoneGrid() {
        let portrait = metrics(393, 852)
        XCTAssertFalse(portrait.regular)
        XCTAssertEqual(portrait.columns, 4, "Safari: four across on a phone")
        XCTAssertEqual(portrait.box, 64)
        XCTAssertEqual(portrait.boxRadius, 18, "the Mac's 16 pt radius on its 56 pt square, scaled")
        XCTAssertEqual(portrait.icon, 36)
        assertSane(portrait, width: 393)
        XCTAssertEqual(portrait.contentX, (393 - portrait.contentWidth) / 2, accuracy: 0.5, "centered")

        // Landscape: compact height keeps the phone's squares, the safe areas stay clear.
        let landscape = metrics(852, 393, safe: 59)
        XCTAssertFalse(landscape.regular)
        XCTAssertEqual(landscape.columns, 8)
        XCTAssertGreaterThanOrEqual(landscape.contentX, 59)
        XCTAssertLessThanOrEqual(landscape.contentX + landscape.contentWidth, 852 - 59)
        assertSane(landscape, width: 852)

        let small = metrics(320, 568)
        XCTAssertEqual(small.columns, 4)
        assertSane(small, width: 320)
    }

    func testPadGrid() {
        let portrait = metrics(834, 1194)
        XCTAssertTrue(portrait.regular)
        XCTAssertEqual(portrait.box, 72)
        XCTAssertEqual(portrait.boxRadius, 21)
        XCTAssertEqual(portrait.icon, 42)
        XCTAssertEqual(portrait.columns, 7)
        assertSane(portrait, width: 834)

        let landscape = metrics(1194, 834)
        XCTAssertEqual(landscape.columns, 8)
        XCTAssertEqual(landscape.columnWidth, 125, "columns stop growing: the grid stays together")
        XCTAssertEqual(landscape.contentWidth, 1000)
        assertSane(landscape, width: 1194)

        // Split View halves and Slide Over get the phone's squares.
        for width: CGFloat in [320, 375, 507, 597] {
            let split = metrics(width, 1194)
            XCTAssertFalse(split.regular, "\(width)")
            assertSane(split, width: width)
        }
        // Every Stage Manager width in between stays sane.
        for width in stride(from: CGFloat(300), through: 1400, by: 7) {
            assertSane(metrics(width, 700), width: width)
        }
    }

    func testDuoGrid() {
        // Outer display: the phone grid.
        let outer = metrics(466, 678)
        XCTAssertFalse(outer.regular)
        XCTAssertEqual(outer.box, 64)
        XCTAssertEqual(outer.columns, 5)
        XCTAssertEqual(outer.columnWidth, 86)
        assertSane(outer, width: 466)

        // Inner display, portrait: a small tablet.
        let inner = metrics(669, 951)
        XCTAssertTrue(inner.regular)
        XCTAssertEqual(inner.box, 72)
        XCTAssertEqual(inner.columns, 6)
        XCTAssertEqual(inner.columnWidth, 103)
        assertSane(inner, width: 669)

        // Inner display, landscape.
        let wide = metrics(951, 669)
        XCTAssertTrue(wide.regular)
        XCTAssertEqual(wide.columns, 8)
        XCTAssertEqual(wide.columnWidth, 112)
        XCTAssertEqual(wide.contentWidth, 896)
        assertSane(wide, width: 951)
    }

    func testTileHeightFitsBoxAndTitle() {
        for m in [metrics(393, 852), metrics(834, 1194)] {
            let font = StartPageTileCell.titleFont(m)
            XCTAssertGreaterThanOrEqual(StartPageTileCell.height(m), m.box + m.titleGap + font.lineHeight)
        }
    }

    // MARK: Picture

    private let picture = CGSize(width: 786, height: 1180)

    /// The moon (x 0.80…0.94 of the picture) is never cut by a side edge.
    private func assertMoonWhole(_ bounds: CGSize, file: StaticString = #filePath, line: UInt = #line) {
        let frame = StartPageCrop.kite.frame(image: picture, in: bounds)
        let visibleRight = (bounds.width - frame.minX) / frame.width
        let visibleLeft = -frame.minX / frame.width
        XCTAssertFalse(visibleRight > 0.805 && visibleRight < 0.935, "moon cut at \(bounds)", file: file, line: line)
        XCTAssertFalse(visibleLeft > 0.805 && visibleLeft < 0.935, file: file, line: line)
    }

    func testCropCoversThePage() {
        for width in stride(from: CGFloat(300), through: 1400, by: 37) {
            for height in stride(from: CGFloat(300), through: 1400, by: 41) {
                let bounds = CGSize(width: width, height: height)
                for crop in [StartPageCrop.kite, .centered] {
                    let frame = crop.frame(image: picture, in: bounds)
                    XCTAssertLessThanOrEqual(frame.minX, 0.5)
                    XCTAssertLessThanOrEqual(frame.minY, 0.5)
                    XCTAssertGreaterThanOrEqual(frame.maxX, width - 0.5, "\(bounds)")
                    XCTAssertGreaterThanOrEqual(frame.maxY, height - 0.5, "\(bounds)")
                    XCTAssertEqual(frame.width / frame.height, picture.width / picture.height, accuracy: 0.01, "never stretched")
                }
                assertMoonWhole(bounds)
            }
        }
    }

    func testCropKeepsThePeaks() {
        // Tall phone: the crop leans left (the lit peaks), the moon falls out whole.
        let phone = StartPageCrop.kite.frame(image: picture, in: CGSize(width: 393, height: 852))
        XCTAssertLessThan(-phone.minX / phone.width, 0.1, "the peaks at the left stay")
        XCTAssertLessThan((393 - phone.minX) / phone.width, 0.80, "the moon is out of view")
        // Wide windows crop vertically at the Mac's 62 %: the peaks (y ≈ 0.5) and the river stay.
        for size in [CGSize(width: 852, height: 393), CGSize(width: 1194, height: 834), CGSize(width: 951, height: 669)] {
            let frame = StartPageCrop.kite.frame(image: picture, in: size)
            let top = -frame.minY / frame.height, bottom = (size.height - frame.minY) / frame.height
            XCTAssertLessThan(top, 0.5, "\(size)")
            XCTAssertGreaterThan(bottom, 0.6, "\(size)")
        }
        // The Duo's inner display (near 7:10) shows almost the whole painting.
        let inner = StartPageCrop.kite.frame(image: picture, in: CGSize(width: 669, height: 951))
        XCTAssertEqual(inner.width, 669, accuracy: 1)
        // The user's photo stays centered.
        let photo = StartPageCrop.centered.frame(image: CGSize(width: 4000, height: 3000), in: CGSize(width: 400, height: 800))
        XCTAssertEqual(photo.midX, 200, accuracy: 1)
    }

    func testBundledPictureDecodesDownsampled() throws {
        let url = try XCTUnwrap(Bundle.main.url(forResource: "welcome-landscape", withExtension: "jpg"))
        let full = try XCTUnwrap(StartPageWallpaper.decode(url, maxPixels: 2880))
        XCTAssertEqual(full.height, 1180, "never upscaled")
        let small = try XCTUnwrap(StartPageWallpaper.decode(url, maxPixels: 300))
        XCTAssertEqual(max(small.width, small.height), 300)
        XCTAssertGreaterThanOrEqual(StartPageWallpaper.screenPixels(), 2880, "one decode serves the Duo's inner display")
    }

    func testPhotoIsStoredAsJPEG() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("StartPageTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let source = try XCTUnwrap(Bundle.main.url(forResource: "welcome-landscape", withExtension: "jpg"))
        let image = try XCTUnwrap(StartPageWallpaper.decode(source, maxPixels: 600))
        let destination = folder.appendingPathComponent("photo.jpg")
        XCTAssertTrue(StartPageWallpaper.write(image, to: destination))
        XCTAssertTrue(StartPageWallpaper.write(image, to: destination), "replaces an earlier photo")
        let back = try XCTUnwrap(StartPageWallpaper.decode(destination, maxPixels: 4096))
        XCTAssertEqual(back.width, image.width)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), ["photo.jpg"], "no temporary files left")
    }

    // MARK: Data

    func testItemIdentity() {
        let url = URL(string: "https://example.com/")!
        let items = StartPageController.Item.items([
            SiteItem(title: "Example", url: url, date: Date()),
            SiteItem(title: "Example", url: url, date: nil),
            SiteItem(title: "Other", url: URL(string: "https://other.example/")!),
        ], .favorites)
        XCTAssertEqual(Set(items).count, 3, "the same site twice is two cells")
        XCTAssertEqual(items.map(\.occurrence), [0, 1, 0])
        let revisited = StartPageController.Item.items([SiteItem(title: "Example", url: url, date: .distantPast)], .favorites)
        XCTAssertEqual(revisited.first, items.first, "a new visit doesn't replace the tile")
        let elsewhere = StartPageController.Item.items([SiteItem(title: "Example", url: url)], .frequent)
        XCTAssertNotEqual(elsewhere.first, items.first)
    }

    func testMoveFavoriteAroundFolders() throws {
        let store = BookmarkStore(file: nil)
        let favorites = store.favorites
        let urls = (0..<4).map { URL(string: "https://site\($0).example/")! }
        store.add(url: urls[0], title: "0", to: favorites)
        store.addFolder(title: "Folder", to: favorites)
        for url in urls.dropFirst() { store.add(url: url, title: url.host!, to: favorites) }
        func shown() -> [URL] { favorites.children?.compactMap(\.url) ?? [] }

        StartPageController.moveFavorite(from: 0, to: 2, in: favorites, store: store)
        XCTAssertEqual(shown(), [urls[1], urls[2], urls[0], urls[3]])
        StartPageController.moveFavorite(from: 3, to: 0, in: favorites, store: store)
        XCTAssertEqual(shown(), [urls[3], urls[1], urls[2], urls[0]])
        StartPageController.moveFavorite(from: 1, to: 3, in: favorites, store: store)
        XCTAssertEqual(shown(), [urls[3], urls[2], urls[0], urls[1]])
        XCTAssertEqual(favorites.children?.filter(\.isFolder).count, 1, "the folder stays")
        StartPageController.moveFavorite(from: 0, to: 9, in: favorites, store: store)
        XCTAssertEqual(shown(), [urls[3], urls[2], urls[0], urls[1]], "out of range: nothing moves")
    }

    func testPreferences() throws {
        let suite = "StartPageTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let prefs = Preferences(defaults: defaults)
        XCTAssertEqual(prefs.startPageBackground, .kite)
        prefs.startPageBackground = .none
        XCTAssertEqual(prefs.startPageBackground, .none)
        defaults.set("garbage", forKey: Preferences.StartPageKey.background)
        XCTAssertEqual(prefs.startPageBackground, .kite)
        prefs.startPageHiddenSites = (0..<250).map(String.init)
        XCTAssertEqual(prefs.startPageHiddenSites.count, 200, "the list is capped")
        XCTAssertEqual(prefs.startPageHiddenSites.last, "249", "the newest are kept")
    }

    func testSettingsSectionRegistered() {
        Features.installAll()
        let section = SettingsRegistry.sections.first { $0.order == SettingsRegistry.Order.startPage }?.make()
        XCTAssertEqual(section?.title, "Start Page")
        let titles = section?.rows.map(\.title)
        XCTAssertEqual(titles, ["Background", "Favorites", "Frequently Visited", "Reading List"])
    }

    func testPrivateWaves() {
        let path = StartPagePrivateView.wavePath(size: CGSize(width: 393, height: 852))
        XCTAssertFalse(path.isEmpty)
        XCTAssertGreaterThan(path.boundingBoxOfPath.width, 393)
    }
}
