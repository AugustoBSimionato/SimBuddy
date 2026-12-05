import Foundation

public struct AgentCommand: Sendable, Equatable {
    public let executable: String
    public let arguments: [String]
    public let standardInput: Data?
    public let environment: [String: String]
    public let workingDirectory: String?
    public let detached: Bool
    public let timeout: TimeInterval?
    public init(executable: String = "/usr/bin/xcrun", arguments: [String], standardInput: Data? = nil,
                environment: [String: String] = [:], workingDirectory: String? = nil,
                detached: Bool = false, timeout: TimeInterval? = nil) {
        self.executable = executable; self.arguments = arguments; self.standardInput = standardInput
        self.environment = environment; self.workingDirectory = workingDirectory
        self.detached = detached; self.timeout = timeout
    }
}

public struct AgentExecutionPlan: Sendable {
    public let operation: String
    public let category: AgentCategory
    public let deviceIDs: [String]
    public let targetIDs: [String]
    public let commands: [AgentCommand]
    public let resultBundlePath: String?
    public let androidPorts: Set<Int>
}

public struct AgentOperationDefinition: Codable, Sendable {
    public let name: String
    public let category: AgentCategory
    public let requiredParameters: [String]
    public let optionalParameters: [String]
    public let platforms: [AgentPlatform]
    public init(_ name: String, _ category: AgentCategory, _ required: [String] = [], _ optional: [String] = [],
                platforms: [AgentPlatform] = [.apple]) {
        self.name = name; self.category = category; requiredParameters = required; optionalParameters = optional
        self.platforms = platforms
    }
}

public enum OperationCatalog {
    private static let both: [AgentPlatform] = [.apple, .android]

    public static let definitions: [AgentOperationDefinition] = [
        .init("boot", .boot, platforms: both), .init("shutdown", .stop, platforms: both), .init("reboot", .stop, platforms: both),
        .init("erase", .destructive, platforms: both), .init("delete", .destructive, platforms: both),
        .init("create", .configuration, ["name", "deviceType", "runtime"]),
        .init("clone", .configuration, ["name"]), .init("rename", .configuration, ["name"]),
        .init("pair", .configuration), .init("unpair", .configuration, ["pairID"]),
        .init("pair_activate", .configuration, ["pairID"]),
        .init("listapps", .inspection, platforms: both), .init("appinfo", .inspection, ["bundleID"], platforms: both),
        .init("get_app_container", .inspection, ["bundleID"], ["container"]),
        .init("getenv", .inspection, ["variable"]),
        .init("install", .apps, ["path"], platforms: both), .init("uninstall", .apps, ["bundleID"], platforms: both),
        .init("launch", .apps, ["bundleID"], platforms: both), .init("terminate", .apps, ["bundleID"], platforms: both),
        .init("install_app_data", .destructive, ["path"]),
        .init("addmedia", .content, ["path"], platforms: both), .init("openurl", .apps, ["url"], platforms: both),
        .init("pbcopy", .content, ["text"]), .init("pbpaste", .inspection),
        .init("push", .content, ["bundleID", "payload"]),
        .init("screenshot", .capture, ["path"], platforms: both), .init("recordVideo", .capture, ["path"]),
        .init("recordVideo", .capture, ["path"], ["seconds"], platforms: [.android]),
        .init("location.set", .configuration, ["latitude", "longitude"], platforms: both),
        .init("location.clear", .configuration),
        .init("location.list", .inspection), .init("location.run", .configuration, ["scenario"]),
        .init("location.start", .configuration, ["waypoints"], ["speed", "interval", "distance"]),
        .init("io.enumerate", .inspection), .init("io.screen.power", .configuration, ["value"], platforms: both),
        .init("io.screen.geometry", .configuration, ["width", "height"], ["scale"], platforms: both),
        .init("privacy.grant", .configuration, ["service", "bundleID"], platforms: both),
        .init("privacy.revoke", .configuration, ["service", "bundleID"], platforms: both),
        .init("privacy.reset", .configuration, ["service"], ["bundleID"], platforms: both),
        .init("status_bar.clear", .configuration, platforms: both),
        .init("status_bar.override", .configuration, [], ["time", "batteryState", "batteryLevel", "wifiMode", "wifiBars", "cellularMode", "cellularBars", "operatorName", "dataNetwork"], platforms: both),
        .init("ui.appearance.get", .inspection, platforms: both), .init("ui.appearance.set", .configuration, ["value"], platforms: both),
        .init("ui.increase_contrast.get", .inspection, platforms: both), .init("ui.increase_contrast.set", .configuration, ["value"], platforms: both),
        .init("ui.content_size.get", .inspection, platforms: both), .init("ui.content_size.set", .configuration, ["value"], platforms: both),
        .init("keychain.reset", .destructive), .init("keychain.add-root-cert", .configuration, ["path"]),
        .init("keychain.add-cert", .configuration, ["path"]), .init("icloud_sync", .content),
        .init("logverbose", .configuration, ["value"]),
        .init("getprop", .inspection, [], ["property"], platforms: [.android]),
        .init("logcat", .inspection, [], ["lines"], platforms: [.android]),
        .init("clear_app_data", .destructive, ["bundleID"], platforms: [.android]),
        .init("test", .tests, ["projectPath", "scheme"], ["action", "onlyTesting", "skipTesting"]),
        .init("test", .tests, ["projectPath"], ["task", "onlyTesting", "skipTesting"], platforms: [.android])
    ]

