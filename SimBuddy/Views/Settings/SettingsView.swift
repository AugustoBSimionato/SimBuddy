//
//  SettingsView.swift
//  SimBuddy
//
//  Created by Augusto Simionato on 11/09/26.
//

import SwiftUI

struct SettingsView: View {
    @Environment(SimulatorViewModel.self) private var store
    @AppStorage(SimulatorViewModel.refreshesAutomaticallyKey) private var refreshesAutomatically = true
    @AppStorage(SimulatorViewModel.showsAndroidEmulatorsKey) private var showsAndroidEmulators = true
    @AppStorage(SimulatorViewModel.androidSDKPathKey) private var androidSDKPath = ""

    var body: some View {
        Form {
            Section {
                Toggle("Atualizar a lista de simuladores automaticamente", isOn: $refreshesAutomatically)
            } footer: {
                Text("O SimBuddy verifica a cada poucos segundos se algum simulador foi iniciado ou encerrado.")
            }

            Section("Android") {
                Toggle("Mostrar emuladores do Android Studio", isOn: $showsAndroidEmulators)
                TextField("Android SDK", text: $androidSDKPath, prompt: Text(verbatim: store.detectedAndroidSDKPath ?? "~/Library/Android/sdk"))
                    .disabled(!showsAndroidEmulators)
            }
            .onChange(of: showsAndroidEmulators) { Task { await store.refresh() } }
            .onChange(of: androidSDKPath) { Task { await store.refresh() } }
        }
        .formStyle(.grouped)
        .scrollDisabled(true)
        .frame(width: 460)
        .fixedSize()
    }
}
