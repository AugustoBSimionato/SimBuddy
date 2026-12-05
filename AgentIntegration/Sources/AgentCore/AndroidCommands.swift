import Foundation

public enum AndroidShell {
    public static func quote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    public static func command(_ words: [String]) -> String { words.map(quote).joined(separator: " ") }

    public static func isPackageName(_ value: String) -> Bool {
        value.utf8.count <= 255 && value.wholeMatch(of: /[A-Za-z][A-Za-z0-9_]*(\.[A-Za-z][A-Za-z0-9_]*)+/) != nil
    }
}

public enum AndroidStatusBar {
    private static let demo = ["am", "broadcast", "-a", "com.android.systemui.demo", "-e", "command"]

    public static func commands(parameters p: [String: String]) throws -> [[String]] {
        guard !p.isEmpty else { throw AgentFailure("At least one status bar override is required.") }
        guard p["operatorName"] == nil else { throw AgentFailure("operatorName is not supported on Android emulators.") }
        var commands: [[String]] = [["settings", "put", "global", "sysui_demo_allowed", "1"], demo + ["enter"]]
        if let time = p["time"] {
            let parts = time.split(separator: ":")
            guard parts.count == 2, let hour = Int(parts[0]), let minute = Int(parts[1]), (0...23).contains(hour), (0...59).contains(minute), parts[1].count == 2 else {
                throw AgentFailure("Android emulators require time as HH:MM.")
            }
            commands.append(demo + ["clock", "-e", "hhmm", String(format: "%02d%02d", hour, minute)])
        }
        if p["batteryLevel"] != nil || p["batteryState"] != nil {
            var battery = demo + ["battery"]
            if let raw = p["batteryLevel"] {
                guard let level = Int(raw), (0...100).contains(level) else { throw AgentFailure("Invalid batteryLevel.") }
                battery += ["-e", "level", String(level)]
            }
            if let state = p["batteryState"] {
                guard ["charging", "charged", "discharging"].contains(state) else { throw AgentFailure("Invalid batteryState.") }
                battery += ["-e", "plugged", state == "discharging" ? "false" : "true"]
            }
            commands.append(battery)
        }
        if p["wifiMode"] != nil || p["wifiBars"] != nil {
            let mode = p["wifiMode"] ?? "active"
            guard ["active", "searching", "failed"].contains(mode) else { throw AgentFailure("Invalid wifiMode.") }
            if mode == "active" {
                let bars = try p["wifiBars"].map { raw -> Int in
                    guard let bars = Int(raw), (0...3).contains(bars) else { throw AgentFailure("Invalid wifiBars.") }
                    return bars
                } ?? 3
                commands.append(demo + ["network", "-e", "wifi", "show", "-e", "level", String([0, 1, 3, 4][bars])])
            } else {
                commands.append(demo + ["network", "-e", "wifi", "hide"])
            }
        }
        if p["cellularMode"] != nil || p["cellularBars"] != nil || p["dataNetwork"] != nil {
            let mode = p["cellularMode"] ?? "active"
            guard ["active", "searching", "failed", "notSupported"].contains(mode) else { throw AgentFailure("Invalid cellularMode.") }
            if mode == "notSupported" {
                commands.append(demo + ["network", "-e", "mobile", "hide"])
            } else {
                var mobile = demo + ["network", "-e", "mobile", "show"]
                let bars = try p["cellularBars"].map { raw -> Int in
                    guard let bars = Int(raw), (0...4).contains(bars) else { throw AgentFailure("Invalid cellularBars.") }
                    return bars
                } ?? 4
                mobile += ["-e", "level", String(mode == "active" ? bars : 0)]
                if let network = p["dataNetwork"] {
                    let types = ["wifi": nil, "hide": nil, "3g": "3g", "4g": "4g", "lte": "lte", "lte-a": "lte+", "lte+": "lte+",
                                 "5g": "5g", "5g+": "5g+", "5g-uwb": "5g+", "5g-uc": "5g+"] as [String: String?]
                    guard let type = types[network] else { throw AgentFailure("Invalid dataNetwork.") }
                    if let type { mobile += ["-e", "datatype", type] }
                }
                commands.append(mobile)
            }
        }
        commands.append(demo + ["notifications", "-e", "visible", "false"])
        return commands
    }

