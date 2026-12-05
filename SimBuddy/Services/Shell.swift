//
//  Shell.swift
//  SimBuddy
//
//  Created by Augusto Simionato on 16/08/25.
//

import AgentCore
import Foundation

nonisolated enum Shell {
    struct Result: Sendable {
        var exitCode: Int32
        var standardOutput: Data
        var standardError: String

        var succeeded: Bool { exitCode == 0 }

        var output: String {
            [String(decoding: standardOutput, as: UTF8.self), standardError]
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
                .joined(separator: "\n")
        }

        static let success = Result(exitCode: 0, standardOutput: Data(), standardError: "")
    }

    static func run(_ executable: String, _ arguments: [String], environment: [String: String] = [:]) async -> Result {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(returning: runSynchronously(executable, arguments, environment: environment))
            }
        }
    }

    static func simctl(_ arguments: [String]) async -> Result {
        await run("/usr/bin/xcrun", ["simctl"] + arguments)
    }

    private static func runSynchronously(_ executable: String, _ arguments: [String], environment: [String: String]) -> Result {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        if !environment.isEmpty {
            process.environment = ProcessInfo.processInfo.environment.merging(environment) { _, new in new }
        }

        let standardOutput = Pipe()
        let standardError = Pipe()
        process.standardOutput = standardOutput
        process.standardError = standardError

        do {
            try process.run()
        } catch {
            return Result(exitCode: -1, standardOutput: Data(), standardError: error.localizedDescription)
        }

        // Drain the pipes before waiting, otherwise a full pipe buffer deadlocks the child.
        let errorReader = ErrorReader()
        let drained = DispatchGroup()
        drained.enter()
        DispatchQueue.global().async {
            errorReader.data = standardError.fileHandleForReading.readDataToEndOfFile()
            drained.leave()
        }
        let outputData = standardOutput.fileHandleForReading.readDataToEndOfFile()
        drained.wait()
        let errorData = errorReader.data
        process.waitUntilExit()

        return Result(
            exitCode: process.terminationStatus,
            standardOutput: outputData,
            standardError: String(decoding: errorData, as: UTF8.self)
        )
    }

    private final class ErrorReader: @unchecked Sendable {
        var data = Data()
    }
}

// MARK: - simctl

