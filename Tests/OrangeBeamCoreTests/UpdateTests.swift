import Foundation
import OrangeBeamCore

func runUpdateTests() {
    updateDigestTests()
    updateTrustedURLTests()
    updateReleaseAssetTests()
    updateAvailabilityTests()
}

private let validSHA = String(repeating: "a1", count: 32)
private let validSHAUpper = String(repeating: "A1", count: 32)

private func githubEntry(
    tag: String = "v1.2.0",
    draft: Bool = false,
    prerelease: Bool = false,
    url: String = "https://github.com/woyin/OrangeBeam/releases/tag/v1.2.0",
    assets: [[String: Any]]? = nil
) -> [String: Any] {
    var entry: [String: Any] = [
        "tag_name": tag,
        "draft": draft,
        "prerelease": prerelease,
        "html_url": url,
    ]
    if let assets { entry["assets"] = assets }
    return entry
}

private func assetEntry(
    name: String = "Orange-Beam-macos-arm64.zip",
    url: String = "https://github.com/woyin/OrangeBeam/releases/download/v1.2.0/Orange-Beam-macos-arm64.zip",
    digest: String? = "sha256:" + String(repeating: "ab", count: 32)
) -> [String: Any] {
    var entry: [String: Any] = ["name": name, "browser_download_url": url]
    if let digest { entry["digest"] = digest }
    return entry
}

private func updateDigestTests() {
    runTest("update_parse_sha256_digest") {
        checkEqual(parseSHA256Digest(validSHA), validSHA)
        checkEqual(parseSHA256Digest(validSHAUpper), validSHA)
        checkEqual(parseSHA256Digest("sha256:" + validSHA), validSHA)
        checkEqual(parseSHA256Digest("sha256:" + validSHAUpper), validSHA)
        checkEqual(parseSHA256Digest("SHA256:" + validSHA), validSHA)

        let invalid = [
            "",
            "sha256:",
            String(repeating: "a", count: 63),
            String(repeating: "a", count: 65),
            "sha256:" + String(repeating: "a", count: 63),
            "sha256:" + String(repeating: "a", count: 65),
            String(repeating: "g", count: 64),
            String(repeating: "a", count: 63) + "z",
            "sha512:" + String(repeating: "a", count: 64),
            "sha256:sha256:" + String(repeating: "a", count: 64),
            "0x" + String(repeating: "a", count: 62),
            " " + validSHA,
            validSHA + " ",
            validSHA + "\n",
            "sha256: " + validSHA,
            String(repeating: "a", count: 32) + "-" + String(repeating: "b", count: 31),
        ]
        for value in invalid {
            checkEqual(parseSHA256Digest(value), nil, "expected invalid digest: \(value)")
        }
    }
}

private func updateTrustedURLTests() {
    runTest("update_trusted_download_url") {
        let trusted = [
            "https://github.com/woyin/OrangeBeam/releases/download/v1.2.0/Orange-Beam-macos-arm64.zip",
            "https://github.com/",
            "https://objects.githubusercontent.com/github-production-release-asset/123/456?X-Amz-Signature=abc",
            "https://release-assets.githubusercontent.com/github-production-release-asset/123",
            "https://GitHub.com/woyin/OrangeBeam/releases/download/v1.2.0/file.zip",
            "https://github.com:443/woyin/OrangeBeam/releases/download/v1.2.0/file.zip",
        ]
        for url in trusted {
            check(isTrustedDownloadURL(url), "expected trusted: \(url)")
        }

        let untrusted = [
            "",
            "not a url",
            "http://github.com/woyin/OrangeBeam/releases/download/v1.2.0/file.zip",
            "http://objects.githubusercontent.com/file",
            "http://release-assets.githubusercontent.com/file",
            "ftp://github.com/file",
            "github.com/woyin/OrangeBeam",
            "//github.com/file",
            "https://evil.com/github.com/file",
            "https://evilgithub.com/file",
            "https://github.com.evil.com/file",
            "https://objects.githubusercontent.com.evil.com/file",
            "https://release-assets.githubusercontent.com.evil.com/file",
            "https://sub.github.com/file",
            "https://sub.objects.githubusercontent.com/file",
            "https://github.com./file",
            "https://github.com:8443/file",
            "https://github.com:80/file",
            "https://github.com:444/file",
            "https://github.com:0/file",
            "https://user@github.com/file",
            "https://password@github.com/file",
            "https://user:pass@github.com/file",
            "https://github.com@evil.com/file",
            "https://%67ithub.com/file",
            "https://github%2ecom/file",
            "javascript:https://github.com/file",
        ]
        for url in untrusted {
            check(!isTrustedDownloadURL(url), "expected untrusted: \(url)")
        }
    }
}