    public static let clear: [[String]] = [demo + ["exit"]]
}

public enum AndroidCommands {
    public static let picturesDirectory = "/sdcard/Pictures/SimBuddy"
    public static let downloadsDirectory = "/sdcard/Download/SimBuddy"
    static let bootWait = "while [ \"$(getprop sys.boot_completed)\" != 1 ]; do sleep 1; done"

    public static func serial(port: Int) -> String { "emulator-\(port)" }

    public static func freePort(excluding used: Set<Int>) -> Int? {
        stride(from: 5554, through: 5682, by: 2).first { !used.contains($0) }
    }

    public static func adb(_ toolchain: AndroidToolchain, _ serial: String, _ arguments: [String],
                           timeout: TimeInterval? = nil, workingDirectory: String? = nil) -> AgentCommand {
        .init(executable: toolchain.adb, arguments: ["-s", serial] + arguments, environment: toolchain.environment,
              workingDirectory: workingDirectory, timeout: timeout)
    }

    public static func shell(_ toolchain: AndroidToolchain, _ serial: String, _ commands: [[String]], timeout: TimeInterval? = nil) -> AgentCommand {
        adb(toolchain, serial, ["shell", commands.map(AndroidShell.command).joined(separator: " && ")], timeout: timeout)
    }

    public static func boot(_ toolchain: AndroidToolchain, avd: String, port: Int) -> [AgentCommand] {
        [.init(executable: toolchain.emulator, arguments: ["-avd", avd, "-port", String(port)],
               environment: toolchain.environment, detached: true),
         waitForBoot(toolchain, serial: serial(port: port))]
    }

    public static func waitForBoot(_ toolchain: AndroidToolchain, serial: String) -> AgentCommand {
        adb(toolchain, serial, ["wait-for-device", "shell", bootWait], timeout: 300)
    }

    static let waitUntilGone = "while \"$0\" devices | grep -q \"^$1[[:space:]]\"; do sleep 1; done"

    public static func shutdown(_ toolchain: AndroidToolchain, serial: String) -> [AgentCommand] {
        [adb(toolchain, serial, ["emu", "kill"], timeout: 30),
         .init(executable: "/bin/sh", arguments: ["-c", waitUntilGone, toolchain.adb, serial], environment: toolchain.environment, timeout: 60)]
    }

    public static func reboot(_ toolchain: AndroidToolchain, serial: String) -> [AgentCommand] {
        [adb(toolchain, serial, ["reboot"], timeout: 60), waitForBoot(toolchain, serial: serial)]
    }

    static func validatedAVDPath(_ path: String, avdHome: String) throws -> String {
        let standardized = (path as NSString).standardizingPath
        let home = (avdHome as NSString).standardizingPath
        guard standardized.hasPrefix(home + "/"), standardized.hasSuffix(".avd"),
              !standardized.dropFirst(home.count + 1).contains("/") else {
            throw AgentFailure("The AVD folder is outside the Android AVD home.")
        }
        return standardized
    }

    public static func erase(_ toolchain: AndroidToolchain, avdPath: String) throws -> [AgentCommand] {
        let path = try validatedAVDPath(avdPath, avdHome: toolchain.avdHome)
        let files = ["userdata-qemu.img", "userdata-qemu.img.qcow2", "cache.img", "cache.img.qcow2",
                     "encryptionkey.img", "encryptionkey.img.qcow2", "snapshots"].map { path + "/" + $0 }
        return [.init(executable: "/bin/rm", arguments: ["-rf", "--"] + files)]
    }

    public static func delete(_ toolchain: AndroidToolchain, avdID: String, avdPath: String, serial: String?) throws -> [AgentCommand] {
        guard AndroidAVD.isValidID(avdID) else { throw AgentFailure("Invalid AVD name.") }
        let path = try validatedAVDPath(avdPath, avdHome: toolchain.avdHome)
        let ini = (toolchain.avdHome as NSString).standardizingPath + "/" + avdID + ".ini"
        return (serial.map { shutdown(toolchain, serial: $0) } ?? []) + [.init(executable: "/bin/rm", arguments: ["-rf", "--", path, ini])]
    }