nonisolated extension Shell {
    static func listSimulators() async -> Result {
        await simctl(["list", "--json"])
    }

    static func boot(udid: String) async -> Result {
        let boot = await simctl(["boot", udid])
        let alreadyBooted = boot.output.localizedCaseInsensitiveContains("current state: Booted")
        guard boot.succeeded || alreadyBooted else { return boot }

        _ = await simctl(["bootstatus", udid, "-b"])
        _ = await run("/usr/bin/open", ["-a", "Simulator", "--args", "-CurrentDeviceUDID", udid])
        return .success
    }

    static func shutdown(udid: String) async -> Result {
        await simctl(["shutdown", udid])
    }

    static func delete(udid: String) async -> Result {
        await simctl(["delete", udid])
    }

    static func diskUsage(at url: URL) async -> Int64? {
        let result = await run("/usr/bin/du", ["-sk", url.path(percentEncoded: false)])
        guard result.succeeded,
              let kilobytes = result.output.split(whereSeparator: { $0 == "\t" || $0 == " " }).first.flatMap({ Int64($0) })
        else { return nil }
        return kilobytes * 1_024
    }

    static func installedApps(udid: String, dataURL: URL?) async -> [SimulatorMetrics.App] {
        let result = await simctl(["listapps", udid])
        let simctlApps: [SimulatorMetrics.App]
        if result.succeeded,
           let object = try? PropertyListSerialization.propertyList(from: result.standardOutput, format: nil) as? [String: Any] {
            simctlApps = object.compactMap { bundleIdentifier, value in
                guard let app = value as? [String: Any] else { return nil }
                let name = (app["CFBundleDisplayName"] as? String)
                    ?? (app["CFBundleName"] as? String)
                    ?? bundleIdentifier
                let identifier = (app["CFBundleIdentifier"] as? String) ?? bundleIdentifier
                return SimulatorMetrics.App(bundleIdentifier: identifier, name: name)
            }
        } else {
            simctlApps = []
        }
        let bundleApps = dataURL.map(SimulatorFiles.installedApps(in:)) ?? []
        return Dictionary(simctlApps.map { ($0.bundleIdentifier, $0) } + bundleApps.map { ($0.bundleIdentifier, $0) }, uniquingKeysWith: { _, bundleApp in bundleApp })
            .values
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    static func addMedia(_ url: URL, to udid: String) async -> Result {
        await simctl(["addmedia", udid, url.path(percentEncoded: false)])
    }

    enum StatusBarTarget: Sendable {
        case allBooted
        case simulators([String])
    }

    static func overrideStatusBar(_ target: StatusBarTarget, arguments: [String]) async -> Result {
        await forEach(target) { await simctl(["status_bar", $0, "override"] + arguments) }
    }

    static func clearStatusBar(_ target: StatusBarTarget) async -> Result {
        await forEach(target) { await simctl(["status_bar", $0, "clear"]) }
    }

    private static func forEach(_ target: StatusBarTarget, _ body: (String) async -> Result) async -> Result {
        switch target {
        case .allBooted:
            return await body("booted")
        case .simulators(let udids):
            for udid in udids {
                let result = await body(udid)
                if !result.succeeded { return result }
            }
            return .success
        }
    }
}

protocol SimulatorClient: Sendable {
    func listSimulators() async -> Shell.Result
    func boot(udid: String) async -> Shell.Result
    func shutdown(udid: String) async -> Shell.Result
    func delete(udid: String) async -> Shell.Result
    func diskUsage(at url: URL) async -> Int64?
    func installedApps(udid: String, dataURL: URL?) async -> [SimulatorMetrics.App]
    func addMedia(_ url: URL, to udid: String) async -> Shell.Result
    func overrideStatusBar(_ target: Shell.StatusBarTarget, arguments: [String]) async -> Shell.Result
    func clearStatusBar(_ target: Shell.StatusBarTarget) async -> Shell.Result
}

nonisolated struct SimctlClient: SimulatorClient {
    func listSimulators() async -> Shell.Result { await Shell.listSimulators() }
    func boot(udid: String) async -> Shell.Result { await Shell.boot(udid: udid) }
    func shutdown(udid: String) async -> Shell.Result { await Shell.shutdown(udid: udid) }
    func delete(udid: String) async -> Shell.Result { await Shell.delete(udid: udid) }
    func diskUsage(at url: URL) async -> Int64? { await Shell.diskUsage(at: url) }
    func installedApps(udid: String, dataURL: URL?) async -> [SimulatorMetrics.App] {
        await Shell.installedApps(udid: udid, dataURL: dataURL)
    }
    func addMedia(_ url: URL, to udid: String) async -> Shell.Result { await Shell.addMedia(url, to: udid) }
    func overrideStatusBar(_ target: Shell.StatusBarTarget, arguments: [String]) async -> Shell.Result {
        await Shell.overrideStatusBar(target, arguments: arguments)
    }
    func clearStatusBar(_ target: Shell.StatusBarTarget) async -> Shell.Result {
        await Shell.clearStatusBar(target)
    }
}

// MARK: - Android

protocol AndroidEmulatorClient: Sendable {
    func toolchain(override: String?) -> AndroidToolchain?
    func devices(_ toolchain: AndroidToolchain) async -> [AgentDevice]?
    func run(_ commands: [AgentCommand]) async -> Shell.Result
}

nonisolated struct AdbClient: AndroidEmulatorClient {
    private let cache = AndroidSerialCache()

    func toolchain(override: String?) -> AndroidToolchain? {
        AndroidToolchain.locate(override: override)
    }

    func devices(_ toolchain: AndroidToolchain) async -> [AgentDevice]? {
        await AndroidInventory.load(toolchain: toolchain, cache: cache) { command in
            guard command.arguments == ["devices"] else { return await ManagedProcess().run(command) }
            let result = await Shell.run(command.executable, command.arguments, environment: command.environment)
            return AgentProcessResult(exitCode: result.exitCode, output: String(decoding: result.standardOutput, as: UTF8.self),
                                      errorOutput: result.standardError)
        }
    }

    func run(_ commands: [AgentCommand]) async -> Shell.Result {
        var output = Data()
        for command in commands {
            let result = await ManagedProcess(outputLimit: 1_048_576).run(command)
            output.append(Data(result.output.utf8))
            guard result.succeeded else {
                return Shell.Result(exitCode: result.exitCode == 0 ? -1 : result.exitCode, standardOutput: output, standardError: result.errorOutput)
            }
        }
        return Shell.Result(exitCode: 0, standardOutput: output, standardError: "")
    }
}

nonisolated extension AndroidEmulatorClient {
    func boot(_ simulator: Simulator, toolchain: AndroidToolchain, port: Int) async -> Shell.Result {
        guard let avd = simulator.android?.avdID else { return .failure("AVD") }
        return await run(AndroidCommands.boot(toolchain, avd: avd, port: port))
    }

    func shutdown(_ simulator: Simulator, toolchain: AndroidToolchain) async -> Shell.Result {
        guard let serial = simulator.android?.serial else { return .success }
        return await run(AndroidCommands.shutdown(toolchain, serial: serial))
    }

    func delete(_ simulator: Simulator, toolchain: AndroidToolchain) async -> Shell.Result {
        guard let android = simulator.android else { return .failure("AVD") }
        do {
            return await run(try AndroidCommands.delete(toolchain, avdID: android.avdID, avdPath: android.avdPath, serial: android.serial))
        } catch {
            return .failure(error.localizedDescription)
        }
    }

    func installedApps(_ simulator: Simulator, toolchain: AndroidToolchain) async -> [SimulatorMetrics.App] {
        guard let serial = simulator.android?.serial else { return [] }
        let result = await run([AndroidCommands.shell(toolchain, serial, [["pm", "list", "packages", "-3"]])])
        guard result.succeeded else { return [] }
        return String(decoding: result.standardOutput, as: UTF8.self)
            .split(whereSeparator: \.isNewline)
            .compactMap { line in line.hasPrefix("package:") ? String(line.dropFirst("package:".count)) : nil }
            .map { SimulatorMetrics.App(bundleIdentifier: $0, name: $0) }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    func statusBar(_ commands: [[String]], on simulators: [Simulator], toolchain: AndroidToolchain) async -> Shell.Result {
        for simulator in simulators {
            guard let serial = simulator.android?.serial else { continue }
            let result = await run([AndroidCommands.shell(toolchain, serial, commands)])
            if !result.succeeded { return result }
        }
        return .success
    }
}

nonisolated extension Shell.Result {
    static func failure(_ message: String) -> Self {
        Self(exitCode: -1, standardOutput: Data(), standardError: message)
    }
}
