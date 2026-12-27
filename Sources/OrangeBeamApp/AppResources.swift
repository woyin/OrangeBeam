import AppKit
import Foundation
import OrangeBeamCore

/// Finds resources without consulting SwiftPM's generated module bundle
/// accessor, which traps when its bundle is missing from candidate locations.
enum AppResources {
    static let resourceBundleName = "OrangeBeam_OrangeBeamAppKit"
    static let requiredImageNames = [
        "Spotlight-remote-photo",
        "RC001-remote-photo",
        "RC003-remote-photo",
    ]
    static let appIconName = "AppIcon"
    static let appIconExtension = "icns"

    static func isApplicationBundle(_ main: Bundle) -> Bool {
        main.bundleURL.pathExtension.lowercased() == "app"
    }

    /// Host directories that may contain the SwiftPM resource bundle.
    /// An `.app` is confined to its Contents/Resources directory so a packaged
    /// launch never resolves resources from a build tree.
    static func bundleRoots(main: Bundle) -> [URL] {
        var candidates: [URL] = []
        if let resources = main.resourceURL {
            candidates.append(resources)
        }
        if isApplicationBundle(main) {
            candidates.append(main.bundleURL.appendingPathComponent("Contents/Resources", isDirectory: true))
        } else {
            candidates.append(main.bundleURL)
            if let executable = main.executableURL {
                candidates.append(executable.deletingLastPathComponent())
            }
        }
        var seen = Set<String>()
        return candidates.compactMap { url in
            let key = url.standardizedFileURL.path
            guard seen.insert(key).inserted else { return nil }
            return url
        }
    }

    static func resourceBundleURL(main: Bundle = .main) -> URL? {
        let fm = FileManager.default
        for root in bundleRoots(main: main) {
            let bundle = root.appendingPathComponent("\(resourceBundleName).bundle", isDirectory: true)
            var isDirectory: ObjCBool = false
            if fm.fileExists(atPath: bundle.path, isDirectory: &isDirectory), isDirectory.boolValue {
                return bundle
            }
        }
        return nil
    }

    /// Supports both the standard macOS bundle layout and the flat layout
    /// emitted by older SwiftPM toolchains.
    static func resourceDirectories(in bundle: URL) -> [URL] {
        [
            bundle.appendingPathComponent("Contents/Resources", isDirectory: true),
            bundle,
            bundle.appendingPathComponent("Resources", isDirectory: true),
        ]
    }

    static func resourceURL(
        forResource name: String,
        withExtension ext: String,
        main: Bundle = .main
    ) -> URL? {
        guard let bundle = resourceBundleURL(main: main) else { return nil }
        let fileName = ext.isEmpty ? name : "\(name).\(ext)"
        let fm = FileManager.default
        var seen = Set<String>()
        for directory in resourceDirectories(in: bundle) {
            let key = directory.standardizedFileURL.path
            guard seen.insert(key).inserted else { continue }
            let url = directory.appendingPathComponent(fileName)
            var isDirectory: ObjCBool = false
            if fm.fileExists(atPath: url.path, isDirectory: &isDirectory), !isDirectory.boolValue {
                return url
            }
        }
        return nil
    }

    static func image(
        forResource name: String,
        withExtension ext: String,
        main: Bundle = .main
    ) -> NSImage? {
        guard let url = resourceURL(forResource: name, withExtension: ext, main: main) else {
            return nil
        }
        guard let image = NSImage(contentsOf: url), !image.representations.isEmpty else {
            return nil
        }
        return image
    }

    static func appIconURL(main: Bundle = .main) -> URL? {
        guard isApplicationBundle(main), let resources = main.resourceURL else { return nil }
        let url = resources.appendingPathComponent("\(appIconName).\(appIconExtension)")
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory),
              !isDirectory.boolValue else {
            return nil
        }
        return url
    }

    static func appIcon(main: Bundle = .main) -> NSImage? {
        if let url = appIconURL(main: main),
           let image = NSImage(contentsOf: url),
           !image.representations.isEmpty {
            return image
        }
        guard let icon = NSImage(named: NSImage.applicationIconName), icon.isValid else {
            return nil
        }
        return icon
    }

    static func spotlightDeviceIcon(main: Bundle = .main) -> NSImage? {
        if let image = image(forResource: "Spotlight-remote-photo", withExtension: "png", main: main) {
            return image
        }
        if let icon = appIcon(main: main) {
            return icon
        }
        return NSImage(systemSymbolName: "light.max", accessibilityDescription: "Spotlight")
    }

    static func xiaomiDeviceIcon(main: Bundle = .main) -> NSImage? {
        if let image = image(forResource: "RC001-remote-photo", withExtension: "png", main: main) {
            return image
        }
        return NSImage(systemSymbolName: "av.remote", accessibilityDescription: "小米遥控器")
            ?? NSImage(systemSymbolName: "light.max", accessibilityDescription: "小米遥控器")
    }

    struct ResourceCheckResult {
        let name: String
        let url: URL
    }

    /// Requires real bundled images; a missing image must not be masked by a
    /// system-symbol fallback in smoke checks or tests.
    @discardableResult
    static func validateRequiredResources(main: Bundle = .main) throws -> [ResourceCheckResult] {
        var results: [ResourceCheckResult] = []
        let resourceRoot = main.resourceURL?.standardizedFileURL.path
        for name in requiredImageNames {
            guard let url = resourceURL(forResource: name, withExtension: "png", main: main),
                  let image = NSImage(contentsOf: url),
                  !image.representations.isEmpty else {
                throw MessageError("Missing or unreadable bundled resource: \(name).png")
            }
            if isApplicationBundle(main) {
                guard let resourceRoot else {
                    throw MessageError("App resourceURL is unavailable")
                }
                let path = url.standardizedFileURL.path
                guard path.hasPrefix(resourceRoot + "/") else {
                    throw MessageError("Resource \(name).png escaped Bundle.main.resourceURL: \(path)")
                }
            }
            results.append(ResourceCheckResult(name: "\(name).png", url: url))
        }
        if isApplicationBundle(main) {
            guard let iconURL = appIconURL(main: main),
                  let icon = NSImage(contentsOf: iconURL),
                  !icon.representations.isEmpty else {
                throw MessageError("Missing or unreadable app icon: AppIcon.icns")
            }
            if let resourceRoot {
                let path = iconURL.standardizedFileURL.path
                guard path.hasPrefix(resourceRoot + "/") else {
                    throw MessageError("AppIcon.icns escaped Bundle.main.resourceURL: \(path)")
                }
            }
            results.append(ResourceCheckResult(name: "AppIcon.icns", url: iconURL))
        }
        return results
    }
}