private func updateReleaseAssetTests() {
    runTest("update_release_asset_parsing") {
        let expectedURL = "https://github.com/woyin/OrangeBeam/releases/download/v1.2.0/Orange-Beam-macos-arm64.zip"
        let release = Release.parseGitHubRelease(githubEntry(assets: [
            assetEntry(name: "Source.tar.gz", url: "https://github.com/woyin/OrangeBeam/archive.tar.gz", digest: "sha256:" + validSHA),
            assetEntry(url: expectedURL, digest: "sha256:" + validSHA),
        ]))
        checkEqual(release?.tag, "v1.2.0")
        checkEqual(release?.prerelease, false)
        checkEqual(release?.url, "https://github.com/woyin/OrangeBeam/releases/tag/v1.2.0")
        checkEqual(release?.downloadURL, expectedURL)
        checkEqual(release?.sha256, validSHA)
        checkEqual(release?.sha256?.count, 64)

        // Bare digest and uppercase hex normalize to lowercase.
        let bare = Release.parseGitHubRelease(githubEntry(assets: [
            assetEntry(url: expectedURL, digest: validSHAUpper),
        ]))
        checkEqual(bare?.downloadURL, expectedURL)
        checkEqual(bare?.sha256, validSHA)

        // Asset without digest keeps download URL but reports missing hash.
        let noDigest = Release.parseGitHubRelease(githubEntry(assets: [
            assetEntry(url: expectedURL, digest: nil),
        ]))
        checkEqual(noDigest?.downloadURL, expectedURL)
        checkEqual(noDigest?.sha256, nil)

        // Invalid digest is ignored instead of producing a usable hash.
        let badDigest = Release.parseGitHubRelease(githubEntry(assets: [
            assetEntry(url: expectedURL, digest: "sha256:1234"),
        ]))
        checkEqual(badDigest?.downloadURL, expectedURL)
        checkEqual(badDigest?.sha256, nil)

        // No assets / old payload remains usable with nil asset fields.
        let noAssets = Release.parseGitHubRelease(githubEntry())
        checkEqual(noAssets?.downloadURL, nil)
        checkEqual(noAssets?.sha256, nil)

        let assetsWithoutMatch = Release.parseGitHubRelease(githubEntry(assets: [
            assetEntry(name: "Other.zip", url: expectedURL, digest: "sha256:" + validSHA),
        ]))
        checkEqual(assetsWithoutMatch?.downloadURL, nil)
        checkEqual(assetsWithoutMatch?.sha256, nil)

        // Legacy initializer still compiles and compares equal to parsed fields default.
        let legacy = Release(tag: "v1.2.0", prerelease: false, url: "https://github.com/woyin/OrangeBeam/releases/tag/v1.2.0")
        checkEqual(legacy, noAssets)
        checkEqual(legacy.downloadURL, nil)
        checkEqual(legacy.sha256, nil)

        // Drafts and malformed entries are skipped.
        checkEqual(Release.parseGitHubRelease(githubEntry(draft: true)), nil)
        checkEqual(Release.parseGitHubRelease(["html_url": "https://github.com/x"]), nil)
        checkEqual(Release.parseGitHubRelease(["tag_name": "v1.0"]), nil)

        // JSON list parsing skips drafts and keeps entries with and without assets.
        let payload: [[String: Any]] = [
            githubEntry(tag: "v1.0.0", draft: true),
            githubEntry(tag: "v1.1.0", prerelease: true),
            githubEntry(tag: "v1.2.0", assets: [assetEntry(url: expectedURL, digest: "sha256:" + validSHA)]),
        ]
        let data = try! JSONSerialization.data(withJSONObject: payload, options: [])
        let releases = Release.parseGitHubReleases(data)
        checkEqual(releases?.count, 2)
        checkEqual(releases?[0].tag, "v1.1.0")
        checkEqual(releases?[0].downloadURL, nil)
        checkEqual(releases?[1].tag, "v1.2.0")
        checkEqual(releases?[1].downloadURL, expectedURL)
        checkEqual(releases?[1].sha256, validSHA)
        checkEqual(Release.parseGitHubReleases(Data("not json".utf8)), nil)
        checkEqual(Release.parseGitHubReleases(Data("{\"a\":1}".utf8)), nil)

        // Asset-aware releases still participate in newerRelease selection.
        let current = Version.parse("1.1.0")!
        let found = newerRelease(current: current, releases: releases ?? [])
        checkEqual(found?.version.asString, "1.2.0")
        checkEqual(found?.release.downloadURL, expectedURL)
    }
}

