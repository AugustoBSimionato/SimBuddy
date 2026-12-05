import Foundation
import Testing
@testable import AgentCore

private let toolchain = AndroidToolchain(sdkPath: "/sdk", avdHome: "/home/.android/avd")
private let pixel = "android:Pixel_9_API_37"
private let tablet = "android:Tablet_API_36"
private let iPhone = "11111111-1111-1111-1111-111111111111"
private let androidInventory = AgentInventory(devices: [
    .init(id: iPhone, name: "iPhone", state: "Booted", runtime: "com.apple.CoreSimulator.SimRuntime.iOS-26-0"),
    .init(id: pixel, name: "Pixel 9", state: "Booted", runtime: "android-37.0", platform: .android,
          android: .init(avdID: "Pixel_9_API_37", avdPath: "/home/.android/avd/Pixel_9.avd", apiLevel: "37.0", serial: "emulator-5554")),
    .init(id: tablet, name: "Tablet", state: "Shutdown", runtime: "android-36", platform: .android,
          android: .init(avdID: "Tablet_API_36", avdPath: "/home/.android/avd/Tablet.avd", apiLevel: "36"))
], android: toolchain)

private func plan(_ operation: String, _ devices: [String], _ parameters: [String: String] = [:],
                  inventory: AgentInventory = androidInventory) throws -> AgentExecutionPlan {
    try OperationCatalog.plan(.init(operation: operation, devices: devices, parameters: parameters), inventory: inventory, resultBundlePath: "/tmp/r.xcresult")
}

@Test func parsesAVDDefinitionsAndDevices() {
    let ini = "avd.ini.encoding=UTF-8\npath=/home/.android/avd/Medium_Phone.avd\npath.rel=avd/Medium_Phone.avd\ntarget=android-37.0\n"
    let config = "AvdId=Medium_Phone_API_37.0\navd.ini.displayname=Medium Phone API 37.0\nhw.device.name=medium_phone\n"
    let avd = AndroidAVD.parse(id: "Medium_Phone_API_37.0", ini: ini, config: config, avdHome: "/home/.android/avd")
    #expect(avd == AndroidAVD(id: "Medium_Phone_API_37.0", name: "Medium Phone API 37.0", path: "/home/.android/avd/Medium_Phone.avd",
                              apiLevel: "37.0", deviceName: "medium_phone"))
    #expect(AndroidAVD.parse(id: "-rf", ini: ini, config: nil, avdHome: "/x") == nil)
    #expect(AndroidAVD.parse(id: "a b", ini: ini, config: nil, avdHome: "/x") == nil)
    #expect(AndroidInventory.versionName(apiLevel: "37.0") == "17")

    let output = "List of devices attached\nemulator-5554\tdevice\nemulator-5556\toffline\nR58M123ABC\tdevice\n\n"
    let devices = AndroidInventory.parseDevices(output)
    #expect(devices.map(\.serial) == ["emulator-5554", "emulator-5556"])
    #expect(devices.map(\.state) == ["device", "offline"])
    #expect(AndroidInventory.avdID(fromDeviceID: pixel) == "Pixel_9_API_37")
    #expect(AndroidInventory.avdID(fromDeviceID: "android:../x") == nil)
}

@Test func locatesSDKInOrderOfPreference() {
    let executables: Set<String> = ["/custom/platform-tools/adb", "/custom/emulator/emulator",
                                    "/Users/me/Library/Android/sdk/platform-tools/adb", "/Users/me/Library/Android/sdk/emulator/emulator"]
    let found = AndroidToolchain.locate(override: nil, environment: ["ANDROID_HOME": "/custom"], home: "/Users/me",
                                        isExecutable: executables.contains, isDirectory: { _ in false })
    #expect(found?.sdkPath == "/custom")
    #expect(found?.avdHome == "/Users/me/.android/avd")
    let fallback = AndroidToolchain.locate(override: "/missing", environment: [:], home: "/Users/me",
                                           isExecutable: executables.contains, isDirectory: { _ in false })
    #expect(fallback?.sdkPath == "/Users/me/Library/Android/sdk")
    #expect(AndroidToolchain.locate(environment: [:], home: "/nowhere", isExecutable: { _ in false }) == nil)
}