    public static var operationNames: [String] {
        var seen = Set<String>()
        return definitions.map(\.name).filter { seen.insert($0).inserted }
    }

    public static func definition(_ name: String, for platform: AgentPlatform) -> AgentOperationDefinition? {
        definitions.first { $0.name == name && $0.platforms.contains(platform) }
    }

    private static let contentSizes = ["extra-small", "small", "medium", "large", "extra-large", "extra-extra-large", "extra-extra-extra-large", "accessibility-medium", "accessibility-large", "accessibility-extra-large", "accessibility-extra-extra-large", "accessibility-extra-extra-extra-large"]

    private struct Parameters {
        let values: [String: String]
        subscript(_ key: String) -> String? { values[key] }
        subscript(_ key: String, default value: String) -> String { values[key] ?? value }
        var isEmpty: Bool { values.isEmpty }
        func value(_ key: String) throws -> String {
            guard let value = values[key], !value.isEmpty, !value.hasPrefix("-") else { throw AgentFailure("Invalid parameter: \(key).") }
            return value
        }
        func path(_ key: String) throws -> String {
            let path = try value(key)
            guard path.hasPrefix("/") else { throw AgentFailure("\(key) must be an absolute path.") }
            return path
        }
        func choice(_ key: String, _ options: [String]) throws -> String {
            let result = try value(key)
            guard options.contains(result) else { throw AgentFailure("Invalid \(key): expected \(options.joined(separator: ", ")).") }
            return result
        }
        func number(_ key: String, in range: ClosedRange<Int>) throws -> Int {
            guard let number = Int(try value(key)), range.contains(number) else { throw AgentFailure("Invalid \(key).") }
            return number
        }
        func coordinate() throws -> (latitude: Double, longitude: Double) {
            guard let lat = Double(values["latitude", default: ""]), let lon = Double(values["longitude", default: ""]),
                  lat.isFinite, lon.isFinite, (-90...90).contains(lat), (-180...180).contains(lon) else { throw AgentFailure("Invalid coordinates.") }
            return (lat, lon)
        }
        func testFilters(_ key: String, pattern: Regex<Substring>) throws -> [String] {
            guard let raw = values[key] else { return [] }
            return try raw.split(separator: ",").map(String.init).map { filter in
                guard !filter.isEmpty, !filter.hasPrefix("-"), filter.wholeMatch(of: pattern) != nil else { throw AgentFailure("Invalid test filter.") }
                return filter
            }
        }
    }

