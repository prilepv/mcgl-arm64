import CryptoKit
import Darwin
import Foundation

/// Executable patch tools, authenticated separately from data-only name packs.
struct MCGLCompatibilityAdapter {
    struct Manifest: Codable, Equatable {
        let schema: Int
        let abi: String
        let installer: String
        let revision: Int
        let minimumBuild: Int
        let java: Int
        let runtimes: [String: String]
        let archiveSHA256: String
    }

    let manifest: Manifest
    let archive: Data
    let envelope: Data
    let identity: String

    static let magic = Data("MCGLAD1\n".utf8)
    static let limit = 16 * 1024 * 1024
    static let runtimePaths = ["PortSupport/bin/lwjgl.jar", "Bgfx/lwjgl.jar"]

    static func decode(_ data: Data, key: Data, build: Int, runtimes: [String: String],
                       interfaces: [String: String]? = nil) throws -> Self {
        guard data.count > 76, data.count <= limit, data.prefix(8) == magic else {
            throw failure("Некорректный формат модуля совместимости.")
        }
        let payload = data.subdata(in: 72..<data.count)
        let publisher = try Curve25519.Signing.PublicKey(rawRepresentation: key)
        guard publisher.isValidSignature(data.subdata(in: 8..<72), for: payload) else {
            throw failure("Подпись модуля совместимости не прошла проверку.")
        }
        let length = payload.prefix(4).reduce(0) { ($0 << 8) | Int($1) }
        guard length > 0, length <= 16 * 1024, length + 4 < payload.count else {
            throw failure("Некорректное описание модуля совместимости.")
        }
        let manifest = try JSONDecoder().decode(Manifest.self, from: payload.subdata(in: 4..<(4 + length)))
        let archive = payload.subdata(in: (4 + length)..<payload.count)
        let binding: [String: String]?
        switch manifest.schema {
        case 1: binding = runtimes
        case 2: binding = interfaces
        default: binding = nil
        }
        guard let binding, manifest.runtimes == binding, manifest.abi == "core-17", manifest.installer == "installer-1",
              manifest.revision > 0, manifest.minimumBuild >= 0, manifest.minimumBuild <= build,
              manifest.java == 21,
              manifest.archiveSHA256 == hash(archive) else {
            throw failure("Модуль не подходит к этой версии лаунчера или графических библиотек.")
        }
        return Self(manifest: manifest, archive: archive, envelope: data, identity: hash(data))
    }

    static func hash(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    static func runtimeInterfaces(in resources: URL, java: URL) throws -> [String: String] {
        let tools = resources.appendingPathComponent("PatchTools")
        let asm = tools.appendingPathComponent("asm-debug-all.jar")
        let task = Process()
        task.executableURL = java
        task.arguments = ["-cp", tools.path + ":" + asm.path, "MCGLRuntimeInterface"]
            + runtimePaths.map { resources.appendingPathComponent($0).path }
        let output = Pipe()
        task.standardOutput = output
        task.standardError = output
        try task.run()
        let lines = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            .split(whereSeparator: \.isNewline).map(String.init)
        task.waitUntilExit()
        guard task.terminationStatus == 0, lines.count == runtimePaths.count,
              lines.allSatisfy({ $0.count == 64 && $0.allSatisfy { "0123456789abcdef".contains($0) } }) else {
            throw failure("Не удалось определить интерфейс графических библиотек.")
        }
        return Dictionary(uniqueKeysWithValues: zip(runtimePaths, lines))
    }

    static func failure(_ message: String) -> NSError {
        NSError(domain: "MinecraftGalaxyARM64.CompatibilityAdapter", code: 1,
                userInfo: [NSLocalizedDescriptionKey: message])
    }
}

/// Keeps signed archives, promotes only a successfully installed module, and
/// remembers failures per official-client hash so a bad update can be bypassed.
final class MCGLCompatibilityAdapters {
    private struct State: Codable {
        var current: String?
        var previous: String?
        var highestRevision = 0
        var rejected: [String: String] = [:]
    }

