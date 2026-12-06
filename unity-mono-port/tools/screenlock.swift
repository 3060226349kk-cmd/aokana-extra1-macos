// usage: screenlock  -> "screenLocked: 0|1 ... displayAsleep: 0|1"
import CoreGraphics
import Foundation
let d = CGSessionCopyCurrentDictionary() as? [String: Any] ?? [:]
print("screenLocked:", d["CGSSessionScreenIsLocked"] ?? 0, " onConsole:", d["kCGSSessionOnConsoleKey"] ?? "?")
print("displayAsleep:", CGDisplayIsAsleep(CGMainDisplayID()), " idleSeconds:", CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: CGEventType(rawValue: ~0)!))