@Test func loadsRunningEmulatorsThroughAdb() async {
    let avds = [AndroidAVD(id: "Pixel_9_API_37", name: "Pixel 9", path: "/a/Pixel.avd", apiLevel: "37.0"),
                AndroidAVD(id: "Tablet_API_36", name: "Tablet", path: "/a/Tablet.avd", apiLevel: "36")]
    let devices = await AndroidInventory.load(toolchain: toolchain, cache: AndroidSerialCache(), avds: avds) { command in
        switch command.arguments {
        case ["devices"]: return .init(exitCode: 0, output: "List of devices attached\nemulator-5560\tdevice\n")
        case ["-s", "emulator-5560", "emu", "avd", "name"]: return .init(exitCode: 0, output: "Pixel_9_API_37\r\nOK\r\n")
        case ["-s", "emulator-5560", "shell", "getprop", "sys.boot_completed"]: return .init(exitCode: 0, output: "1\n")
        default: return .init(exitCode: 1)
        }
    }
    #expect(devices?.map(\.id) == [pixel, tablet])
    #expect(devices?.map(\.state) == ["Booted", "Shutdown"])
    #expect(devices?[0].android?.port == 5560)
    #expect(devices?[1].android?.serial == nil)

    let cache = AndroidSerialCache()
    cache.store("Pixel_9_API_37", for: "emulator-5560")
    let stale = await AndroidInventory.load(toolchain: toolchain, cache: cache, avds: avds) { command in
        command.arguments == ["devices"] ? .init(exitCode: 0, output: "emulator-5560\toffline\n") : .init(exitCode: 1)
    }
    #expect(stale?.map(\.state) == ["Shutdown", "Shutdown"])
}

@Test func plansAndroidLifecycleWithReservedPorts() throws {
    var inventory = androidInventory
    inventory.reservedAndroidPorts = [5556]
    let boot = try plan("boot", [tablet], inventory: inventory)
    #expect(boot.androidPorts == [5558])
    #expect(boot.commands[0] == AgentCommand(executable: "/sdk/emulator/emulator", arguments: ["-avd", "Tablet_API_36", "-port", "5558"],
                                             environment: toolchain.environment, detached: true))
    #expect(boot.commands[1].arguments.prefix(3) == ["-s", "emulator-5558", "wait-for-device"])
    #expect(boot.category == .boot)
    #expect(boot.targetIDs == [tablet])

    let all = try plan("shutdown", ["booted"])
    #expect(all.deviceIDs == [iPhone, pixel])
    #expect(all.commands.map(\.executable).contains("/sdk/platform-tools/adb"))
    #expect(all.commands.contains { $0.arguments == ["simctl", "shutdown", iPhone] })

    let erase = try plan("erase", [tablet])
    #expect(erase.commands[0].executable == "/bin/rm")
    #expect(erase.commands[0].arguments.dropFirst(2).allSatisfy { $0.hasPrefix("/home/.android/avd/Tablet.avd/") })
    #expect(throws: AgentFailure.self) { try plan("erase", [pixel]) }

    let delete = try plan("delete", [pixel])
    #expect(delete.commands.last?.arguments == ["-rf", "--", "/home/.android/avd/Pixel_9.avd", "/home/.android/avd/Pixel_9_API_37.ini"])
    #expect(delete.category == .destructive)
}

@Test func refusesAVDFoldersOutsideTheAVDHome() {
    let escaped = AgentInventory(devices: [
        .init(id: tablet, name: "Tablet", state: "Shutdown", runtime: "android-36", platform: .android,
              android: .init(avdID: "Tablet_API_36", avdPath: "/Users/me/Documents", apiLevel: "36"))
    ], android: toolchain)
    #expect(throws: AgentFailure.self) { try plan("delete", [tablet], inventory: escaped) }
    #expect(throws: AgentFailure.self) { try plan("erase", [tablet], inventory: escaped) }
}

@Test func quotesEveryValueSentToTheDeviceShell() throws {
    let open = try plan("openurl", [pixel], ["url": "https://example.com/?q='; reboot; echo '"])
    let script = open.commands[0].arguments.last!
    #expect(script == "'am' 'start' '-W' '-a' 'android.intent.action.VIEW' '-d' 'https://example.com/?q='\\''; reboot; echo '\\'''")
    #expect(throws: AgentFailure.self) { try plan("launch", [pixel], ["bundleID": "com.app; reboot"]) }
    #expect(throws: AgentFailure.self) { try plan("getprop", [pixel], ["property": "a;b"]) }
    #expect(throws: AgentFailure.self) { try plan("install", [pixel], ["path": "/tmp/App.ipa"]) }
    let launch = try plan("launch", [pixel], ["bundleID": "com.example.app"])
    #expect(launch.commands[0].arguments == ["-s", "emulator-5554", "shell", "'monkey' '-p' 'com.example.app' '-c' 'android.intent.category.LAUNCHER' '1'"])
}

