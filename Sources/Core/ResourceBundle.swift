import Foundation

extension Bundle {
    /// The Core target's resource bundle (`muxbar_Core.bundle`), found without crashing.
    ///
    /// SwiftPM's generated `Bundle.module` only looks at the top level of the main bundle
    /// and at the absolute `.build` path on the machine that compiled it. In a packaged
    /// app the bundle sits in `muxbar.app/Contents/Resources`, so `Bundle.module` hit a
    /// `fatalError` and the app crashed at launch on every other machine.
    ///
    /// Looks in `Bundle.main.resourceURL` (packaged app), then `Bundle.main.bundleURL`
    /// (where SwiftPM puts it), then the executable's folder (`swift run`), then the folder
    /// holding the bundle this code was loaded from (`swift test`, where the main bundle is
    /// the `xctest` runner), and falls back to `Bundle.main` so a missing bundle costs
    /// translations, not the app.
    static let muxbarCore: Bundle = {
        let bundleName = "muxbar_Core.bundle"
        let candidates: [URL?] = [
            Bundle.main.resourceURL,
            Bundle.main.bundleURL,
            Bundle.main.executableURL?.deletingLastPathComponent(),
            Bundle(for: ResourceBundleToken.self).bundleURL.deletingLastPathComponent(),
        ]
        for case let directory? in candidates {
            if let bundle = Bundle(url: directory.appendingPathComponent(bundleName)) {
                return bundle
            }
        }
        return Bundle.main
    }()
}

private final class ResourceBundleToken {}
