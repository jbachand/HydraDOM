import Foundation

// MARK: - Console output of the renderer / package
//
// The package printed about 27 setup lines (`[JustTree] selector cache on`, `[HydraPageThread] page JS on …`, …) on the
// first page of a Release build. A library prints nothing by default: those state banners now print only when a legacy
// switch changed the state they report, or with `HYDRADOM_VERBOSE=1` (every banner, as before).
// `HYDRADOM_CONSOLE_LEGACY=1` = print them all as before. Package builds only (`HYDRADOM_PACKAGE`): the browser app
// app is unchanged (banners on; `HYDRADOM_VERBOSE=0` silences them there).
nonisolated enum HydraConsole {
    static let verbose: Bool = {
        let env = ProcessInfo.processInfo.environment
        return env["HYDRADOM_VERBOSE"] == "1" || env["HYDRADOM_CONSOLE_LEGACY"] == "1"
    }()

    /// A state banner: printed when `changed` (a legacy switch is on) or in verbose mode.
    @inline(__always) static func banner(_ changed: Bool, _ line: @autoclosure () -> String) {
        if changed || verbose { print(line()) }
    }
}
