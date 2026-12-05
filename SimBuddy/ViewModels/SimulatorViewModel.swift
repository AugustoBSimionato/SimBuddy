//
//  SimulatorStore.swift
//  SimBuddy
//
//  Created by Augusto Simionato on 16/08/25.
//

import Accessibility
import AgentCore
import AppKit
import Foundation
import Observation

@Observable
@MainActor
final class SimulatorViewModel {
    struct Failure: Identifiable {
        let id = UUID()
        let title: String
        let message: String
    }

    static let refreshesAutomaticallyKey = "refreshesAutomatically"
    static let showsAndroidEmulatorsKey = "showsAndroidEmulators"
    static let androidSDKPathKey = "androidSDKPath"

    private(set) var simulators: [Simulator] = []
    private(set) var hasLoaded = false
    private(set) var busySimulators: Set<Simulator.ID> = []
    private(set) var isUpdatingStatusBar = false
    private(set) var confirmation: String?
    private(set) var simulatorsReceivingFiles: Set<Simulator.ID> = []
    private(set) var sharedFilesRevision = 0
    private(set) var metrics: [Simulator.ID: SimulatorMetrics] = [:]
    private(set) var metricsLoading: Set<Simulator.ID> = []
    private(set) var androidToolchain: AndroidToolchain?

    var selection: Set<Simulator.ID> = []
    var overrides = StatusBarOverrides()
    var failure: Failure?
    var isImportingFiles = false
    var showsAgentMonitoring = false
    let agentMonitor: AgentMonitor

    @ObservationIgnored private var confirmationTask: Task<Void, Never>?
    @ObservationIgnored private var monitoringTask: Task<Void, Never>?
    @ObservationIgnored private var refreshTask: Task<Bool, Never>?
    @ObservationIgnored var openMainWindow: (() -> Void)?
    @ObservationIgnored private var androidDevices: [AgentDevice] = []
    private let simulatorClient: any SimulatorClient
    private let androidClient: any AndroidEmulatorClient

    init(simulatorClient: any SimulatorClient = SimctlClient(), androidClient: any AndroidEmulatorClient = AdbClient(),
         agentMonitor: AgentMonitor? = nil) {
        self.simulatorClient = simulatorClient
        self.androidClient = androidClient
        self.agentMonitor = agentMonitor ?? AgentMonitor()
        UserDefaults.standard.register(defaults: [Self.refreshesAutomaticallyKey: true, Self.showsAndroidEmulatorsKey: true])
    }

    var detectedAndroidSDKPath: String? { AndroidToolchain.locate()?.sdkPath }

    var bootedSimulators: [Simulator] { simulators.filter(\.isBooted) }

    var selectedBootedSimulators: [Simulator] { simulators(withIDs: selection).filter(\.isBooted) }

    var canUpdateStatusBar: Bool { !isUpdatingStatusBar && !selectedBootedSimulators.isEmpty }
    var canApplyOverrides: Bool { canUpdateStatusBar && !overrides.arguments.isEmpty }
    var selectionIncludesAndroid: Bool { simulators(withIDs: selection).contains(where: \.isAndroid) }
    var selectionIncludesApple: Bool { simulators(withIDs: selection).contains { !$0.isAndroid } }

    func simulators(withIDs ids: Set<Simulator.ID>) -> [Simulator] {
        simulators.filter { ids.contains($0.id) }
    }

    func canBoot(_ ids: Set<Simulator.ID>) -> Bool {
        simulators(withIDs: ids).contains { $0.state == .shutdown && !busySimulators.contains($0.id) }
    }

    func canShutdown(_ ids: Set<Simulator.ID>) -> Bool {
        simulators(withIDs: ids).contains { $0.isBooted && !busySimulators.contains($0.id) }
    }

    var selectedSimulator: Simulator? {
        selection.count == 1 ? simulators(withIDs: selection).first : nil
    }

    func canShare(with simulator: Simulator?) -> Bool {
        guard let simulator else { return false }
        return simulator.isBooted && simulator.supportsFileSharing && !simulatorsReceivingFiles.contains(simulator.id)
    }

