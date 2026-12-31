import Foundation

enum MCGLRenderer: String, CaseIterable {
    case metal
    case openGL = "opengl"

    var title: String { self == .metal ? "Metal" : "OpenGL" }
}

enum MCGLNewsSource: String, CaseIterable {
    case vk, forum

    var title: String { self == .vk ? "ВК" : "Форум" }
}

/// Only the username is accepted here; passwords never enter preferences.
final class MCGLLauncherPreferences {
    static let defaultNewsCount = 10
    static let newsCountRange = 1...20
    static let fpsLimits = [0, 60, 120, 144, 165, 180, 240]
    static let initialMemoryMBValues = [512, 1024, 2048, 4096, 6144, 8192]
    static let maximumMemoryMBValues = [1024, 2048, 4096, 6144, 8192]
    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    var remembersLogin: Bool { defaults.bool(forKey: "MCGLRememberLogin") }

    var renderer: MCGLRenderer {
        get { defaults.string(forKey: "MCGLRenderer").flatMap(MCGLRenderer.init(rawValue:)) ?? .metal }
        set { defaults.set(newValue.rawValue, forKey: "MCGLRenderer") }
    }

    var winterDecor: Bool {
        get {
            if let enabled = defaults.object(forKey: "MCGLWinterDecor") as? Bool { return enabled }
            let month = Calendar(identifier: .gregorian).component(.month, from: Date())
            return month == 12 || month == 1
        }
        set { defaults.set(newValue, forKey: "MCGLWinterDecor") }
    }

    var newsSource: MCGLNewsSource {
        get { defaults.string(forKey: "MCGLNewsSource").flatMap(MCGLNewsSource.init(rawValue:)) ?? .vk }
        set { defaults.set(newValue.rawValue, forKey: "MCGLNewsSource") }
    }

    var newsCount: Int {
        get {
            guard let value = defaults.object(forKey: "MCGLNewsCount") as? Int else { return Self.defaultNewsCount }
            return Self.clampedNewsCount(value)
        }
        set { defaults.set(Self.clampedNewsCount(newValue), forKey: "MCGLNewsCount") }
    }

    private static func clampedNewsCount(_ value: Int) -> Int {
        min(newsCountRange.upperBound, max(newsCountRange.lowerBound, value))
    }

    var newsAudioVolume: Float {
        get {
            let value = (defaults.object(forKey: "MCGLNewsAudioVolume") as? NSNumber)?.floatValue ?? 0.75
            return value.isFinite ? min(1, max(0, value)) : 0.75
        }
        set {
            if newValue.isFinite { defaults.set(min(1, max(0, newValue)), forKey: "MCGLNewsAudioVolume") }
        }
    }

    var metalVSync: Bool {
        get { (defaults.object(forKey: "MCGLMetalVSync") as? Bool) ?? true }
        set { defaults.set(newValue, forKey: "MCGLMetalVSync") }
    }

    var lastReadChangelogVersion: String? {
        get { defaults.string(forKey: "MCGLLastReadChangelogVersion") }
        set { defaults.set(newValue, forKey: "MCGLLastReadChangelogVersion") }
    }

    var localPasswordNoticeAccepted: Bool {
        get { defaults.bool(forKey: "MCGLLocalPasswordNoticeAccepted") }
        set { defaults.set(newValue, forKey: "MCGLLocalPasswordNoticeAccepted") }
    }

    /// Versioned account metadata and public statistics only; never credentials.
    var accountData: Data? {
        get { defaults.data(forKey: "MCGLAccountsV1") }
        set { defaults.set(newValue, forKey: "MCGLAccountsV1") }
    }

    var chunkVbo: Bool {
        get { (defaults.object(forKey: "MCGLChunkVBO") as? Bool) ?? true }
        set { defaults.set(newValue, forKey: "MCGLChunkVBO") }
    }

    var initialMemoryMB: Int {
        get {
            if let saved = defaults.object(forKey: "MCGLInitialMemoryMB") as? Int,
               Self.initialMemoryMBValues.contains(saved) {
                return min(saved, maximumMemoryMB)
            }
            let oldPreallocation = defaults.object(forKey: "MCGLPreallocateMemory") as? Bool
            return oldPreallocation == true ? maximumMemoryMB : 512
        }
        set {
            let accepted = Self.initialMemoryMBValues.contains(newValue) ? newValue : 512
            defaults.set(min(accepted, maximumMemoryMB), forKey: "MCGLInitialMemoryMB")
        }
    }

    var maximumMemoryMB: Int {
        get {
            let saved = defaults.integer(forKey: "MCGLMemoryLimitMB")
            return Self.maximumMemoryMBValues.contains(saved) ? saved : 2048
        }
        set {
            let accepted = Self.maximumMemoryMBValues.contains(newValue) ? newValue : 2048
            defaults.set(accepted, forKey: "MCGLMemoryLimitMB")
            if let initial = defaults.object(forKey: "MCGLInitialMemoryMB") as? Int,
               initial > accepted {
                defaults.set(accepted, forKey: "MCGLInitialMemoryMB")
            }
        }
    }

    var multicoreMemory: Bool {
        get { (defaults.object(forKey: "MCGLMulticoreMemoryProfile") as? Bool) ?? true }
        set { defaults.set(newValue, forKey: "MCGLMulticoreMemoryProfile") }
    }

    var graphicsDiagnostics: Bool {
        get { (defaults.object(forKey: "MCGLGraphicsDiagnostics") as? Bool) ?? false }
        set { defaults.set(newValue, forKey: "MCGLGraphicsDiagnostics") }
    }

    var savedLogin: String {
        remembersLogin ? (defaults.string(forKey: "MCGLSavedLogin") ?? "") : ""
    }

    func rememberLogin(_ enabled: Bool, login: String) {
        defaults.set(enabled, forKey: "MCGLRememberLogin")
        updateLogin(login)
    }

    func updateLogin(_ login: String) {
        if remembersLogin {
            defaults.set(login.trimmingCharacters(in: .whitespacesAndNewlines),
                         forKey: "MCGLSavedLogin")
        } else {
            defaults.removeObject(forKey: "MCGLSavedLogin")
        }
    }

    var fpsLimit: Int {
        get {
            let value = defaults.integer(forKey: "MCGLFPSLimit")
            return Self.fpsLimits.contains(value) ? value : 0
        }
        set {
            defaults.set(Self.fpsLimits.contains(newValue) ? newValue : 0,
                         forKey: "MCGLFPSLimit")
        }
    }
}
