import Foundation
import KeylinePointerModule

var args = Array(CommandLine.arguments.dropFirst())
var root = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".hammerspoon")
if args.first == "--config-dir", args.count >= 3 { args.removeFirst(); root = URL(fileURLWithPath: args.removeFirst(), isDirectory: true) }
let module = PointerModule(root: root)
func printJSON<T: Encodable>(_ value: T) throws {
    let encoder = JSONEncoder(); encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    print(String(decoding: try encoder.encode(value), as: UTF8.self))
}
do {
    switch args.first {
    case "install":
        guard args.count == 3, args[2] == "--accept-code" else { throw PointerModuleError.unsafe("Usage: keyline-pointer install /path/to/module --accept-code\nOnly install Lua packages you trust; checksum verification is not a signature.") }
        try module.install(from: URL(fileURLWithPath: args[1], isDirectory: true))
        print("Installed, disabled. Run keyline-pointer enable to start and verify conversion.")
    case "enable", "disable":
        let result = try module.setEnabled(args[0] == "enable")
        print(result.condition.message)
        if let state = result.state { try printJSON(state) }
    case "speed":
        guard args.count == 2, let speed = Double(args[1]) else { throw PointerModuleError.unsafe("Usage: keyline-pointer speed 100...1500") }
        print(try module.setSpeed(speed).condition.message)
    case "signals":
        guard args.count == 2, let signals = PointerConfiguration.Signals(rawValue: args[1]) else { throw PointerModuleError.unsafe("Usage: keyline-pointer signals functionKeys|hyper") }
        print(try module.setSignals(signals).condition.message)
    case "exclude":
        guard args.count >= 2 else { throw PointerModuleError.unsafe("Usage: keyline-pointer exclude BUNDLE_ID...|none") }
        let applications = args[1] == "none" && args.count == 2 ? [] : Array(args.dropFirst())
        print(try module.setExcludedApplications(applications).condition.message)
    case "inputs":
        try printJSON(module.inputGroups())
    case "status":
        print("installed: \(module.installed), version: \(module.installedVersion() ?? "—")")
        print(module.snapshot().condition.message)
        if module.installed { try printJSON(module.configuration()) }
        if let state = module.state() { try printJSON(state) } else { print("runtime: unknown / not loaded") }
    case "uninstall":
        try module.uninstall(); print("Removed module files and loader. Other scripts and Keyline schemes were not changed.")
    default:
        print("""
        keyline-pointer [--config-dir PATH] <command>
          install PACKAGE --accept-code   Install trusted Lua package (disabled)
          enable | disable                Apply and verify conversion state
          speed 100...1500                 Pointer speed in pixels/second
          signals functionKeys|hyper      Fixed keyboard signal set
          exclude ID...|none              Apps where conversion pauses
          status                          Actual state, separate from desired state
          uninstall                       Release inputs and remove owned files only

        View the installed input groups with the inputs command.
        """)
    }
} catch {
    FileHandle.standardError.write(Data((error.localizedDescription + "\n").utf8)); exit(1)
}
