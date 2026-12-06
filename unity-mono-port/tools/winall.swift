// usage: winall <pid>  -> every window of the pid, on-screen or not
import CoreGraphics
import Foundation
let pid = Int32(CommandLine.arguments[1])!
if let list = CGWindowListCopyWindowInfo([.optionAll], kCGNullWindowID) as? [[String: Any]] {
    for w in list {
        guard let p = w[kCGWindowOwnerPID as String] as? Int32, p == pid else { continue }
        let b = w[kCGWindowBounds as String] as? [String: Any] ?? [:]
        print("id=\(w[kCGWindowNumber as String] ?? "?") layer=\(w[kCGWindowLayer as String] ?? "?") onscreen=\(w[kCGWindowIsOnscreen as String] ?? 0) alpha=\(w[kCGWindowAlpha as String] ?? "?") bounds=\(b["X"] ?? "?"),\(b["Y"] ?? "?") \(b["Width"] ?? "?")x\(b["Height"] ?? "?") name=\(w[kCGWindowName as String] ?? "")")
    }
}
