import Foundation
import AdaLocalCore

let args = Array(CommandLine.arguments.dropFirst())
if args.first == "mcp" {
    exit(Shim.run())
}
if let first = args.first, ["machines", "status", "forward", "tokens"].contains(first) {
    exit(CLI.run(args))
}
AdaLocalApp.main()
