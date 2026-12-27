import AppKit
import Foundation
@testable import OrangeBeamAppKit
import OrangeBeamCore

private func writeTestPNG(to url: URL) throws {
    guard let bitmap = NSBitmapImageRep(
        bitmapDataPlanes: nil,
        pixelsWide: 4,
        pixelsHigh: 4,
        bitsPerSample: 8,
        samplesPerPixel: 4,
        hasAlpha: true,
        isPlanar: false,
        colorSpaceName: .deviceRGB,
        bytesPerRow: 0,
        bitsPerPixel: 0
    ), let context = NSGraphicsContext(bitmapImageRep: bitmap) else {
        throw MessageError("Cannot allocate test PNG bitmap")
    }
    NSGraphicsContext.saveGraphicsState()
    defer { NSGraphicsContext.restoreGraphicsState() }
    NSGraphicsContext.current = context
    NSColor.systemBlue.setFill()
    NSRect(x: 0, y: 0, width: 4, height: 4).fill()
    guard let data = bitmap.representation(using: .png, properties: [:]) else {
        throw MessageError("Cannot encode test PNG")
    }
    try data.write(to: url)
}

private struct FakeAppFixture {
    let root: URL
    let app: URL
    let bundle: Bundle

    func cleanup() {
        try? FileManager.default.removeItem(at: root)
    }
}

private func makeFakeApp(
    includeResourceBundle: Bool = true,
    flat: Bool = false,
    includeAppIcon: Bool = true
) throws -> FakeAppFixture {
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent("orangebeam-resources-\(UUID().uuidString)", isDirectory: true)
    let app = root.appendingPathComponent("Fake.app", isDirectory: true)
    let contents = app.appendingPathComponent("Contents", isDirectory: true)
    let resources = contents.appendingPathComponent("Resources", isDirectory: true)
    let macos = contents.appendingPathComponent("MacOS", isDirectory: true)
    try fm.createDirectory(at: resources, withIntermediateDirectories: true)
    try fm.createDirectory(at: macos, withIntermediateDirectories: true)
    let infoPlist = """
    <?xml version="1.0" encoding="UTF-8"?>
    <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
    <plist version="1.0"><dict>
    <key>CFBundleIdentifier</key><string>test.orangebeam.fake</string>
    <key>CFBundleExecutable</key><string>orange-beam</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleName</key><string>Fake</string>
    </dict></plist>
    """
    try infoPlist.write(to: contents.appendingPathComponent("Info.plist"), atomically: true, encoding: .utf8)
    let executable = macos.appendingPathComponent("orange-beam")
    fm.createFile(atPath: executable.path, contents: Data())
    try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable.path)
    if includeAppIcon {
        try writeTestPNG(to: resources.appendingPathComponent("AppIcon.icns"))
    }
    if includeResourceBundle {
        let bundleURL = resources.appendingPathComponent("\(AppResources.resourceBundleName).bundle", isDirectory: true)
        let resourceDirectory = flat ? bundleURL : bundleURL.appendingPathComponent("Contents/Resources", isDirectory: true)
        try fm.createDirectory(at: resourceDirectory, withIntermediateDirectories: true)
        if !flat {
            let bundlePlist = """
            <?xml version="1.0" encoding="UTF-8"?>
            <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
            <plist version="1.0"><dict>
            <key>CFBundleIdentifier</key><string>test.orangebeam.fake.resources</string>
            <key>CFBundleInfoDictionaryVersion</key><string>6.0</string>
            <key>CFBundleName</key><string>OrangeBeam_OrangeBeamAppKit</string>
            <key>CFBundlePackageType</key><string>BNDL</string>
            </dict></plist>
            """
            try bundlePlist.write(
                to: bundleURL.appendingPathComponent("Contents/Info.plist"),
                atomically: true,
                encoding: .utf8
            )
        }
        for name in AppResources.requiredImageNames {
            try writeTestPNG(to: resourceDirectory.appendingPathComponent("\(name).png"))
        }
    }
    guard let bundle = Bundle(url: app) else {
        throw MessageError("Cannot load fake app bundle")
    }
    return FakeAppFixture(root: root, app: app, bundle: bundle)
}

private func requireResource(_ url: URL?, _ message: String) throws -> URL {
    guard let url else { throw MessageError(message) }
    return url
}