private func updateAvailabilityTests() {
    runTest("update_self_update_availability") {
        let page = "https://github.com/woyin/OrangeBeam/releases/tag/v1.2.0"
        let download = "https://github.com/woyin/OrangeBeam/releases/download/v1.2.0/Orange-Beam-macos-arm64.zip"
        let complete = Release(tag: "v1.2.0", prerelease: false, url: page, downloadURL: download, sha256: validSHAUpper)

        checkEqual(
            SelfUpdateAvailability.evaluate(
                release: complete,
                installedViaHomebrew: false,
                installDirectoryWritable: true,
                isAppBundle: true
            ),
            .direct(downloadURL: download, sha256: validSHA)
        )

        checkEqual(
            SelfUpdateAvailability.evaluate(
                release: complete,
                installedViaHomebrew: true,
                installDirectoryWritable: true,
                isAppBundle: true
            ),
            .homebrew(downloadURL: download, sha256: validSHA, brewCommand: "brew upgrade --cask orange-beam")
        )

        checkEqual(
            SelfUpdateAvailability.evaluate(
                release: complete,
                installedViaHomebrew: false,
                installDirectoryWritable: false,
                isAppBundle: true
            ),
            .openWeb(url: page, reason: .readOnlyInstallLocation)
        )
        checkEqual(
            SelfUpdateAvailability.evaluate(
                release: complete,
                installedViaHomebrew: true,
                installDirectoryWritable: false,
                isAppBundle: true
            ),
            .openWeb(url: page, reason: .readOnlyInstallLocation)
        )

        let noAsset = Release(tag: "v1.2.0", prerelease: false, url: page)
        checkEqual(
            SelfUpdateAvailability.evaluate(
                release: noAsset,
                installedViaHomebrew: false,
                installDirectoryWritable: true,
                isAppBundle: true
            ),
            .openWeb(url: page, reason: .missingAsset)
        )

        let emptyAssetURL = Release(tag: "v1.2.0", prerelease: false, url: page, downloadURL: "", sha256: validSHA)
        checkEqual(
            SelfUpdateAvailability.evaluate(
                release: emptyAssetURL,
                installedViaHomebrew: false,
                installDirectoryWritable: true,
                isAppBundle: true
            ),
            .openWeb(url: page, reason: .missingAsset)
        )

        let untrusted = Release(tag: "v1.2.0", prerelease: false, url: page, downloadURL: "http://github.com/download.zip", sha256: validSHA)
        checkEqual(
            SelfUpdateAvailability.evaluate(
                release: untrusted,
                installedViaHomebrew: false,
                installDirectoryWritable: true,
                isAppBundle: true
            ),
            .openWeb(url: page, reason: .untrustedDownloadURL)
        )

        let noSHA = Release(tag: "v1.2.0", prerelease: false, url: page, downloadURL: download, sha256: nil)
        checkEqual(
            SelfUpdateAvailability.evaluate(
                release: noSHA,
                installedViaHomebrew: false,
                installDirectoryWritable: true,
                isAppBundle: true
            ),
            .openWeb(url: page, reason: .missingSHA256)
        )

        let badSHA = Release(tag: "v1.2.0", prerelease: false, url: page, downloadURL: download, sha256: "abc123")
        checkEqual(
            SelfUpdateAvailability.evaluate(
                release: badSHA,
                installedViaHomebrew: false,
                installDirectoryWritable: true,
                isAppBundle: true
            ),
            .openWeb(url: page, reason: .missingSHA256)
        )

        // Non-.app bundles never self-update, even when every other field is valid.
        checkEqual(
            SelfUpdateAvailability.evaluate(
                release: complete,
                installedViaHomebrew: false,
                installDirectoryWritable: true,
                isAppBundle: false
            ),
            .openWeb(url: page, reason: .notAppBundle)
        )
        checkEqual(
            SelfUpdateAvailability.evaluate(
                release: noAsset,
                installedViaHomebrew: false,
                installDirectoryWritable: false,
                isAppBundle: false
            ),
            .openWeb(url: page, reason: .notAppBundle)
        )
    }
}