    // MARK: - Refreshing

    @discardableResult
    func refresh() async -> Bool {
        if let refreshTask { return await refreshTask.value }
        let task = Task { await refreshSnapshot() }
        refreshTask = task
        let result = await task.value
        refreshTask = nil
        return result
    }

    private func refreshSnapshot() async -> Bool {
        let defaults = UserDefaults.standard
        let override = defaults.string(forKey: Self.androidSDKPathKey).flatMap { $0.isEmpty ? nil : $0 }
        let toolchain = defaults.bool(forKey: Self.showsAndroidEmulatorsKey) ? androidClient.toolchain(override: override) : nil
        let androidTask = Task { [androidClient] () -> [AgentDevice]? in
            guard let toolchain else { return [] }
            return await androidClient.devices(toolchain)
        }
        let result = await simulatorClient.listSimulators()
        let android = await androidTask.value ?? (toolchain == androidToolchain ? androidDevices : [])
        if !hasLoaded { hasLoaded = true }
        guard result.succeeded, let apple = try? SimulatorList.decode(result.standardOutput),
              let inventory = try? AgentInventory.decode(result.standardOutput) else { return false }
        androidDevices = android
        if toolchain != androidToolchain { androidToolchain = toolchain }
        agentMonitor.receiveSnapshot(inventory.merging(android: android, toolchain: toolchain))

        var simulators = SimulatorList.sorted(apple + android.map(SimulatorList.android(from:)))
        for index in simulators.indices where busySimulators.contains(simulators[index].id) {
            if let previous = self.simulators.first(where: { $0.id == simulators[index].id }),
               [.booting, .shuttingDown].contains(previous.state) {
                simulators[index].state = previous.state
            }
        }
        if simulators != self.simulators { self.simulators = simulators }
        let simulatorIDs = Set(simulators.map(\.id))
        metrics = metrics.filter { simulatorIDs.contains($0.key) }
        let validSelection = selection.intersection(simulators.map(\.id))
        if validSelection != selection { selection = validSelection }
        return true
    }

    func startMonitoring() {
        guard monitoringTask == nil else { return }
        agentMonitor.start(refresh: { [weak self] in await self?.refresh() ?? false }, openEvent: { [weak self] id in
            self?.showsAgentMonitoring = true
            self?.agentMonitor.openEvent(id)
            self?.openMainWindow?()
            NSApp.activate()
        })
        monitoringTask = Task { await monitor() }
    }

    func stopMonitoring() {
        monitoringTask?.cancel(); monitoringTask = nil
        agentMonitor.shutdown()
    }

    private func monitor() async {
        await refresh()
        while !Task.isCancelled {
            try? await Task.sleep(for: .seconds(3))
            if Task.isCancelled { break }
            agentMonitor.expireSessions()
            if agentMonitor.enabled || UserDefaults.standard.bool(forKey: Self.refreshesAutomaticallyKey) {
                await refresh()
            }
        }
    }

    // MARK: - Booting

    func boot(_ ids: Set<Simulator.ID>) async {
        let targets = simulators(withIDs: ids).filter { $0.state == .shutdown && !busySimulators.contains($0.id) }
        let used = Set(simulators.compactMap { $0.android?.port })
        var ports: [Simulator.ID: Int] = [:]
        for target in targets where target.isAndroid {
            ports[target.id] = AndroidPortReservations.shared.reserve(excluding: used)
        }
        defer { AndroidPortReservations.shared.release(Set(ports.values)) }
        let client = simulatorClient, androidClient = androidClient, toolchain = androidToolchain, reservedPorts = ports
        await perform(on: targets, transitionalState: .booting, failureTitle: {
            String(localized: "Não foi possível iniciar “\($0)”")
        }) { simulator in
            guard simulator.isAndroid else { return await client.boot(udid: simulator.udid) }
            guard let toolchain, let port = reservedPorts[simulator.id] else { return .failure(String(localized: "O Android SDK não foi encontrado.")) }
            return await androidClient.boot(simulator, toolchain: toolchain, port: port)
        }
    }