func runResourceLoadingTests() {
    runTest("app resources prefer Contents/Resources standard layout") {
        let fixture = try makeFakeApp(flat: false)
        defer { fixture.cleanup() }
        let resolved = try requireResource(
            AppResources.resourceURL(
                forResource: "Spotlight-remote-photo",
                withExtension: "png",
                main: fixture.bundle
            ),
            "Standard resource bundle did not resolve"
        )
        let expected = fixture.app
            .appendingPathComponent("Contents/Resources/\(AppResources.resourceBundleName).bundle/Contents/Resources/Spotlight-remote-photo.png")
        checkEqual(resolved.standardizedFileURL.path, expected.standardizedFileURL.path)
        check(AppResources.image(forResource: "Spotlight-remote-photo", withExtension: "png", main: fixture.bundle) != nil,
              "Standard bundle icon failed to load")
        let results = try AppResources.validateRequiredResources(main: fixture.bundle)
        checkEqual(results.count, AppResources.requiredImageNames.count + 1)
        let root = try requireResource(fixture.bundle.resourceURL, "Fake app has no resourceURL").standardizedFileURL.path
        check(results.allSatisfy { $0.url.standardizedFileURL.path.hasPrefix(root + "/") },
              "App resources escaped Bundle.main.resourceURL")
    }

    runTest("app resources load flat SwiftPM bundle from old GitHub releases") {
        let fixture = try makeFakeApp(flat: true)
        defer { fixture.cleanup() }
        let resolved = try requireResource(
            AppResources.resourceURL(
                forResource: "RC001-remote-photo",
                withExtension: "png",
                main: fixture.bundle
            ),
            "Flat SwiftPM resource bundle did not resolve"
        )
        let expected = fixture.app
            .appendingPathComponent("Contents/Resources/\(AppResources.resourceBundleName).bundle/RC001-remote-photo.png")
        checkEqual(resolved.standardizedFileURL.path, expected.standardizedFileURL.path)
        check(!FileManager.default.fileExists(
            atPath: fixture.app.appendingPathComponent("Contents/Resources/\(AppResources.resourceBundleName).bundle/Contents/Info.plist").path
        ), "Flat fixture must not have Contents/Info.plist")
        let results = try AppResources.validateRequiredResources(main: fixture.bundle)
        checkEqual(results.count, AppResources.requiredImageNames.count + 1)
    }

    runTest("app resource lookup ignores legacy SwiftPM bundleURL placement") {
        let fixture = try makeFakeApp(includeResourceBundle: false, includeAppIcon: false)
        defer { fixture.cleanup() }
        let legacy = fixture.app.appendingPathComponent("\(AppResources.resourceBundleName).bundle", isDirectory: true)
        try FileManager.default.createDirectory(at: legacy, withIntermediateDirectories: true)
        try writeTestPNG(to: legacy.appendingPathComponent("Spotlight-remote-photo.png"))
        check(
            AppResources.resourceURL(forResource: "Spotlight-remote-photo", withExtension: "png", main: fixture.bundle) == nil,
            "App lookup must not use the legacy Bundle.main.bundleURL candidate"
        )
        var threw = false
        do {
            _ = try AppResources.validateRequiredResources(main: fixture.bundle)
        } catch {
            threw = true
        }
        check(threw, "Missing Contents/Resources bundle must fail resource validation")
    }

    runTest("missing app resources degrade safely without fatal errors") {
        let fixture = try makeFakeApp(includeResourceBundle: false, includeAppIcon: false)
        defer { fixture.cleanup() }
        check(AppResources.image(forResource: "RC003-remote-photo", withExtension: "png", main: fixture.bundle) == nil)
        check(AppResources.appIconURL(main: fixture.bundle) == nil)
        _ = AppResources.spotlightDeviceIcon(main: fixture.bundle)
        _ = AppResources.xiaomiDeviceIcon(main: fixture.bundle)
        var threw = false
        do {
            _ = try AppResources.validateRequiredResources(main: fixture.bundle)
        } catch {
            threw = true
        }
        check(threw, "Missing resources must not be treated as a passing icon check")
    }

    runTest("dev/CLI resource bundle loads real PNGs instead of fallback symbols") {
        let results = try AppResources.validateRequiredResources()
        checkEqual(results.count, AppResources.requiredImageNames.count)
        for name in AppResources.requiredImageNames {
            let url = try requireResource(
                AppResources.resourceURL(forResource: name, withExtension: "png"),
                "Missing dev/CLI resource \(name).png"
            )
            check(FileManager.default.fileExists(atPath: url.path))
            check(AppResources.image(forResource: name, withExtension: "png") != nil)
        }
        let spotlightURL = try requireResource(
            AppResources.resourceURL(forResource: "Spotlight-remote-photo", withExtension: "png"),
            "Missing Spotlight device photo"
        )
        check(!spotlightURL.path.contains("/.build/out/v5/"),
              "Dev/CLI lookup should use the resource bundle, not SwiftPM's build record path")
    }
}
