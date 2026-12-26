import Foundation
#if canImport(UIKit)
import UIKit
#endif
// No WebKit here (2026-09-30): nothing the app ships links WebKit. The UA's frozen
// `CPU iPhone OS` token is a table in `BrowserUserAgent.iPhoneOSToken`.

// MARK: - One device identity
//
// Every trait a page can read about the device comes from here: the UA string (`BrowserUserAgent`, plus the optional
// the browser app product token via `identified(_:)`), `navigator.platform` / `vendor` / `maxTouchPoints` /
// `hardwareConcurrency`, `screen.*`, `devicePixelRatio`, the `@media` / `matchMedia` environment (`device-width` /
// `device-height` / `device-aspect-ratio`, `pointer`, `hover`, the media-query width) and the CSS viewport's pixel
// ratio.
//
// Profiles:
//   * `.mobile` — THIS device's real traits (`Hardware`, captured once on the main
//     thread from the window scene's `UIScreen` and `ProcessInfo`): Mobile Safari on
//     the running iOS. On an iPhone 15 Pro Max that is 430x932 @3, on the ladder's
//     iPhone 17 Pro simulator 402x874 @3 — the WKWebView reference on the same device
//     reports the same numbers by construction.
//   * `.desktop` — Safari on a Mac (1280x800 @2, `MacIntel`, no touch), shown zoomed out to fit.
//   * `.watch` — the Apple Watch claims an iPhone SE (3rd gen): the phone's UA, 375x667 @2
//     (198x242 described no device that exists).
//
// The page's *viewport* (`innerWidth/innerHeight`, `documentElement.clientWidth`,
// `visualViewport`, `vw`/`vh`, `@media (width)`) is the render view's real size in
// points (`RenderPageView`'s geometry) — never a constant; `outerWidth/outerHeight`
// equal it (WebKit iOS: the web view's frame, what the WKWebView reference reports).
// Never hard-code a screen, viewport, pixel ratio or core count anywhere else.
nonisolated public struct DeviceProfile: Sendable, Equatable {
    public enum Kind: String, Sendable { case mobile, desktop, watch }

    public let kind: Kind
    let userAgent: String
    /// `navigator.platform` (WebKit iOS: `PAL::deviceName()` = "iPhone"; macOS "MacIntel").
    let platform: String
    let vendor: String
    let maxTouchPoints: Int
    /// iOS-only members: `navigator.standalone`, `window.orientation`, touch events.
    let isIOS: Bool
    /// `screen.width/height` in CSS px, portrait (WebKit iOS never swaps them).
    let screenWidth: Int
    let screenHeight: Int
    let availWidth: Int
    let availHeight: Int
    let colorDepth: Int
    let devicePixelRatio: Double
    /// `navigator.hardwareConcurrency` — WebKit's rule (`NavigatorBase::hardwareConcurrency`):
    /// 4 below 8 cores, else 8. An iPhone (6 cores) reports 4; never the raw count.
    let hardwareConcurrency: Int
    /// `(pointer: coarse)` / `(hover: none)` (touch) vs `fine` / `hover`.
    let coarsePointer: Bool
    /// The width `@media` / `matchMedia` see for a *simulated* device (desktop / watch on a
    /// phone); nil = the layout viewport (the real device).
    let fixedMediaQueryWidth: Double?

    /// The width media queries are evaluated with for a layout viewport `layoutWidth` wide.
    func mediaQueryWidth(layoutWidth: Double) -> Double { fixedMediaQueryWidth ?? max(1, layoutWidth) }

    // MARK: Profiles

    /// Mobile Safari on this device (real traits).
    public static var mobile: DeviceProfile {
        let hw = hardware
        return DeviceProfile(kind: .mobile, userAgent: HydraIdentity.mobileUserAgent, platform: "iPhone",   // the UA is an iPhone UA (iPad: not a target)
                             vendor: "Apple Computer, Inc.", maxTouchPoints: 5, isIOS: true,
                             screenWidth: hw.screenWidth, screenHeight: hw.screenHeight,
                             availWidth: hw.screenWidth, availHeight: hw.screenHeight, colorDepth: 24,
                             devicePixelRatio: hw.scale, hardwareConcurrency: webKitHardwareConcurrency(cores: hw.cores),
                             coarsePointer: true, fixedMediaQueryWidth: nil)
    }

    /// Desktop view mode: Safari on a Mac — Mac UA, `MacIntel`, a 1280x800 @2 screen, no touch, fine pointer + hover —
    /// so responsive sites pick their desktop layout. `@media (width)` = the layout viewport
    /// (`RenderView.NativeViewportProfile.desktopLayoutWidth`, 1280 px), shown zoomed out to fit the phone.
    /// `HYDRADOM_DESKTOP_PROFILE_IPHONE=1` = what a WKWebView in desktop content mode on the iPhone reports instead (Mac UA
    /// on the phone's screen / ratio / touch; responsive sites then stay on their phone layout).
    public static var desktop: DeviceProfile {
        if desktopProfileIPhone {
            let hw = hardware
            return DeviceProfile(kind: .desktop, userAgent: HydraIdentity.desktopUserAgent, platform: "MacIntel",
                                 vendor: "Apple Computer, Inc.", maxTouchPoints: 5, isIOS: false,
                                 screenWidth: hw.screenWidth, screenHeight: hw.screenHeight,
                                 availWidth: hw.screenWidth, availHeight: hw.screenHeight, colorDepth: 24,
                                 devicePixelRatio: hw.scale, hardwareConcurrency: webKitHardwareConcurrency(cores: hw.cores),
                                 coarsePointer: true, fixedMediaQueryWidth: nil)
        }
        return DeviceProfile(kind: .desktop, userAgent: HydraIdentity.desktopUserAgent, platform: "MacIntel",
                             vendor: "Apple Computer, Inc.", maxTouchPoints: 0, isIOS: false,
                             screenWidth: 1280, screenHeight: 800, availWidth: 1280, availHeight: 775, colorDepth: 24,
                             devicePixelRatio: 2, hardwareConcurrency: 8, coarsePointer: false,
                             fixedMediaQueryWidth: desktopProfileLegacy ? 1200 : nil)
    }
    static let desktopProfileIPhone = ProcessInfo.processInfo.environment["HYDRADOM_DESKTOP_PROFILE_IPHONE"] == "1"
    static let desktopProfileLegacy = ProcessInfo.processInfo.environment["HYDRADOM_DESKTOP_PROFILE_LEGACY"] == "1"

    /// The Apple Watch's identity: Mobile Safari on a fixed real iPhone, the **iPhone SE (3rd generation)**. Same
    /// UA/platform/ touch/cores as the phone; screen 375x667 @2 — a real iOS 26 iPhone whose screen is at least the
    /// watch's 320-CSS-px layout viewport and whose ratio is an integer. The old 198x242 screen (smaller than the
    /// viewport) with a 1.32 ratio described no device that exists. JS's `devicePixelRatio` on the watch is this value;
    /// the watch's cascade keeps its physical ratio. `fixedMediaQueryWidth` (the phone app's Watch emulation only): the
    /// watch's layout width.
    public static var watch: DeviceProfile {
        DeviceProfile(kind: .watch, userAgent: HydraIdentity.mobileUserAgent, platform: "iPhone",
                      vendor: "Apple Computer, Inc.", maxTouchPoints: 5, isIOS: true,
                      screenWidth: 375, screenHeight: 667, availWidth: 375, availHeight: 667, colorDepth: 24,
                      devicePixelRatio: 2, hardwareConcurrency: 4, coarsePointer: true, fixedMediaQueryWidth: 320)
    }

    public static func profile(_ kind: Kind) -> DeviceProfile {
        switch kind {
        case .mobile: return mobile
        case .desktop: return desktop
        case .watch: return watch
        }
    }

    static func webKitHardwareConcurrency(cores: Int) -> Int { cores < 8 ? 4 : 8 }

    // MARK: The active profile

    private static let lock = NSLock()
    nonisolated(unsafe) private static var _active: DeviceProfile?

    /// The profile of the page being shown (set by the model at every navigation).
    /// Read by the style/media evaluation (any thread) and the JS glue.
    public static var active: DeviceProfile {
        get {
            lock.lock()
            if let a = _active { lock.unlock(); return a }
            lock.unlock()
            let m = mobile
            lock.lock(); defer { lock.unlock() }
            if _active == nil { _active = m }
            return _active!
        }
        set { lock.lock(); _active = newValue; lock.unlock() }
    }

    // MARK: Hardware (captured once)

    public struct Hardware: Sendable, Equatable {
        /// Portrait screen size in points (= CSS px on iOS).
        let screenWidth: Int
        let screenHeight: Int
        /// `UIScreen.scale` (WebKit's `devicePixelRatio`), not `nativeScale`.
        let scale: Double
        let cores: Int
        let isPad: Bool
        /// False when the traits are the fallback (captured off the main thread before bootstrap).
        let captured: Bool
    }

    nonisolated(unsafe) private static var _hardware: Hardware?

    /// This device's traits. Captured on the main thread (`bootstrap()` at launch, or the
    /// first main-thread read); a background read before that gets a fallback that is
    /// not cached.
    public static var hardware: Hardware {
        lock.lock()
        if let h = _hardware { lock.unlock(); return h }
        lock.unlock()
        if Thread.isMainThread {
            let h = MainActor.assumeIsolated { captureHardware() }
            lock.lock(); defer { lock.unlock() }
            if _hardware == nil { _hardware = h }
            return _hardware!
        }
        return Hardware(screenWidth: 402, screenHeight: 874, scale: 3, cores: ProcessInfo.processInfo.activeProcessorCount,
                        isPad: false, captured: false)
    }

    @MainActor private static func captureHardware() -> Hardware {
        let cores = ProcessInfo.processInfo.activeProcessorCount
        #if canImport(UIKit) && !os(watchOS)
        let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        let screen = scene?.screen ?? UIScreen.main
        let b = screen.bounds.size
        let w = Int(min(b.width, b.height).rounded()), h = Int(max(b.width, b.height).rounded())
        let isPad = UIDevice.current.userInterfaceIdiom == .pad
        if w > 0, h > 0 {
            return Hardware(screenWidth: w, screenHeight: h, scale: Double(screen.scale), cores: cores, isPad: isPad, captured: true)
        }
        #endif
        return Hardware(screenWidth: 402, screenHeight: 874, scale: 3, cores: cores, isPad: false, captured: false)
    }

    // MARK: Launch

    /// Called once at app launch (main thread), before any page loads: captures the
    /// hardware. The UA's `CPU iPhone OS …` token is WebKit's frozen value for this iOS,
    /// from the static table in `BrowserUserAgent.iPhoneOSToken` (no WebKit at runtime).
    @MainActor public static func bootstrap() {
        _ = hardware
        let os = ProcessInfo.processInfo.operatingSystemVersion
        print("[Identity] \(HydraIdentity.productName)")
        print("[Device] \(mobile.summary) osToken=\(BrowserUserAgent.iPhoneOSToken(os)) (table, iOS \(os.majorVersion).\(os.minorVersion))")
    }

    // MARK: Consistency

    /// A one-line summary for logs (`[Device] …`).
    var summary: String {
        "\(kind.rawValue) screen=\(screenWidth)x\(screenHeight) dpr=\(devicePixelRatio) cores=\(hardwareConcurrency) platform=\(platform) touch=\(maxTouchPoints) ua=\(userAgent)"
    }
}
