import Foundation

/// The renderer's JavaScript frontend uses the standard enumerants on the context constructors and prototypes.
nonisolated enum WebGLInterfaceConstants {
    static let source: String = {
        var target: String?
        var definitions: [String] = []
        for line in WebKitSurface.data.split(separator: "\n") {
            if line.hasPrefix("I\t") || line.hasPrefix("B\t") || line.hasPrefix("N\t") {
                let fields = line.split(separator: "\t", omittingEmptySubsequences: false)
                if fields[0] == "I", fields.count > 1, (fields[1] == "WebGLRenderingContext" || fields[1] == "WebGL2RenderingContext") {
                    target = String(fields[1])
                } else {
                    target = nil
                }
                continue
            }
            guard let target, line.hasPrefix("P\t") || line.hasPrefix("S\t") else { continue }
            let fields = line.split(separator: "\t", maxSplits: 2)
            guard fields.count == 3, fields[2].hasPrefix("de:n"), let value = Int64(fields[2].dropFirst(4)) else { continue }
            let object = fields[0] == "S" ? target : "\(target).prototype"
            definitions.append("Object.defineProperty(window.\(object),'\(fields[1])',{value:\(value),enumerable:true});")
        }
        return definitions.joined(separator: "\n")
    }()
}