    private static let endpoint = URL(string: "https://raw.githubusercontent.com/prilepv/mcgl-arm64/compatibility/adapters/")!
    private let root: URL
    private let legacyRoot: URL?
    private let key: Data
    private let build: Int
    private let runtimes: [String: String]
    private let interfaces: [String: String]?
    private let transport: (URL) throws -> Data
    private let fm = FileManager.default

    static func channel(for runtimes: [String: String]) -> String {
        let binding = runtimes.sorted { $0.key < $1.key }
            .map { "\($0.key)=\($0.value)\n" }.joined()
        return MCGLCompatibilityAdapter.hash(Data(binding.utf8))
    }

    init(root: URL, build: Int, runtimes: [String: String], interfaces: [String: String]? = nil,
         legacyRoot: URL? = nil, publisherKey: Data? = nil,
         transport: ((URL) throws -> Data)? = nil) {
        self.root = root
        self.legacyRoot = legacyRoot
        self.build = build
        self.runtimes = runtimes
        self.interfaces = interfaces
        self.key = publisherKey ?? Data(stride(from: 0, to: MCGLCompatibilityPacks.publisherKey.count, by: 2).map { offset in
            let start = MCGLCompatibilityPacks.publisherKey.index(MCGLCompatibilityPacks.publisherKey.startIndex, offsetBy: offset)
            return UInt8(MCGLCompatibilityPacks.publisherKey[start..<MCGLCompatibilityPacks.publisherKey.index(start, offsetBy: 2)], radix: 16)!
        })
        self.transport = transport ?? { try BoundedPackRequest.fetch($0, limit: MCGLCompatibilityAdapter.limit) }
    }

    private func withState<T>(_ action: (inout State) throws -> T) throws -> T {
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        let lock = open(root.appendingPathComponent(".lock").path, O_CREAT | O_RDWR | O_NOFOLLOW, 0o600)
        guard lock >= 0 else { throw MCGLCompatibilityAdapter.failure("Не удалось открыть состояние модулей.") }
        defer { close(lock) }
        guard flock(lock, LOCK_EX) == 0 else { throw MCGLCompatibilityAdapter.failure("Не удалось заблокировать состояние модулей.") }
        defer { flock(lock, LOCK_UN) }
        let url = root.appendingPathComponent("state.json")
        var state: State
        if let current = try readState(url) {
            state = current
        } else if let legacyRoot, let legacy = try? readState(legacyRoot.appendingPathComponent("state.json")) {
            for identity in [legacy.current, legacy.previous] {
                if let adapter = try? read(identity, from: legacyRoot) {
                    try adapter.envelope.write(to: root.appendingPathComponent(adapter.identity + ".adapter"), options: .atomic)
                }
            }
            state = legacy
        } else {
            state = State()
        }
        let result = try action(&state)
        try JSONEncoder().encode(state).write(to: url, options: .atomic)
        return result
    }

    private func readState(_ url: URL) throws -> State? {
        guard fm.fileExists(atPath: url.path) else { return nil }
        let info = try url.resourceValues(forKeys: [.fileSizeKey, .isSymbolicLinkKey, .isRegularFileKey])
        guard info.isSymbolicLink != true, info.isRegularFile == true, (info.fileSize ?? Int.max) <= 64 * 1024 else {
            throw MCGLCompatibilityAdapter.failure("Некорректное состояние модулей.")
        }
        return try JSONDecoder().decode(State.self, from: Data(contentsOf: url))
    }

    private func read(_ identity: String?, from directory: URL? = nil) throws -> MCGLCompatibilityAdapter? {
        guard let identity else { return nil }
        guard identity.count == 64, identity.allSatisfy({ "0123456789abcdef".contains($0) }) else {
            throw MCGLCompatibilityAdapter.failure("Некорректный идентификатор модуля.")
        }
        let url = (directory ?? root).appendingPathComponent(identity + ".adapter")
        let info = try url.resourceValues(forKeys: [.fileSizeKey, .isSymbolicLinkKey, .isRegularFileKey])
        guard info.isSymbolicLink != true, info.isRegularFile == true,
              (info.fileSize ?? Int.max) <= MCGLCompatibilityAdapter.limit else {
            throw MCGLCompatibilityAdapter.failure("Некорректный файл модуля.")
        }
        let adapter = try decode(Data(contentsOf: url))
        guard adapter.identity == identity else { throw MCGLCompatibilityAdapter.failure("Файл модуля изменился.") }
        return adapter
    }

