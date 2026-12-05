import Foundation

public struct AndroidAVD: Equatable, Sendable {
    public let id: String
    public let name: String
    public let path: String
    public let apiLevel: String?
    public let deviceName: String?

    public init(id: String, name: String, path: String, apiLevel: String? = nil, deviceName: String? = nil) {
        self.id = id; self.name = name; self.path = path; self.apiLevel = apiLevel; self.deviceName = deviceName
    }

    public static func isValidID(_ id: String) -> Bool {
        guard let first = id.unicodeScalars.first, CharacterSet.alphanumerics.contains(first), id.utf8.count <= 128 else { return false }
        return id.unicodeScalars.allSatisfy { $0.isASCII && (CharacterSet.alphanumerics.contains($0) || "._-".unicodeScalars.contains($0)) }
    }

    public static func properties(_ text: String) -> [String: String] {
        var result: [String: String] = [:]
        for line in text.split(whereSeparator: \.isNewline) {
            guard let separator = line.firstIndex(of: "=") else { continue }
            let key = line[..<separator].trimmingCharacters(in: .whitespaces)
            let value = line[line.index(after: separator)...].trimmingCharacters(in: .whitespaces)
            if !key.isEmpty { result[key] = value }
        }
        return result
    }

    public static func parse(id: String, ini: String, config: String?, avdHome: String) -> AndroidAVD? {
        guard isValidID(id) else { return nil }
        let pointer = properties(ini)
        let rawPath = pointer["path"].flatMap { $0.isEmpty ? nil : $0 } ?? avdHome + "/" + id + ".avd"
        let path = (rawPath as NSString).standardizingPath
        let settings = config.map(properties) ?? [:]
        let target = pointer["target"] ?? settings["target"]
        let apiLevel = target.flatMap { $0.hasPrefix("android-") ? String($0.dropFirst("android-".count)) : nil }
        let name = settings["avd.ini.displayname"].flatMap { $0.isEmpty ? nil : $0 } ?? id.replacingOccurrences(of: "_", with: " ")
        return AndroidAVD(id: id, name: name, path: path, apiLevel: apiLevel, deviceName: settings["hw.device.name"])
    }
}

public final class AndroidSerialCache: @unchecked Sendable {
    private let lock = NSLock()
    private var names: [String: String] = [:]
    public init() {}
    func name(for serial: String) -> String? { lock.withLock { names[serial] } }
    func store(_ name: String, for serial: String) { lock.withLock { names[serial] = name } }
    func retain(_ serials: Set<String>) { lock.withLock { names = names.filter { serials.contains($0.key) } } }
}

public enum AndroidInventory {
    public static let idPrefix = "android:"

    public static func deviceID(avd: String) -> String { idPrefix + avd }

    public static func avdID(fromDeviceID id: String) -> String? {
        guard id.hasPrefix(idPrefix) else { return nil }
        let avd = String(id.dropFirst(idPrefix.count))
        return AndroidAVD.isValidID(avd) ? avd : nil
    }

    public static func runtimeIdentifier(apiLevel: String?) -> String { "android-" + (apiLevel ?? "unknown") }

    public static func versionName(apiLevel: String?) -> String? {
        guard let major = apiLevel?.split(separator: ".").first.flatMap({ Int($0) }) else { return nil }
        let versions = [21: "5.0", 22: "5.1", 23: "6", 24: "7.0", 25: "7.1", 26: "8.0", 27: "8.1", 28: "9", 29: "10",
                        30: "11", 31: "12", 32: "12L", 33: "13", 34: "14", 35: "15", 36: "16", 37: "17"]
        return versions[major]
    }

    public static func port(fromSerial serial: String) -> Int? {
        guard serial.hasPrefix("emulator-"), let port = Int(serial.dropFirst("emulator-".count)), (5554...5682).contains(port) else { return nil }
        return port
    }

    public static func parseDevices(_ output: String) -> [(serial: String, state: String)] {
        output.split(whereSeparator: \.isNewline).compactMap { line in
            let columns = line.split(whereSeparator: \.isWhitespace).map(String.init)
            guard columns.count >= 2, port(fromSerial: columns[0]) != nil else { return nil }
            return (columns[0], columns[1])
        }
    }

    public static func readAVDs(in avdHome: String, fileManager: FileManager = .default) -> [AndroidAVD] {
        guard let entries = try? fileManager.contentsOfDirectory(atPath: avdHome) else { return [] }
        return entries.filter { $0.hasSuffix(".ini") }.sorted().compactMap { entry in
            let id = String(entry.dropLast(".ini".count))
            guard let ini = try? String(contentsOfFile: avdHome + "/" + entry, encoding: .utf8) else { return nil }
            let path = AndroidAVD.properties(ini)["path"] ?? avdHome + "/" + id + ".avd"
            let config = try? String(contentsOfFile: path + "/config.ini", encoding: .utf8)
            return AndroidAVD.parse(id: id, ini: ini, config: config, avdHome: avdHome)
        }
    }

    public static func load(toolchain: AndroidToolchain, cache: AndroidSerialCache,
                            avds: [AndroidAVD]? = nil,
                            run: @escaping @Sendable (AgentCommand) async -> AgentProcessResult) async -> [AgentDevice]? {
        let avds = avds ?? readAVDs(in: toolchain.avdHome)
        let listing = await run(.init(executable: toolchain.adb, arguments: ["devices"]))
        guard listing.succeeded else { return nil }
        let running = parseDevices(listing.output)
        cache.retain(Set(running.map(\.serial)))
        let states = await withTaskGroup(of: (String, String, String)?.self) { group in
            for (serial, adbState) in running {
                group.addTask {
                    var name = adbState == "device" ? cache.name(for: serial) : nil
                    if name == nil {
                        let result = await run(.init(executable: toolchain.adb, arguments: ["-s", serial, "emu", "avd", "name"], timeout: 5))
                        if result.succeeded, let first = result.output.split(whereSeparator: \.isNewline).first {
                            let value = first.trimmingCharacters(in: .whitespacesAndNewlines)
                            if AndroidAVD.isValidID(value) { cache.store(value, for: serial); name = value }
                        }
                    }
                    guard let name else { return nil }
                    guard adbState == "device" else { return (name, serial, "Booting") }
                    let boot = await run(.init(executable: toolchain.adb, arguments: ["-s", serial, "shell", "getprop", "sys.boot_completed"]))
                    let booted = boot.succeeded && boot.output.trimmingCharacters(in: .whitespacesAndNewlines) == "1"
                    return (name, serial, booted ? "Booted" : "Booting")
                }
            }
            var states: [String: (serial: String, state: String)] = [:]
            for await entry in group { if let (name, serial, state) = entry { states[name] = (serial, state) } }
            return states
        }
        return avds.map { avd in
            let running = states[avd.id]
            return AgentDevice(id: deviceID(avd: avd.id), name: avd.name, state: running?.state ?? "Shutdown",
                               runtime: runtimeIdentifier(apiLevel: avd.apiLevel), platform: .android,
                               android: .init(avdID: avd.id, avdPath: avd.path, apiLevel: avd.apiLevel,
                                              deviceName: avd.deviceName, serial: running?.serial))
        }
    }
}