    public static func plan(_ input: AgentOperationInput, inventory: AgentInventory,
                            resultBundlePath: String? = nil) throws -> AgentExecutionPlan {
        let named = definitions.filter { $0.name == input.operation }
        guard let primary = named.first else {
            throw AgentFailure("Unsupported operation. Use describe_operations for the classified catalog.")
        }
        let p = Parameters(values: input.parameters)
        let available = Dictionary(uniqueKeysWithValues: inventory.devices.map { ($0.id, $0) })
        func supported(_ device: AgentDevice) -> Bool { named.contains { $0.platforms.contains(device.platform) } }
        var ids = Set<String>()
        for target in input.devices {
            switch target {
            case "all": ids.formUnion(inventory.devices.filter(supported).map(\.id))
            case "booted": ids.formUnion(inventory.devices.filter { $0.state == "Booted" && supported($0) }.map(\.id))
            default:
                let wellFormed = UUID(uuidString: target) != nil || AndroidInventory.avdID(fromDeviceID: target) != nil
                guard wellFormed, let device = available[target] else { throw AgentFailure("Unknown simulator or emulator ID: \(target).") }
                guard supported(device) else {
                    throw AgentFailure("\(input.operation) is not available for \(device.platform == .android ? "Android emulators" : "Apple simulators").")
                }
                ids.insert(target)
            }
        }
        let platforms = ids.isEmpty ? [AgentPlatform.apple] : Set(ids.compactMap { available[$0]?.platform }).sorted { $0.rawValue < $1.rawValue }
        for platform in platforms {
            guard let definition = definition(input.operation, for: platform) else { throw AgentFailure("Unsupported operation for this device.") }
            let allowed = Set(definition.requiredParameters + definition.optionalParameters)
            guard Set(input.parameters.keys).isSubset(of: allowed),
                  input.parameters.values.allSatisfy({ !$0.contains("\0") && $0.utf8.count <= 1_048_576 }) else {
                throw AgentFailure("Unknown parameter or invalid value.")
            }
            for key in definition.requiredParameters where input.parameters[key]?.isEmpty != false {
                throw AgentFailure("Missing parameter: \(key).")
            }
        }
        if ["unpair", "pair_activate"].contains(input.operation) {
            let pairID = try p.value("pairID")
            guard input.devices.isEmpty, let pair = inventory.pairs[pairID], available[pair.watch] != nil, available[pair.phone] != nil else {
                throw AgentFailure("Unknown pair, unavailable peer, or unexpected devices.")
            }
            ids.formUnion([pair.watch, pair.phone])
        }
        if input.operation == "create" {
            guard input.devices.isEmpty else { throw AgentFailure("create does not accept existing devices.") }
        } else {
            guard !ids.isEmpty else { throw AgentFailure("At least one available simulator is required.") }
        }
        if ["clone", "rename", "test", "recordVideo"].contains(input.operation), ids.count != 1 {
            throw AgentFailure("This operation requires exactly one simulator.")
        }
        if input.operation == "pair", ids.count != 2 { throw AgentFailure("pair requires a watch and a phone UDID, in that order.") }
        if ["screenshot", "recordVideo"].contains(input.operation), ids.count != 1 {
            throw AgentFailure("Captures require one simulator and an explicit output path.")
        }
        let related = inventory.relatedIDs(ids).sorted()
        guard Set(available.keys).isSuperset(of: related) else { throw AgentFailure("A paired simulator is unavailable.") }
        var commands: [AgentCommand] = []
        var bundle: String?
        var ports = Set<Int>()
        let usedPorts = Set(inventory.devices.compactMap { $0.android?.port }).union(inventory.reservedAndroidPorts)
        let androidIDs = ids.sorted().filter { available[$0]?.platform == .android }
        if !androidIDs.isEmpty {
            guard let toolchain = inventory.android else { throw AgentFailure("The Android SDK was not found.", code: .unavailable) }
            for id in androidIDs {
                commands += try androidCommands(input.operation, device: available[id]!, toolchain: toolchain, p: p) {
                    guard let port = AndroidCommands.freePort(excluding: usedPorts.union(ports)) else { throw AgentFailure("No free emulator port.") }
                    ports.insert(port)
                    return port
                }
            }
        }
        let appleIDs = ids.sorted().filter { available[$0]?.platform != .android }
        if input.operation == "test", let id = appleIDs.first {
            let project = try p.path("projectPath")
            let suffix = URL(fileURLWithPath: project).pathExtension
            guard ["xcodeproj", "xcworkspace"].contains(suffix), let resultBundlePath else { throw AgentFailure("An Xcode project/workspace and result path are required.") }
            let action = try p["action"].map { _ in try p.choice("action", ["test", "test-without-building"]) } ?? "test"
            var args = ["xcodebuild", action, suffix == "xcworkspace" ? "-workspace" : "-project", project,
                        "-scheme", try p.value("scheme"), "-destination", "id=\(id)",
                        "-parallel-testing-enabled", "NO", "-maximum-concurrent-test-simulator-destinations", "1",
                        "-resultBundlePath", resultBundlePath]
            for (key, flag) in [("onlyTesting", "-only-testing:"), ("skipTesting", "-skip-testing:")] {
                if let filters = p[key] {
                    for filter in filters.split(separator: ",").map(String.init) {
                        guard !filter.isEmpty, !filter.contains("\n"), !filter.hasPrefix("-") else { throw AgentFailure("Invalid test filter.") }
                        args.append(flag + filter)
                    }
                }
            }
            commands = [.init(arguments: args)]
            bundle = resultBundlePath
        } else if input.operation == "create" {
            let runtime = try p.value("runtime"), deviceType = try p.value("deviceType")
            guard runtime.hasPrefix("com.apple.CoreSimulator.SimRuntime."), deviceType.hasPrefix("com.apple.CoreSimulator.SimDeviceType.") else {
                throw AgentFailure("Use complete runtime and device type identifiers.")
            }
            commands = [.init(arguments: ["simctl", "create", try p.value("name"), deviceType, runtime])]
        } else if input.operation == "pair" {
            guard input.devices.count == 2, ids.count == 2,
                  available[input.devices[0]]?.runtime.contains("watchOS") == true,
                  available[input.devices[1]]?.runtime.contains("iOS") == true else {
                throw AgentFailure("pair requires explicit watch and phone UDIDs, in that order.")
            }
            commands = [.init(arguments: ["simctl", "pair"] + input.devices)]
        } else if ["unpair", "pair_activate"].contains(input.operation) {
            commands = [.init(arguments: ["simctl", input.operation, try p.value("pairID")])]
        } else if input.operation != "test" {
            for id in appleIDs {
                commands += try appleCommands(input.operation, id: id, p: p)
            }
        }
        let targets = ["create", "pair", "unpair", "pair_activate"].contains(input.operation) ? input.devices : ids.sorted()
        return AgentExecutionPlan(operation: input.operation, category: primary.category, deviceIDs: related, targetIDs: targets,
                                  commands: commands, resultBundlePath: bundle, androidPorts: ports)
    }