    func shutdown(_ ids: Set<Simulator.ID>) async {
        let targets = simulators(withIDs: ids).filter { $0.isBooted && !busySimulators.contains($0.id) }
        let client = simulatorClient, androidClient = androidClient, toolchain = androidToolchain
        await perform(on: targets, transitionalState: .shuttingDown, failureTitle: {
            String(localized: "Não foi possível encerrar “\($0)”")
        }) { simulator in
            guard simulator.isAndroid else { return await client.shutdown(udid: simulator.udid) }
            guard let toolchain else { return .failure(String(localized: "O Android SDK não foi encontrado.")) }
            return await androidClient.shutdown(simulator, toolchain: toolchain)
        }
    }

    func loadMetrics(for ids: Set<Simulator.ID>) async {
        guard ids.count == 1, let simulator = simulators(withIDs: ids).first,
              !metricsLoading.contains(simulator.id)
        else { return }

        metricsLoading.insert(simulator.id)
        defer { metricsLoading.remove(simulator.id) }

        let diskUsageTask = Task<Int64?, Never> { [dataURL = simulator.dataURL] in
            guard let dataURL else { return nil }
            return await simulatorClient.diskUsage(at: dataURL)
        }
        let apps: [SimulatorMetrics.App]
        if simulator.isAndroid {
            apps = if let toolchain = androidToolchain { await androidClient.installedApps(simulator, toolchain: toolchain) } else { [] }
        } else {
            apps = await simulatorClient.installedApps(udid: simulator.udid, dataURL: simulator.dataURL)
        }
        metrics[simulator.id] = await SimulatorMetrics(diskUsage: diskUsageTask.value, apps: apps)
    }

    func delete(_ ids: Set<Simulator.ID>) async {
        let targets = simulators(withIDs: ids).filter { !busySimulators.contains($0.id) }
        guard !targets.isEmpty else { return }
        let internalOperation = agentMonitor.beginInternalOperation(Set(targets.map(\.id)))
        defer { agentMonitor.endInternalOperation(internalOperation) }

        let targetIDs = Set(targets.map(\.id))
        busySimulators.formUnion(targetIDs)
        let client = simulatorClient, androidClient = androidClient, toolchain = androidToolchain
        let failures = await withTaskGroup(of: (Simulator, Shell.Result).self) { group in
            for simulator in targets {
                group.addTask {
                    if simulator.isAndroid {
                        guard let toolchain else { return (simulator, .failure(String(localized: "O Android SDK não foi encontrado."))) }
                        return (simulator, await androidClient.delete(simulator, toolchain: toolchain))
                    }
                    if simulator.isBooted {
                        let shutdown = await client.shutdown(udid: simulator.udid)
                        guard shutdown.succeeded else { return (simulator, shutdown) }
                    }
                    return (simulator, await client.delete(udid: simulator.udid))
                }
            }

            var failures: [(Simulator, Shell.Result)] = []
            for await (simulator, result) in group {
                busySimulators.remove(simulator.id)
                if !result.succeeded { failures.append((simulator, result)) }
            }
            return failures
        }

        await refresh()
        if let (simulator, result) = failures.first {
            failure = Failure(title: String(localized: "Não foi possível excluir “\(simulator.name)”"), message: result.output)
        }
    }

    private func perform(
        on targets: [Simulator],
        transitionalState: Simulator.State,
        failureTitle: (String) -> String,
        _ operation: @escaping @Sendable (Simulator) async -> Shell.Result
    ) async {
        guard !targets.isEmpty else { return }
        let internalOperation = agentMonitor.beginInternalOperation(Set(targets.map(\.id)))
        defer { agentMonitor.endInternalOperation(internalOperation) }
        let ids = Set(targets.map(\.id))
        busySimulators.formUnion(ids)
        for index in simulators.indices where ids.contains(simulators[index].id) {
            simulators[index].state = transitionalState
        }

        let failures = await withTaskGroup(of: (Simulator, Shell.Result).self) { group in
            for simulator in targets {
                group.addTask { (simulator, await operation(simulator)) }
            }
            var failures: [(Simulator, Shell.Result)] = []
            for await (simulator, result) in group {
                busySimulators.remove(simulator.id)
                if !result.succeeded { failures.append((simulator, result)) }
            }
            return failures
        }

        await refresh()
        if let (simulator, result) = failures.first {
            failure = Failure(title: failureTitle(simulator.name), message: result.output)
        }
    }