    private func decode(_ data: Data) throws -> MCGLCompatibilityAdapter {
        try MCGLCompatibilityAdapter.decode(data, key: key, build: build, runtimes: runtimes, interfaces: interfaces)
    }

    func candidates(client: String?, progress: (String) -> Void) -> [MCGLCompatibilityAdapter] {
        if let client, client.count != 64 || !client.allSatisfy({ "0123456789abcdef".contains($0) }) { return [] }
        var downloaded: MCGLCompatibilityAdapter?
        progress("Проверка обновлений модуля совместимости…")
        var lastError: Error?
        var bindings = [(1, runtimes)]
        if let interfaces { bindings.insert((2, interfaces), at: 0) }
        for (schema, binding) in bindings {
            let url = Self.endpoint.appendingPathComponent("v\(schema)/core-17", isDirectory: true)
                .appendingPathComponent(Self.channel(for: binding), isDirectory: true)
                .appendingPathComponent("latest.adapter")
            do {
                let adapter = try decode(transport(url))
                guard adapter.manifest.schema == schema else {
                    throw MCGLCompatibilityAdapter.failure("Модуль опубликован в неподходящем канале.")
                }
                downloaded = adapter
                break
            } catch is BoundedPackRequest.NotPublished {
                // A new bridge may have only bundled tools. Preserve real errors from other channels.
                continue
            } catch {
                lastError = error
            }
        }
        if downloaded == nil, let lastError {
            progress("Обновление модуля совместимости недоступно: \(lastError.localizedDescription)")
        }
        do {
            return try withState { state in
                var result: [MCGLCompatibilityAdapter] = []
                if let downloaded, downloaded.manifest.revision >= state.highestRevision {
                    let sameRevision = downloaded.manifest.revision == state.highestRevision
                    if !sameRevision || state.current == downloaded.identity || state.highestRevision == 0 {
                        let destination = root.appendingPathComponent(downloaded.identity + ".adapter")
                        try downloaded.envelope.write(to: destination, options: .atomic)
                        result.append(downloaded)
                    }
                }
                for identity in [state.current, state.previous] {
                    if let adapter = try? read(identity), !result.contains(where: { $0.identity == adapter.identity }) {
                        result.append(adapter)
                    }
                }
                return result.filter { client == nil || state.rejected[$0.identity] != client }
            }
        } catch {
            progress("Не удалось прочитать модули совместимости: \(error.localizedDescription)")
            return []
        }
    }

    func reject(_ adapter: MCGLCompatibilityAdapter, client: String) throws {
        try withState { state in
            state.rejected[adapter.identity] = client
            // Bound the record while retaining the current rollback pair.
            if state.rejected.count > 32 {
                state.rejected = state.rejected.filter { $0.key == state.current || $0.key == state.previous || $0.key == adapter.identity }
            }
        }
    }

    func confirm(_ adapter: MCGLCompatibilityAdapter) throws {
        try withState { state in
            guard adapter.manifest.revision >= state.highestRevision ||
                  adapter.identity == state.current || adapter.identity == state.previous else {
                throw MCGLCompatibilityAdapter.failure("Версия модуля устарела.")
            }
            if state.current != adapter.identity {
                state.previous = state.current
                state.current = adapter.identity
            }
            state.highestRevision = max(state.highestRevision, adapter.manifest.revision)
            state.rejected.removeValue(forKey: adapter.identity)
            let keep = Set([state.current, state.previous].compactMap { $0 })
            for url in try fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
                where url.pathExtension == "adapter" && !keep.contains(url.deletingPathExtension().lastPathComponent) {
                try? fm.removeItem(at: url)
            }
        }
    }
}