    private static func appleCommands(_ operation: String, id: String, p: Parameters) throws -> [AgentCommand] {
        var args = [operation, id]
        var stdin: Data?
        switch operation {
        case "boot", "shutdown", "reboot", "erase", "delete", "listapps", "pbpaste", "icloud_sync": break
        case "clone", "rename": args.append(try p.value("name"))
        case "install", "addmedia": args.append(try p.path("path"))
        case "uninstall", "launch", "terminate", "appinfo": args.append(try p.value("bundleID"))
        case "get_app_container": args += [try p.value("bundleID"), try p["container"].map { _ in try p.choice("container", ["app", "data", "groups"]) } ?? "app"]
        case "getenv": args.append(try p.value("variable"))
        case "install_app_data": args.append(try p.path("path"))
        case "openurl":
            let url = try p.value("url")
            guard URL(string: url)?.scheme != nil else { throw AgentFailure("An absolute URL is required.") }
            args.append(url)
        case "pbcopy": stdin = Data(p["text", default: ""].utf8)
        case "push":
            let payload = Data(p["payload", default: ""].utf8)
            guard (try? JSONSerialization.jsonObject(with: payload)) is [String: Any] else { throw AgentFailure("Push payload must be a JSON object.") }
            args += [try p.value("bundleID"), "-"]; stdin = payload
        case "screenshot": args = ["io", id, "screenshot", "--type=png", try p.path("path")]
        case "recordVideo": args = ["io", id, "recordVideo", "--codec=h264", try p.path("path")]
        case "location.set":
            let point = try p.coordinate()
            args = ["location", id, "set", "\(point.latitude),\(point.longitude)"]
        case "location.clear", "location.list": args = ["location", id, String(operation.split(separator: ".")[1])]
        case "location.run": args = ["location", id, "run", try p.value("scenario")]
        case "location.start":
            let points = p["waypoints", default: ""].split(whereSeparator: \.isWhitespace).map(String.init)
            guard points.count >= 2, points.allSatisfy({ point in
                let components = point.split(separator: ",")
                guard components.count == 2, let lat = Double(components[0]), let lon = Double(components[1]) else { return false }
                return lat.isFinite && lon.isFinite && (-90...90).contains(lat) && (-180...180).contains(lon)
            }), p["distance"] == nil || p["interval"] == nil else { throw AgentFailure("Use at least two space-separated latitude,longitude waypoints and either distance or interval.") }
            args = ["location", id, "start"]
            for key in ["speed", "distance", "interval"] {
                if let raw = p[key] {
                    guard let number = Double(raw), number.isFinite, number > 0 else { throw AgentFailure("Invalid location interval, distance or speed.") }
                    args.append("--\(key)=\(number)")
                }
            }
            args += points
        case "io.enumerate": args = ["io", id, "enumerate"]
        case "io.screen.power": args = ["io", id, "screenConfig", "power", try p.choice("value", ["on", "off"])]
        case "io.screen.geometry":
            let geometry = try screenGeometry(p)
            args = ["io", id, "screenConfig", "geometry", "\(geometry.width)x\(geometry.height)" + (geometry.scale.map { "@\($0)" } ?? "")]
        case "privacy.grant", "privacy.revoke", "privacy.reset":
            let action = String(operation.split(separator: ".")[1])
            let service = try p.choice("service", ["all", "calendar", "contacts-limited", "contacts", "location", "location-always", "photos-add", "photos", "media-library", "microphone", "motion", "reminders", "siri"])
            args = ["privacy", id, action, service]
            if p["bundleID"] != nil { args.append(try p.value("bundleID")) }
        case "status_bar.clear": args = ["status_bar", id, "clear"]
        case "status_bar.override":
            guard !p.isEmpty else { throw AgentFailure("At least one status bar override is required.") }
            args = ["status_bar", id, "override"]
            for key in p.values.keys.sorted() { args += ["--" + key, try p.value(key)] }
        case let op where op.hasPrefix("ui."):
            let parts = op.split(separator: ".").map(String.init)
            args = ["ui", id, parts[1]]
            if parts[2] == "set" {
                let choices = parts[1] == "appearance" ? ["light", "dark"] : parts[1] == "increase_contrast" ? ["enabled", "disabled"] : contentSizes
                args.append(try p.choice("value", choices))
            }
        case "keychain.reset": args = ["keychain", id, "reset"]
        case "keychain.add-root-cert", "keychain.add-cert": args = ["keychain", id, String(operation.split(separator: ".")[1]), try p.path("path")]
        case "logverbose": args = ["logverbose", id, try p.choice("value", ["enable", "disable"])]
        default: throw AgentFailure("Unclassified operation.")
        }
        var commands = [AgentCommand(arguments: ["simctl"] + args, standardInput: stdin)]
        if operation == "boot" || operation == "reboot" {
            commands.append(.init(arguments: ["simctl", "bootstatus", id, "-b"]))
        }
        return commands
    }