    // MARK: - Sharing

    func share(_ urls: [URL], with simulator: Simulator) async {
        guard !urls.isEmpty, canShare(with: simulator), let dataURL = simulator.dataURL else { return }
        simulatorsReceivingFiles.insert(simulator.id)
        defer {
            simulatorsReceivingFiles.remove(simulator.id)
            sharedFilesRevision += 1
        }

        var failures: [(name: String, message: String)] = []
        for url in urls {
            if simulator.isAndroid {
                if let message = await pushToAndroid(url, simulator: simulator) { failures.append((url.lastPathComponent, message)) }
                continue
            }
            if SimulatorFiles.isPhotoLibraryMedia(url), await simulatorClient.addMedia(url, to: simulator.udid).succeeded {
                continue
            }
            do {
                try await SimulatorFiles.copy(url, toFilesIn: dataURL)
            } catch {
                failures.append((url.lastPathComponent, error.localizedDescription))
            }
        }

        if let (name, message) = failures.first {
            failure = Failure(
                title: String(localized: "Não foi possível enviar “\(name)” para “\(simulator.name)”"),
                message: message
            )
        } else if urls.count == 1 {
            confirm(String(localized: "“\(urls[0].lastPathComponent)” enviado para “\(simulator.name)”"))
        } else {
            confirm(String(localized: "\(urls.count) itens enviados para “\(simulator.name)”"))
        }
    }

    func deleteSharedItems(_ items: [SharedItem], from simulator: Simulator) async {
        defer { sharedFilesRevision += 1 }
        do {
            let remote = items.filter(\.isDeletable).compactMap(\.remotePath)
            if !remote.isEmpty {
                guard let toolchain = androidToolchain, let serial = simulator.android?.serial else { return }
                let result = await androidClient.run(try AndroidCommands.removeShared(toolchain, serial: serial, paths: remote))
                guard result.succeeded else { throw AndroidFailure(message: result.output) }
            }
            try await SimulatorFiles.remove(items.filter(\.isOnMac))
        } catch {
            failure = Failure(title: String(localized: "Não foi possível excluir os itens"), message: error.localizedDescription)
        }
    }

    func sharedItems(for simulator: Simulator) async -> [SharedItem]? {
        guard simulator.isAndroid else {
            guard let dataURL = simulator.dataURL else { return nil }
            return await SimulatorFiles.items(in: dataURL)
        }
        guard let toolchain = androidToolchain, let android = simulator.android, let serial = android.serial else { return [] }
        let listing = await androidClient.run([AndroidCommands.listShared(toolchain, serial: serial)])
        guard listing.succeeded else { return nil }
        let items = AndroidCommands.parseShared(String(decoding: listing.standardOutput, as: UTF8.self))
            .map { SimulatorFiles.androidItem(remotePath: $0.path, date: $0.date, avdID: android.avdID) }
            .sorted {
                if $0.dateAdded != $1.dateAdded { return $0.dateAdded > $1.dateAdded }
                return $0.name.localizedStandardCompare($1.name) == .orderedAscending
            }
        for item in items where !SimulatorFiles.isCached(item) {
            try? FileManager.default.createDirectory(at: item.url.deletingLastPathComponent(), withIntermediateDirectories: true)
            _ = await androidClient.run([AndroidCommands.adb(toolchain, serial, ["pull", item.remotePath!, item.url.path(percentEncoded: false)])])
        }
        await SimulatorFiles.pruneAndroidCache(avdID: android.avdID, keeping: items)
        return items
    }

