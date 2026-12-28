import Darwin
import Foundation
import VisionEngine

var idleTimeout: TimeInterval = 45
let args = CommandLine.arguments
if let idx = args.firstIndex(of: "--idle-timeout"),
   idx + 1 < args.count,
   let parsed = TimeInterval(args[idx + 1]),
   parsed.isFinite,
   parsed > 0 {
    idleTimeout = parsed
}

Darwin.exit(VisionWorkerServer.run(idleTimeoutSeconds: idleTimeout))