@Test func rejectsUnsupportedAndroidOperationsAndFiltersCollectiveTargets() throws {
    #expect(throws: AgentFailure.self) { try plan("pbcopy", [pixel], ["text": "x"]) }
    #expect(throws: AgentFailure.self) { try plan("listapps", [tablet]) }
    #expect(throws: AgentFailure.self) { try plan("getprop", [iPhone]) }
    #expect(throws: AgentFailure.self) { try plan("recordVideo", [iPhone], ["path": "/tmp/v.mp4", "seconds": "5"]) }
    #expect(throws: AgentFailure.self) { try plan("boot", ["android:Missing"]) }
    let clipboard = try plan("pbpaste", ["all"])
    #expect(clipboard.deviceIDs == [iPhone])
    let props = try plan("getprop", ["booted"])
    #expect(props.deviceIDs == [pixel])
    #expect(throws: AgentFailure.self) { try plan("boot", [tablet], inventory: AgentInventory(devices: androidInventory.devices)) }
}

@Test func mapsStatusBarOverridesToDemoMode() throws {
    let commands = try AndroidStatusBar.commands(parameters: ["time": "9:41", "batteryLevel": "100", "batteryState": "charging",
                                                              "wifiBars": "2", "cellularBars": "4", "dataNetwork": "5g"])
    #expect(commands.first == ["settings", "put", "global", "sysui_demo_allowed", "1"])
    #expect(commands.contains(["am", "broadcast", "-a", "com.android.systemui.demo", "-e", "command", "clock", "-e", "hhmm", "0941"]))
    #expect(commands.contains(["am", "broadcast", "-a", "com.android.systemui.demo", "-e", "command", "battery", "-e", "level", "100", "-e", "plugged", "true"]))
    #expect(commands.contains { $0.contains("wifi") && $0.last == "3" })
    #expect(commands.contains { $0.contains("datatype") && $0.last == "5g" })
    #expect(throws: AgentFailure.self) { try AndroidStatusBar.commands(parameters: ["time": "Tuesday"]) }
    #expect(throws: AgentFailure.self) { try AndroidStatusBar.commands(parameters: ["operatorName": "Carrier"]) }
    let override = try plan("status_bar.override", [pixel], ["time": "09:41"])
    #expect(override.commands[0].arguments.last!.contains("'hhmm' '0941'"))
}

@Test func plansAndroidCapturesAndGradleTests() throws {
    let video = try plan("recordVideo", [pixel], ["path": "/tmp/v.mp4", "seconds": "12"])
    #expect(video.commands.count == 3)
    #expect(video.commands[0].arguments.last!.hasPrefix("'screenrecord' '--time-limit' '12' "))
    #expect(video.commands[1].arguments[2...3].first == "pull")
    #expect(throws: AgentFailure.self) { try plan("recordVideo", [pixel], ["path": "/tmp/v.mp4", "seconds": "999"]) }

    let test = try plan("test", [pixel], ["projectPath": "/work/App", "onlyTesting": "com.app.LoginTest,com.app.CartTest#add"])
    #expect(test.commands[0].executable == "/work/App/gradlew")
    #expect(test.commands[0].workingDirectory == "/work/App")
    #expect(test.commands[0].environment["ANDROID_SERIAL"] == "emulator-5554")
    #expect(test.commands[0].arguments == ["connectedDebugAndroidTest", "--console=plain",
                                           "-Pandroid.testInstrumentationRunnerArguments.class=com.app.LoginTest,com.app.CartTest#add"])
    #expect(test.resultBundlePath == nil)
    #expect(throws: AgentFailure.self) { try plan("test", [pixel], ["projectPath": "/work/App.xcodeproj"]) }
    #expect(throws: AgentFailure.self) { try plan("test", [pixel], ["projectPath": "/work/App", "task": "clean;rm"]) }
    #expect(throws: AgentFailure.self) { try plan("test", [tablet], ["projectPath": "/work/App"]) }
}

@Test func managesSharedFilesOnlyInsideSimBuddyFolders() throws {
    let listed = AndroidCommands.parseShared("1733400000|/sdcard/Pictures/SimBuddy/a b.png\n1733400001|/sdcard/DCIM/x.png\ngarbage\n")
    #expect(listed.map(\.path) == ["/sdcard/Pictures/SimBuddy/a b.png"])
    #expect(throws: AgentFailure.self) { try AndroidCommands.removeShared(toolchain, serial: "emulator-5554", paths: ["/sdcard/Pictures/SimBuddy/../../DCIM"]) }
    let push = try AndroidCommands.push(toolchain, serial: "emulator-5554", file: "/tmp/Report Q1.pdf", photo: false)
    #expect(push[1].arguments == ["-s", "emulator-5554", "push", "/tmp/Report Q1.pdf", "/sdcard/Download/SimBuddy/Report Q1.pdf"])
    #expect(push[2].arguments.last!.contains("file:///sdcard/Download/SimBuddy/Report%20Q1.pdf"))
}