    private static func screenGeometry(_ p: Parameters) throws -> (width: Int, height: Int, scale: Double?) {
        guard let width = Int(p["width", default: ""]), let height = Int(p["height", default: ""]),
              width > 0, height > 0, width <= 16_384, height <= 16_384 else { throw AgentFailure("Invalid screen dimensions.") }
        let scale = try p["scale"].map { raw -> Double in
            guard let number = Double(raw), number.isFinite, number > 0, number <= 8 else { throw AgentFailure("Invalid screen scale.") }
            return number
        }
        return (width, height, scale)
    }

    private static let androidPermissions: [String: [String]] = [
        "calendar": ["READ_CALENDAR", "WRITE_CALENDAR"], "camera": ["CAMERA"],
        "contacts": ["READ_CONTACTS", "WRITE_CONTACTS"], "contacts-limited": ["READ_CONTACTS"],
        "location": ["ACCESS_FINE_LOCATION", "ACCESS_COARSE_LOCATION"],
        "location-always": ["ACCESS_FINE_LOCATION", "ACCESS_COARSE_LOCATION", "ACCESS_BACKGROUND_LOCATION"],
        "media-library": ["READ_MEDIA_AUDIO"], "microphone": ["RECORD_AUDIO"], "motion": ["ACTIVITY_RECOGNITION"],
        "notifications": ["POST_NOTIFICATIONS"], "photos": ["READ_MEDIA_IMAGES", "READ_MEDIA_VIDEO"]
    ]