    public static func push(_ toolchain: AndroidToolchain, serial: String, file: String, photo: Bool) throws -> [AgentCommand] {
        let name = (file as NSString).lastPathComponent
        guard file.hasPrefix("/"), !name.isEmpty, !name.hasPrefix("."), !name.contains("\n") else { throw AgentFailure("Invalid file.") }
        let directory = photo ? picturesDirectory : downloadsDirectory
        let remote = directory + "/" + name
        return [shell(toolchain, serial, [["mkdir", "-p", directory]]),
                adb(toolchain, serial, ["push", file, remote]),
                scan(toolchain, serial: serial, remotePath: remote)]
    }

    public static func scan(_ toolchain: AndroidToolchain, serial: String, remotePath: String) -> AgentCommand {
        let uri = "file://" + (remotePath.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? remotePath)
        return shell(toolchain, serial, [["am", "broadcast", "-a", "android.intent.action.MEDIA_SCANNER_SCAN_FILE", "-d", uri]])
    }

    public static func listShared(_ toolchain: AndroidToolchain, serial: String) -> AgentCommand {
        adb(toolchain, serial, ["shell", "for d in \(picturesDirectory) \(downloadsDirectory); do [ -d \"$d\" ] && find \"$d\" -maxdepth 1 -type f -exec stat -c '%Y|%n' {} +; done; true"])
    }

    public static func parseShared(_ output: String) -> [(path: String, date: Date)] {
        output.split(whereSeparator: \.isNewline).compactMap { line in
            guard let separator = line.firstIndex(of: "|"), let seconds = TimeInterval(line[..<separator]) else { return nil }
            let path = String(line[line.index(after: separator)...]).trimmingCharacters(in: .whitespacesAndNewlines)
            guard path.hasPrefix(picturesDirectory + "/") || path.hasPrefix(downloadsDirectory + "/") else { return nil }
            return (path, Date(timeIntervalSince1970: seconds))
        }
    }

    public static func removeShared(_ toolchain: AndroidToolchain, serial: String, paths: [String]) throws -> [AgentCommand] {
        guard !paths.isEmpty else { return [] }
        for path in paths {
            let standardized = (path as NSString).standardizingPath
            guard standardized == path, path.hasPrefix(picturesDirectory + "/") || path.hasPrefix(downloadsDirectory + "/") else {
                throw AgentFailure("Only files sent by SimBuddy can be removed.")
            }
        }
        return [shell(toolchain, serial, [["rm", "-f", "--"] + paths])] + paths.map { scan(toolchain, serial: serial, remotePath: $0) }
    }

    public static func capture(_ toolchain: AndroidToolchain, serial: String, path: String, video seconds: Int?) -> [AgentCommand] {
        let remote = "/data/local/tmp/simbuddy-\(UUID().uuidString)." + (seconds == nil ? "png" : "mp4")
        let record = seconds.map { ["screenrecord", "--time-limit", String($0), remote] } ?? ["screencap", "-p", remote]
        return [shell(toolchain, serial, [record]),
                adb(toolchain, serial, ["pull", remote, path]),
                shell(toolchain, serial, [["rm", "-f", remote]])]
    }
}

public final class AndroidPortReservations: @unchecked Sendable {
    public static let shared = AndroidPortReservations()
    private let lock = NSLock()
    private var ports: Set<Int> = []
    public init() {}

    public var reserved: Set<Int> { lock.withLock { ports } }

    public func reserve(excluding used: Set<Int>) -> Int? {
        lock.withLock {
            guard let port = AndroidCommands.freePort(excluding: used.union(ports)) else { return nil }
            ports.insert(port)
            return port
        }
    }

    public func insert(_ reserved: Set<Int>) { lock.withLock { ports.formUnion(reserved) } }
    public func release(_ reserved: Set<Int>) { lock.withLock { ports.subtract(reserved) } }
}