@Test func timesOutAndRunsInWorkingDirectory() async {
    let slow = await ManagedProcess().run(.init(executable: "/bin/sleep", arguments: ["5"], timeout: 0.2))
    #expect(slow.exitCode == 124)
    #expect(!slow.cancelled)
    let directory = await ManagedProcess().run(.init(executable: "/bin/pwd", arguments: [], environment: ["SIMBUDDY_TEST": "1"], workingDirectory: "/private/tmp"))
    #expect(directory.output.trimmingCharacters(in: .whitespacesAndNewlines) == "/private/tmp")
    let environment = await ManagedProcess().run(.init(executable: "/usr/bin/printenv", arguments: ["SIMBUDDY_TEST"], environment: ["SIMBUDDY_TEST": "yes"]))
    #expect(environment.output == "yes\n")
}

@Test func detachedProcessesOutliveTheirRunner() async throws {
    let marker = "/private/tmp/simbuddy-detached-\(UUID().uuidString)"
    defer { try? FileManager.default.removeItem(atPath: marker) }
    let result = await ManagedProcess().run(.init(executable: "/bin/sh", arguments: ["-c", "sleep 0.3; touch \(marker)"], detached: true))
    #expect(result.succeeded)
    #expect(!FileManager.default.fileExists(atPath: marker))
    try await Task.sleep(for: .milliseconds(800))
    #expect(FileManager.default.fileExists(atPath: marker))
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["SIMBUDDY_ANDROID_SMOKE_TESTS"] == "1"))
func androidSmokeTestAgainstRunningEmulator() async throws {
    let toolchain = try #require(AndroidToolchain.locate())
    let devices = try #require(await AndroidInventory.load(toolchain: toolchain, cache: AndroidSerialCache()) { await ManagedProcess().run($0) })
    let booted = try #require(devices.first { $0.state == "Booted" }, "Boot an AVD before running the Android smoke test.")
    let inventory = AgentInventory(devices: devices, android: toolchain)
    func run(_ operation: String, _ parameters: [String: String] = [:]) async throws -> [AgentProcessResult] {
        var results: [AgentProcessResult] = []
        for command in try OperationCatalog.plan(.init(operation: operation, devices: [booted.id], parameters: parameters), inventory: inventory).commands {
            let result = await ManagedProcess(outputLimit: 1_048_576).run(command)
            results.append(result)
            #expect(result.succeeded, "\(operation): \(result.errorOutput)")
        }
        return results
    }
    #expect(try await run("getprop", ["property": "sys.boot_completed"]).last?.output.contains("1") == true)
    #expect(try await run("ui.appearance.get").last?.output.contains("Night mode") == true)
    #expect(try await run("listapps").last?.output.contains("package:") == true)
    let screenshot = "/private/tmp/simbuddy-android-\(UUID().uuidString).png"
    defer { try? FileManager.default.removeItem(atPath: screenshot) }
    _ = try await run("status_bar.override", ["time": "9:41", "batteryLevel": "100", "batteryState": "discharging", "wifiBars": "3"])
    _ = try await run("screenshot", ["path": screenshot])
    _ = try await run("status_bar.clear")
    let png = try Data(contentsOf: URL(fileURLWithPath: screenshot))
    #expect(png.starts(with: [0x89, 0x50, 0x4E, 0x47]))
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["SIMBUDDY_ANDROID_LIFECYCLE_TESTS"] == "1"), .timeLimit(.minutes(10)))
func androidLifecycleSmokeTest() async throws {
    let toolchain = try #require(AndroidToolchain.locate())
    let cache = AndroidSerialCache()
    func inventory() async throws -> AgentInventory {
        let devices = try #require(await AndroidInventory.load(toolchain: toolchain, cache: cache) { await ManagedProcess().run($0) })
        return AgentInventory(devices: devices, android: toolchain)
    }
    func state(_ id: String) async throws -> String { try await inventory().devices.first { $0.id == id }?.state ?? "missing" }
    func run(_ operation: String, _ id: String) async throws {
        let plan = try OperationCatalog.plan(.init(operation: operation, devices: [id]), inventory: try await inventory())
        for command in plan.commands {
            let result = await ManagedProcess().run(command)
            try #require(result.succeeded, "\(operation): \(result.exitCode) \(result.errorOutput)")
        }
    }
    let devices = try await inventory().devices
    let target = try #require(devices.first { $0.state == "Booted" } ?? devices.first, "Create an AVD before running the lifecycle test.")
    let wasBooted = target.state == "Booted"
    if wasBooted {
        try await run("shutdown", target.id)
        #expect(try await state(target.id) == "Shutdown")
    }
    try await run("boot", target.id)
    #expect(try await state(target.id) == "Booted")
    try await run("reboot", target.id)
    #expect(try await state(target.id) == "Booted")
    if !wasBooted {
        try await run("shutdown", target.id)
        #expect(try await state(target.id) == "Shutdown")
    }
}