    private static let androidFontScales: [String: String] = [
        "extra-small": "0.8", "small": "0.85", "medium": "0.9", "large": "1.0", "extra-large": "1.15",
        "extra-extra-large": "1.3", "extra-extra-extra-large": "1.5", "accessibility-medium": "1.6",
        "accessibility-large": "1.7", "accessibility-extra-large": "1.8", "accessibility-extra-extra-large": "1.9",
        "accessibility-extra-extra-extra-large": "2.0"
    ]

    private static func androidCommands(_ operation: String, device: AgentDevice, toolchain t: AndroidToolchain,
                                        p: Parameters, port: () throws -> Int) throws -> [AgentCommand] {
        guard let info = device.android, AndroidAVD.isValidID(info.avdID) else { throw AgentFailure("Unknown Android emulator.") }
        func running() throws -> String {
            guard let serial = info.serial else { throw AgentFailure("The Android emulator \(device.name) is not running.") }
            return serial
        }
        func package() throws -> String {
            let value = try p.value("bundleID")
            guard AndroidShell.isPackageName(value) else { throw AgentFailure("Invalid Android package name.") }
            return value
        }
        func shell(_ commands: [[String]]) throws -> [AgentCommand] { [AndroidCommands.shell(t, try running(), commands)] }
        func adb(_ arguments: [String]) throws -> [AgentCommand] { [AndroidCommands.adb(t, try running(), arguments)] }
        switch operation {
        case "boot":
            if let serial = info.serial { return [AndroidCommands.waitForBoot(t, serial: serial)] }
            return AndroidCommands.boot(t, avd: info.avdID, port: try port())
        case "shutdown": return AndroidCommands.shutdown(t, serial: try running())
        case "reboot": return AndroidCommands.reboot(t, serial: try running())
        case "erase":
            guard info.serial == nil else { throw AgentFailure("Shut down \(device.name) before erasing it.") }
            return try AndroidCommands.erase(t, avdPath: info.avdPath)
        case "delete": return try AndroidCommands.delete(t, avdID: info.avdID, avdPath: info.avdPath, serial: info.serial)
        case "listapps": return try shell([["pm", "list", "packages"]])
        case "appinfo": return try shell([["dumpsys", "package", try package()]])
        case "install":
            let path = try p.path("path")
            guard path.lowercased().hasSuffix(".apk") else { throw AgentFailure("Android emulators install .apk files.") }
            return try adb(["install", "-r", path])
        case "uninstall": return try adb(["uninstall", try package()])
        case "launch": return try shell([["monkey", "-p", try package(), "-c", "android.intent.category.LAUNCHER", "1"]])
        case "terminate": return try shell([["am", "force-stop", try package()]])
        case "clear_app_data": return try shell([["pm", "clear", try package()]])
        case "openurl":
            let url = try p.value("url")
            guard URL(string: url)?.scheme != nil, !url.contains("\n") else { throw AgentFailure("An absolute URL is required.") }
            return try shell([["am", "start", "-W", "-a", "android.intent.action.VIEW", "-d", url]])
        case "addmedia": return try AndroidCommands.push(t, serial: try running(), file: try p.path("path"), photo: true)
        case "screenshot": return AndroidCommands.capture(t, serial: try running(), path: try p.path("path"), video: nil)
        case "recordVideo":
            let seconds = try p["seconds"].map { _ in try p.number("seconds", in: 1...180) } ?? 30
            return AndroidCommands.capture(t, serial: try running(), path: try p.path("path"), video: seconds)
        case "location.set":
            let point = try p.coordinate()
            return try adb(["emu", "geo", "fix", String(point.longitude), String(point.latitude)])
        case "io.screen.power":
            return try shell([["input", "keyevent", try p.choice("value", ["on", "off"]) == "on" ? "KEYCODE_WAKEUP" : "KEYCODE_SLEEP"]])
        case "io.screen.geometry":
            let geometry = try screenGeometry(p)
            var commands = [["wm", "size", "\(geometry.width)x\(geometry.height)"]]
            if let scale = geometry.scale { commands.append(["wm", "density", String(Int((scale * 160).rounded()))]) }
            return try shell(commands)
        case "privacy.grant", "privacy.revoke", "privacy.reset":
            let services = ["all"] + androidPermissions.keys.sorted()
            let service = try p.choice("service", services)
            let permissions = (service == "all" ? Array(Set(androidPermissions.values.joined())).sorted() : androidPermissions[service]!)
                .map { "android.permission." + $0 }
            if operation == "privacy.reset" {
                guard p["bundleID"] != nil else { return try shell([["pm", "reset-permissions"]]) }
                let package = try package()
                return try shell(permissions.map { ["pm", "revoke", package, $0] })
            }
            let package = try package()
            return try shell(permissions.map { ["pm", operation == "privacy.grant" ? "grant" : "revoke", package, $0] })
        case "status_bar.override": return try shell(try AndroidStatusBar.commands(parameters: p.values))
        case "status_bar.clear": return try shell(AndroidStatusBar.clear)
        case "ui.appearance.get": return try shell([["cmd", "uimode", "night"]])
        case "ui.appearance.set": return try shell([["cmd", "uimode", "night", try p.choice("value", ["light", "dark"]) == "dark" ? "yes" : "no"]])
        case "ui.increase_contrast.get": return try shell([["settings", "get", "secure", "high_text_contrast_enabled"]])
        case "ui.increase_contrast.set":
            return try shell([["settings", "put", "secure", "high_text_contrast_enabled", try p.choice("value", ["enabled", "disabled"]) == "enabled" ? "1" : "0"]])
        case "ui.content_size.get": return try shell([["settings", "get", "system", "font_scale"]])
        case "ui.content_size.set": return try shell([["settings", "put", "system", "font_scale", androidFontScales[try p.choice("value", contentSizes)]!]])
        case "getprop":
            guard let property = p["property"] else { return try shell([["getprop"]]) }
            guard property.wholeMatch(of: /[A-Za-z0-9._-]{1,128}/) != nil else { throw AgentFailure("Invalid property.") }
            return try shell([["getprop", property]])
        case "logcat":
            let lines = try p["lines"].map { _ in try p.number("lines", in: 1...5_000) } ?? 500
            return try adb(["logcat", "-d", "-t", String(lines)])
        case "test":
            let project = try p.path("projectPath")
            guard !["xcodeproj", "xcworkspace"].contains(URL(fileURLWithPath: project).pathExtension) else {
                throw AgentFailure("Android tests require a Gradle project folder.")
            }
            let task = try p["task"].map { _ in try p.value("task") } ?? "connectedDebugAndroidTest"
            guard task.wholeMatch(of: /[A-Za-z0-9_:]+/) != nil else { throw AgentFailure("Invalid Gradle task.") }
            var args = [task, "--console=plain"]
            let pattern = /[A-Za-z0-9_.$#]+/
            let only = try p.testFilters("onlyTesting", pattern: pattern), skip = try p.testFilters("skipTesting", pattern: pattern)
            if !only.isEmpty { args.append("-Pandroid.testInstrumentationRunnerArguments.class=" + only.joined(separator: ",")) }
            if !skip.isEmpty { args.append("-Pandroid.testInstrumentationRunnerArguments.notClass=" + skip.joined(separator: ",")) }
            var environment = t.environment
            environment["ANDROID_SERIAL"] = try running()
            let root = (project as NSString).standardizingPath
            return [.init(executable: root + "/gradlew", arguments: args, environment: environment, workingDirectory: root)]
        default: throw AgentFailure("\(operation) is not available for Android emulators.")
        }
    }
}
