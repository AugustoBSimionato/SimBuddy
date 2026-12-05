import Foundation

public struct AndroidToolchain: Codable, Equatable, Sendable {
    public let sdkPath: String
    public let avdHome: String
    public let javaHome: String?

    public init(sdkPath: String, avdHome: String, javaHome: String? = nil) {
        self.sdkPath = sdkPath; self.avdHome = avdHome; self.javaHome = javaHome
    }

    public var adb: String { sdkPath + "/platform-tools/adb" }
    public var emulator: String { sdkPath + "/emulator/emulator" }

    public var environment: [String: String] {
        var environment = ["ANDROID_HOME": sdkPath, "ANDROID_SDK_ROOT": sdkPath, "ANDROID_AVD_HOME": avdHome]
        if let javaHome { environment["JAVA_HOME"] = javaHome }
        return environment
    }

    public static func locate(override: String? = nil,
                              environment: [String: String] = ProcessInfo.processInfo.environment,
                              home: String = NSHomeDirectory(),
                              isExecutable: (String) -> Bool = FileManager.default.isExecutableFile(atPath:),
                              isDirectory: (String) -> Bool = { path in
                                  var directory: ObjCBool = false
                                  return FileManager.default.fileExists(atPath: path, isDirectory: &directory) && directory.boolValue
                              }) -> AndroidToolchain? {
        let candidates = [override, environment["ANDROID_HOME"], environment["ANDROID_SDK_ROOT"], home + "/Library/Android/sdk"]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { $0.hasPrefix("/") }
            .map { ($0 as NSString).standardizingPath }
        guard let sdk = candidates.first(where: { isExecutable($0 + "/platform-tools/adb") && isExecutable($0 + "/emulator/emulator") }) else {
            return nil
        }
        let avdHome = [environment["ANDROID_AVD_HOME"], environment["ANDROID_USER_HOME"].map { $0 + "/avd" }]
            .compactMap { $0 }
            .filter { $0.hasPrefix("/") }
            .map { ($0 as NSString).standardizingPath }
            .first(where: isDirectory) ?? home + "/.android/avd"
        let javaHome = [environment["JAVA_HOME"], "/Applications/Android Studio.app/Contents/jbr/Contents/Home"]
            .compactMap { $0 }
            .first { isExecutable($0 + "/bin/java") }
        return AndroidToolchain(sdkPath: sdk, avdHome: avdHome, javaHome: javaHome)
    }
}