    private func pushToAndroid(_ url: URL, simulator: Simulator) async -> String? {
        guard let toolchain = androidToolchain, let android = simulator.android, let serial = android.serial else {
            return String(localized: "Inicie o emulador para enviar arquivos.")
        }
        do {
            let photo = SimulatorFiles.isPhotoLibraryMedia(url)
            let commands = try AndroidCommands.push(toolchain, serial: serial, file: url.path(percentEncoded: false), photo: photo)
            let result = await androidClient.run(commands)
            guard result.succeeded else { return result.output }
            let directory = photo ? AndroidCommands.picturesDirectory : AndroidCommands.downloadsDirectory
            let item = SimulatorFiles.androidItem(remotePath: directory + "/" + url.lastPathComponent, date: .now, avdID: android.avdID)
            await SimulatorFiles.cache(url, as: item)
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    // MARK: - Status bar

    func applyOverrides() async {
        let arguments = overrides.arguments
        let android = Result { try AndroidStatusBar.commands(parameters: overrides.androidParameters) }
        await updateStatusBar(
            failureTitle: String(localized: "Não foi possível aplicar as alterações"),
            confirmation: { String(localized: "Alterações aplicadas a \($0) simuladores") },
            apple: { await simulatorClient.overrideStatusBar($0, arguments: arguments) },
            android: { simulators, toolchain in
                switch android {
                case .success(let commands): await androidClient.statusBar(commands, on: simulators, toolchain: toolchain)
                case .failure(let error): .failure(error.localizedDescription)
                }
            }
        )
    }

    func clearOverrides() async {
        await updateStatusBar(
            failureTitle: String(localized: "Não foi possível limpar as alterações"),
            confirmation: { String(localized: "Alterações removidas de \($0) simuladores") },
            apple: { await simulatorClient.clearStatusBar($0) },
            android: { await androidClient.statusBar(AndroidStatusBar.clear, on: $0, toolchain: $1) }
        )
    }

    func applyClassicPreset() async -> Bool {
        let apple = bootedSimulators.contains { !$0.isAndroid }
            ? await simulatorClient.overrideStatusBar(.allBooted, arguments: StatusBarOverrides.classic.arguments).succeeded : true
        guard let commands = try? AndroidStatusBar.commands(parameters: StatusBarOverrides.classic.androidParameters) else { return false }
        return await applyToBootedAndroid(commands) && apple
    }

    func clearAllBooted() async -> Bool {
        let apple = bootedSimulators.contains { !$0.isAndroid } ? await simulatorClient.clearStatusBar(.allBooted).succeeded : true
        return await applyToBootedAndroid(AndroidStatusBar.clear) && apple
    }

    private func applyToBootedAndroid(_ commands: [[String]]) async -> Bool {
        let targets = bootedSimulators.filter(\.isAndroid)
        guard !targets.isEmpty else { return true }
        guard let toolchain = androidToolchain else { return false }
        return await androidClient.statusBar(commands, on: targets, toolchain: toolchain).succeeded
    }

    private func updateStatusBar(
        failureTitle: String,
        confirmation: (Int) -> String,
        apple: (Shell.StatusBarTarget) async -> Shell.Result,
        android: ([Simulator], AndroidToolchain) async -> Shell.Result
    ) async {
        let targets = selectedBootedSimulators
        guard !isUpdatingStatusBar, !targets.isEmpty else { return }
        isUpdatingStatusBar = true
        defer { isUpdatingStatusBar = false }

        let appleTargets = targets.filter { !$0.isAndroid }, androidTargets = targets.filter(\.isAndroid)
        var result = appleTargets.isEmpty ? .success : await apple(.simulators(appleTargets.map(\.udid)))
        if result.succeeded, !androidTargets.isEmpty {
            result = if let toolchain = androidToolchain { await android(androidTargets, toolchain) }
                else { .failure(String(localized: "O Android SDK não foi encontrado.")) }
        }
        if result.succeeded {
            confirm(confirmation(targets.count))
        } else {
            failure = Failure(title: failureTitle, message: result.output)
        }
    }

    private func confirm(_ message: String) {
        confirmation = message
        AccessibilityNotification.Announcement(message).post()
        confirmationTask?.cancel()
        confirmationTask = Task {
            try? await Task.sleep(for: .seconds(3))
            if !Task.isCancelled { confirmation = nil }
        }
    }
}

private struct AndroidFailure: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}
