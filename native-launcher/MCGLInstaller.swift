import CryptoKit
import Darwin
import Foundation

final class MCGLInstaller {
    private struct ManifestEntry {
        let md5: String
        let path: String

        var isClientFile: Bool {
            // This empty mirror-side staging file is listed in the known manifest.
            path != "version.md5" && (path != ".version.md5.xTXIzX" || md5 != "d41d8cd98f00b204e9800998ecf8427e")
        }
    }

    struct MirrorHTTPError: LocalizedError {
        let status: Int
        let path: String

        var errorDescription: String? { "зеркало вернуло HTTP \(status) для \(path)" }
    }

    // Exact, previously verified mirror pairs for first installs during version.md5 outages.
    private static let knownLists = [
        "c15ed305499501207b76e2eed87583d083ccd48f5fa3d26130bab8d2249aae4c": "ca3d9acf145b357b11cd82b3a9ffb961",
        "e47f75befd01a1ec8c973a09013b8b8e0858ad3ca973cd84c26d1c169cc8ef23": "ded503827bd0989955426dec4249de22"
    ]

    private let fileManager = FileManager.default
    private let supportRootURL: URL
    private let gameDirectoryURL: URL
    private let portSupportURL: URL
    private let bundledPatchToolsURL: URL
    private var activeAdapterToolsURL: URL?
    private var patchToolsURL: URL { activeAdapterToolsURL ?? bundledPatchToolsURL }
    private var adapterStore: MCGLCompatibilityAdapters?
    private var availableAdapters: [MCGLCompatibilityAdapter]?
    private var preparedAdapter: MCGLCompatibilityAdapter?
    private let javaExecutableURL: URL
    private let jarExecutableURL: URL
    private let resolverLock = NSLock()
    private var resolvedAddressCache: [String: [String]] = [:]
    private var activeCompatibilityPack: (pack: URL, official: URL, local: Bool)?
    private let packTransport: ((URL) throws -> Data)?
    // Separate from launcher version. LWJGL 3 requires fresh original JARs
    // before the existing game transforms and the final binding-only adapter.
    private let portMarker = "Minecraft Galaxy ARM64 bootstrap lwjgl3-game-original-core-17-stream-7\n"
    private let mirrors = [
        URL(string: "http://f1.mcgl.ru/mclient/")!,
        URL(string: "http://f3.mcgl.ru/mclient/")!,
        URL(string: "http://f2.mcgl.ru/mclient/")!
    ]

    private lazy var session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 30
        configuration.timeoutIntervalForResource = 180
        configuration.httpMaximumConnectionsPerHost = 6
        configuration.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        return URLSession(configuration: configuration)
    }()

    init(supportRootURL: URL,
         gameDirectoryURL: URL,
         portSupportURL: URL,
         patchToolsURL: URL,
         javaExecutableURL: URL,
         jarExecutableURL: URL,
         packTransport: ((URL) throws -> Data)? = nil,
         adapterStore: MCGLCompatibilityAdapters? = nil) {
        self.supportRootURL = supportRootURL
        self.gameDirectoryURL = gameDirectoryURL
        self.portSupportURL = portSupportURL
        self.bundledPatchToolsURL = patchToolsURL
        self.adapterStore = adapterStore
        self.javaExecutableURL = javaExecutableURL
        self.jarExecutableURL = jarExecutableURL
        self.packTransport = packTransport
    }

    func install(progress: @escaping (String) -> Void,
                 completion: @escaping (Result<Void, Error>) -> Void) {
        DispatchQueue.global(qos: .utility).async { [self] in
            let result: Result<Void, Error>
            do {
                try performInstall(progress: progress)
                result = .success(())
            } catch {
                result = .failure(error)
            }
            DispatchQueue.main.async {
                completion(result)
            }
        }
    }

    private func performInstall(progress: @escaping (String) -> Void) throws {
        availableAdapters = nil
        preparedAdapter = nil
        guard fileManager.fileExists(atPath: portSupportURL.path) else {
            throw installerError("в приложении отсутствуют компоненты ARM64-порта")
        }
        guard fileManager.isExecutableFile(atPath: javaExecutableURL.path),
              fileManager.isExecutableFile(atPath: jarExecutableURL.path) else {
            throw installerError("в приложении отсутствуют инструменты Java 21")
        }

        try fileManager.createDirectory(at: supportRootURL,
                                        withIntermediateDirectories: true)
        let temporaryURL = supportRootURL
            .appendingPathComponent(".updating-\(UUID().uuidString)", isDirectory: true)
        try fileManager.createDirectory(at: temporaryURL,
                                        withIntermediateDirectories: true)
        defer { try? fileManager.removeItem(at: temporaryURL) }

        // Import only a completed, recognized core-16 installation. This lets
        // the first upgraded launcher offer its existing client if MCGL moved on.
        try? adoptPreviouslyPreparedClient()
        progress("Получение официального списка файлов MCGL…")
        let manifestData: Data, versionData: Data, preferredMirrors: [URL]
        do {
            (manifestData, versionData, preferredMirrors) = try fetchVerifiedManifest(progress: progress,
                fetch: fetch(relativePath:from:))
        }
        catch { throw Self.compatibilityUnavailable("не удалось проверить обновления MCGL: \(error.localizedDescription)") }
        let entries = try parseManifest(manifestData).filter(\.isClientFile)
        guard !entries.isEmpty else {
            throw installerError("официальный список файлов пуст")
        }

        let profileExists = fileManager.fileExists(atPath: gameDirectoryURL.path)
        let previousManifestURL = gameDirectoryURL.appendingPathComponent("update_f.lst")
        let previousManifestData = try? Data(contentsOf: previousManifestURL)
        let previousEntries = previousManifestData
            .flatMap { try? parseManifest($0).filter(\.isClientFile) } ?? []
        let previousByPath = Dictionary(
            uniqueKeysWithValues: previousEntries.map { ($0.path, $0.md5) })
        let currentByPath = Dictionary(
            uniqueKeysWithValues: entries.map { ($0.path, $0.md5) })

        let markerURL = gameDirectoryURL.appendingPathComponent(".arm64-port-version")
        let installedMarker = try? String(contentsOf: markerURL, encoding: .utf8)
        let installedAdapter = try? JSONDecoder().decode(AdapterReceipt.self, from: Data(contentsOf:
            gameDirectoryURL.appendingPathComponent(".arm64-adapter.json")))
        let sameOfficialClient = previousByPath["bin/mcgl.jar"] == currentByPath["bin/mcgl.jar"]
        let adapters = compatibilityAdapters(client: sameOfficialClient ? installedAdapter?.client : nil, progress: progress)
        let desiredAdapter = adapters.first?.identity ?? bundledAdapterIdentity
        let savedClientMatchesPort = installedMarker == portMarker && canLaunchSavedClient()
        let needsPortRefresh = !savedClientMatchesPort || installedAdapter?.identity != desiredAdapter
        let needsReference = !fileManager.fileExists(atPath: officialReference.path)
        let portOwnedPaths = try portSupportPaths()

        progress(profileExists
            ? "Проверка установленных файлов MCGL…"
            : "Подготовка новой установки MCGL…")

        var entriesToDownload: [ManifestEntry] = []
        for (index, entry) in entries.enumerated() {
            let destination = gameDirectoryURL.appendingPathComponent(entry.path)
            let exists = fileManager.fileExists(atPath: destination.path)
            let previousHash = previousByPath[entry.path]
            let requiresDownload: Bool

            if !exists {
                requiresDownload = true
            } else if entry.path == "bin/mcgl.jar" || entry.path == "bin/lwjgl_util.jar" {
                // These installed JARs contain local bytecode transformations;
                // their checksums intentionally differ from the official files.
                requiresDownload = needsPortRefresh || previousHash != entry.md5 ||
                    (entry.path == "bin/mcgl.jar" && needsReference)
            } else if portOwnedPaths.contains(entry.path) {
                // ARM64 replacements intentionally differ from the official
                // Intel files.  Reinstall them from PortSupport below.
                requiresDownload = false
            } else {
                requiresDownload = (try? md5(ofFileAt: destination)) != entry.md5
            }

            if requiresDownload { entriesToDownload.append(entry) }
            if index % 100 == 0 || index + 1 == entries.count {
                let percent = Int((Double(index + 1) / Double(entries.count)) * 100.0)
                progress("Проверка установленных файлов MCGL: \(percent)%")
            }
        }

        let removedPaths = Set(previousByPath.keys)
            .subtracting(currentByPath.keys)
            .subtracting(portOwnedPaths)
            .filter { $0 != "version.md5" }
        let localVersionData = try? Data(
            contentsOf: gameDirectoryURL.appendingPathComponent("version.md5"))
        let metadataChanged = previousManifestData != manifestData ||
            localVersionData != versionData || needsPortRefresh

        if entriesToDownload.isEmpty && removedPaths.isEmpty && !metadataChanged {
            progress("Обновление клиента MCGL не требуется.")
            return
        }

        if !entriesToDownload.isEmpty {
            progress("Загрузка обновлений MCGL: 0%")
            do {
                try download(entries: entriesToDownload,
                             to: temporaryURL,
                             mirrors: preferredMirrors,
                             progress: progress)
            } catch {
                if savedClientMatchesPort, previousManifestData == manifestData, localVersionData == versionData,
                   entriesToDownload.allSatisfy({ $0.path == "bin/mcgl.jar" || $0.path == "bin/lwjgl_util.jar" }) {
                    progress("Повторную подготовку клиента отложили: \(error.localizedDescription). Запускается проверенная установленная копия MCGL.")
                    return
                }
                throw Self.compatibilityUnavailable("не удалось загрузить обновление MCGL: \(error.localizedDescription). Установленный клиент и настройки не изменены.")
            }
        }

        try manifestData.write(to: temporaryURL.appendingPathComponent("update_f.lst"),
                               options: .atomic)
        try versionData.write(to: temporaryURL.appendingPathComponent("version.md5"),
                              options: .atomic)

        progress("Установка нативных компонентов Apple Silicon…")
        try overlayPortSupport(from: portSupportURL, to: temporaryURL)

        progress("Проверка совместимости клиента и применение ARM64-патчей…")
        try prepareStagedClient(in: temporaryURL, progress: progress)

        try Data(portMarker.utf8).write(
            to: temporaryURL.appendingPathComponent(".arm64-port-version"),
            options: .atomic)

        if profileExists {
            progress("Установка проверенных обновлений MCGL…")
            try applyStagedFiles(from: temporaryURL, to: gameDirectoryURL)
            if needsPortRefresh && Self.needsAlphaSortMigration(installedMarker: installedMarker) {
                if try enableTransparentSortingIfPresent() {
                    progress("Сортировка прозрачных блоков включена для корректной графики.")
                }
            }
            for path in removedPaths.sorted() {
                try validate(relativePath: path)
                let obsolete = gameDirectoryURL.appendingPathComponent(path)
                if fileManager.fileExists(atPath: obsolete.path) {
                    try fileManager.removeItem(at: obsolete)
                }
            }
            progress(entriesToDownload.isEmpty
                ? "ARM64-компоненты клиента обновлены."
                : "Обновление MCGL установлено: \(entriesToDownload.count) файл(ов).")
        } else {
            try fileManager.moveItem(at: temporaryURL, to: gameDirectoryURL)
            progress("Официальный клиент загружен; ARM64-порт установлен.")
        }
        try recordSavedClient()
        if let preparedAdapter {
            do { try adapterStore?.confirm(preparedAdapter) }
            catch { progress("Не удалось сохранить версию модуля совместимости: \(error.localizedDescription)") }
        }
    }

    private struct SavedClient: Codable {
        let schema: Int
        let abi: String
        let hashes: [String: String]
    }
    private var savedReceiptURL: URL { supportRootURL.appendingPathComponent(".verified-client-core-17.json") }

    private func criticalClientPaths() throws -> Set<String> {
        var paths = try portSupportPaths()
        if fileManager.fileExists(atPath: gameDirectoryURL.appendingPathComponent(".arm64-adapter.json").path) {
            paths.insert(".arm64-adapter.json")
        }
        paths.formUnion(["Minecraft.jar", "bin/mcgl.jar", "bin/lwjgl_util.jar", "update_f.lst", "version.md5", ".arm64-port-version"])
        if let data = try? Data(contentsOf: gameDirectoryURL.appendingPathComponent("update_f.lst")) {
            for entry in try parseManifest(data) where entry.path.hasSuffix(".jar") { paths.insert(entry.path) }
        }
        return paths
    }
    private func savedFile(_ path: String) throws -> URL {
        try validate(relativePath: path)
        let url = gameDirectoryURL.appendingPathComponent(path)
        let root = gameDirectoryURL.resolvingSymlinksInPath().standardizedFileURL.path + "/"
        guard url.resolvingSymlinksInPath().standardizedFileURL.path.hasPrefix(root),
              try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else {
            throw installerError("неполная сохранённая установка клиента")
        }
        return url
    }
    func canLaunchSavedClient() -> Bool {
        do {
            let info = try savedReceiptURL.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey, .isSymbolicLinkKey])
            guard info.isRegularFile == true, info.isSymbolicLink != true, (info.fileSize ?? Int.max) <= 1024 * 1024 else { return false }
            let receipt = try JSONDecoder().decode(SavedClient.self, from: Data(contentsOf: savedReceiptURL))
            let required = try criticalClientPaths()
            guard receipt.schema == 1, receipt.abi == "core-17", !receipt.hashes.isEmpty,
                  receipt.hashes.count <= 4096, Set(receipt.hashes.keys) == required else { return false }
            for (path, hash) in receipt.hashes {
                guard hash.count == 64, try Self.sha256File(savedFile(path)) == hash else { return false }
            }
            return true
        } catch { return false }
    }
    func recordSavedClient() throws {
        let paths = try criticalClientPaths()
        guard paths.count <= 4096 else { throw installerError("слишком много файлов в сохранённом клиенте") }
        var hashes = [String: String]()
        for path in paths { hashes[path] = try Self.sha256File(savedFile(path)) }
        let receipt = SavedClient(schema: 1, abi: "core-17", hashes: hashes)
        try JSONEncoder().encode(receipt).write(to: savedReceiptURL, options: .atomic)
    }
    func adoptPreviouslyPreparedClient() throws {
        guard !fileManager.fileExists(atPath: savedReceiptURL.path),
              let marker = try? String(contentsOf: gameDirectoryURL.appendingPathComponent(".arm64-port-version"), encoding: .utf8),
              [portMarker, "Minecraft Galaxy ARM64 bootstrap lwjgl3-game-original-core-17-stream-6\n",
               "Minecraft Galaxy ARM64 bootstrap lwjgl3-game-original-core-17-stream-5\n",
               "Minecraft Galaxy ARM64 bootstrap lwjgl3-game-original-core-17-stream-4\n",
               "Minecraft Galaxy ARM64 bootstrap lwjgl3-game-original-core-17-stream-3\n",
               "Minecraft Galaxy ARM64 bootstrap lwjgl3-game-original-core-17-stream-2\n",
               "Minecraft Galaxy ARM64 bootstrap lwjgl3-game-original-core-17-stream-1\n",
               "Minecraft Galaxy ARM64 bootstrap lwjgl3-game-original-core-17-matrix-1\n",
               "Minecraft Galaxy ARM64 bootstrap lwjgl3-game-original-core-17\n",
               "Minecraft Galaxy ARM64 bootstrap lwjgl3-game-original-core-16\n"].contains(marker),
              let data = try? Data(contentsOf: gameDirectoryURL.appendingPathComponent("update_f.lst")) else { return }
        let known: Set<String> = ["7a9a3f2b6853ae84f7a246059767cbee", "1ef465d610a107259ac7e3b23df9afd3", "93732530647cb0cbb1044aabc2ee4bb1"]
        guard let client = try parseManifest(data).first(where: { $0.path == "bin/mcgl.jar" }), known.contains(client.md5) else { return }
        _ = try runProcess(executable: javaExecutableURL, arguments: ["-cp",
            patchToolsURL.path + ":" + patchToolsURL.appendingPathComponent("asm-debug-all.jar").path + ":" + gameDirectoryURL.appendingPathComponent("bin/lwjgl.jar").path,
            "LWJGL3LinkageAudit", gameDirectoryURL.appendingPathComponent("bin/mcgl.jar").path])
        try recordSavedClient()
    }

    static func enablingAlphaSort(in text: String) -> (text: String, changed: Bool) {
        var lines = text.components(separatedBy: "\n")
        var changed = false
        for index in lines.indices where !changed {
            if lines[index] == "alphaSort:false" {
                lines[index] = "alphaSort:true"
                changed = true
            } else if lines[index] == "alphaSort:false\r" {
                lines[index] = "alphaSort:true\r"
                changed = true
            }
        }
        return (lines.joined(separator: "\n"), changed)
    }

    static func needsAlphaSortMigration(installedMarker: String?) -> Bool {
        // 1.6.5–1.6.8 already performed this preference migration. Updating
        // bindings must not change a user's later rendering preference.
        guard let marker = installedMarker else { return true }
        return marker != "Minecraft Galaxy ARM64 bootstrap 1.6.5\n" &&
            !marker.hasPrefix("Minecraft Galaxy ARM64 bootstrap lwjgl3-")
    }

    private func enableTransparentSortingIfPresent() throws -> Bool {
        let optionsURL = gameDirectoryURL.appendingPathComponent("options.txt")
        guard fileManager.fileExists(atPath: optionsURL.path) else { return false }
        let text = try String(contentsOf: optionsURL, encoding: .utf8)
        let result = Self.enablingAlphaSort(in: text)
        guard result.changed else { return false }
        try Data(result.text.utf8).write(to: optionsURL, options: .atomic)
        return true
    }

    private func portSupportPaths() throws -> Set<String> {
        guard let enumerator = fileManager.enumerator(
            at: portSupportURL,
            includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey],
            options: [.skipsHiddenFiles]) else {
            throw installerError("не удалось прочитать компоненты ARM64-порта")
        }

        let prefix = portSupportURL.standardizedFileURL.path + "/"
        var paths = Set<String>()
        for case let source as URL in enumerator {
            let values = try source.resourceValues(
                forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
            guard values.isSymbolicLink != true else {
                throw installerError("символические ссылки в ARM64-компонентах запрещены")
            }
            guard values.isRegularFile == true else { continue }
            let sourcePath = source.standardizedFileURL.path
            guard sourcePath.hasPrefix(prefix) else {
                throw installerError("компонент ARM64 вышел за пределы каталога порта")
            }
            let relativePath = String(sourcePath.dropFirst(prefix.count))
            try validate(relativePath: relativePath)
            paths.insert(relativePath)
        }
        return paths
    }

    private func md5(ofFileAt url: URL) throws -> String {
        let data = try Data(contentsOf: url, options: .mappedIfSafe)
        return md5(data)
    }

    static func sha256File(_ url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url); defer { try? handle.close() }
        var hasher = SHA256()
        while let data = try handle.read(upToCount: 1024 * 1024), !data.isEmpty { hasher.update(data: data) }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    static func compatibilityUnavailable(_ message: String) -> NSError {
        NSError(domain: "MinecraftGalaxyARM64.Compatibility", code: 1,
                userInfo: [NSLocalizedDescriptionKey: message, "MCGLCompatibilityUnavailable": true])
    }

    private func applyStagedFiles(from stagingRoot: URL,
                                  to destinationRoot: URL) throws {
        guard let enumerator = fileManager.enumerator(
            at: stagingRoot,
            includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey],
            options: []) else {
            throw installerError("не удалось прочитать подготовленное обновление")
        }

        let prefix = stagingRoot.standardizedFileURL.path + "/"
        var files: [(URL, String)] = []
        for case let source as URL in enumerator {
            let values = try source.resourceValues(
                forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
            guard values.isSymbolicLink != true else {
                throw installerError("символическая ссылка обнаружена в обновлении")
            }
            guard values.isRegularFile == true else { continue }
            let sourcePath = source.standardizedFileURL.path
            guard sourcePath.hasPrefix(prefix) else {
                throw installerError("файл обновления вышел за пределы временного каталога")
            }
            let relativePath = String(sourcePath.dropFirst(prefix.count))
            try validate(relativePath: relativePath)
            files.append((source, relativePath))
        }

        for (source, relativePath) in files {
            let destination = destinationRoot.appendingPathComponent(relativePath)
            try fileManager.createDirectory(
                at: destination.deletingLastPathComponent(),
                withIntermediateDirectories: true)
            if fileManager.fileExists(atPath: destination.path) {
                _ = try fileManager.replaceItemAt(
                    destination,
                    withItemAt: source,
                    backupItemName: nil,
                    options: [.usingNewMetadataOnly])
            } else {
                try fileManager.moveItem(at: source, to: destination)
            }
        }
    }

    func fetchVerifiedManifest(progress: (String) -> Void, fetch: (String, URL) throws -> Data) throws -> (Data, Data, [URL]) {
        var lastError: Error?
        var blockedVersionMirrors: [URL] = []
        func preferredMirrors(_ first: URL) -> [URL] {
            [first] + mirrors.filter { $0 != first }
        }
        for mirror in mirrors {
            do {
                let versionData: Data
                do {
                    versionData = try fetch("version.md5", mirror)
                } catch let error as MirrorHTTPError where error.status == 403 {
                    blockedVersionMirrors.append(mirror)
                    throw error
                }
                let manifestData = try fetch("update.lst", mirror)
                guard let versionText = String(data: versionData, encoding: .utf8),
                      let expectedMD5 = firstMD5(in: versionText) else {
                    throw installerError("зеркало вернуло некорректный version.md5")
                }
                guard md5(manifestData) == expectedMD5 else {
                    throw installerError("контрольная сумма официального update.lst не совпала")
                }
                return (manifestData, versionData, preferredMirrors(mirror))
            } catch {
                lastError = error
            }
        }
        for mirror in blockedVersionMirrors {
            do {
                let manifestData = try fetch("update.lst", mirror)
                guard let versionData = verifiedVersion(for: manifestData) else {
                    throw installerError("зеркало вернуло HTTP 403 для version.md5, а update.lst не совпал с проверенным списком MCGL")
                }
                progress("Зеркало вернуло HTTP 403 для version.md5. Список update.lst совпал с проверенным списком MCGL.")
                return (manifestData, versionData, preferredMirrors(mirror))
            } catch {
                lastError = error
            }
        }
        throw lastError ?? installerError("официальные зеркала MCGL недоступны")
    }

    private func verifiedVersion(for manifest: Data) -> Data? {
        if let digest = Self.knownLists[MCGLCompatibilityAdapter.hash(manifest)] {
            return Data("\(digest)  update.lst\n".utf8)
        }
        guard let savedManifest = try? Data(contentsOf: savedFile("update_f.lst")), savedManifest == manifest,
              let savedVersion = try? Data(contentsOf: savedFile("version.md5")),
              let versionText = String(data: savedVersion, encoding: .utf8),
              firstMD5(in: versionText) == md5(manifest), canLaunchSavedClient() else { return nil }
        return savedVersion
    }

    private func parseManifest(_ data: Data) throws -> [ManifestEntry] {
        guard let text = String(data: data, encoding: .utf8) else {
            throw installerError("официальный update.lst имеет неизвестную кодировку")
        }

        var entries: [ManifestEntry] = []
        var paths = Set<String>()
        for rawLine in text.split(whereSeparator: { $0.isNewline }) {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if line.isEmpty { continue }
            let fields = line.split(maxSplits: 1, whereSeparator: { $0.isWhitespace })
            guard fields.count == 2 else {
                throw installerError("повреждённая строка в официальном update.lst")
            }
            let hash = String(fields[0]).lowercased()
            guard hash.count == 32,
                  hash.allSatisfy({ $0.isHexDigit }) else {
                throw installerError("некорректная контрольная сумма в update.lst")
            }

            var path = String(fields[1]).trimmingCharacters(in: .whitespaces)
            while path.hasPrefix("./") { path.removeFirst(2) }
            try validate(relativePath: path)
            guard paths.insert(path).inserted else {
                throw installerError("повторяющийся путь в update.lst: \(path)")
            }
            entries.append(ManifestEntry(md5: hash, path: path))
        }
        return entries
    }

    private func download(entries: [ManifestEntry],
                          to rootURL: URL,
                          mirrors: [URL],
                          progress: @escaping (String) -> Void) throws {
        let queue = OperationQueue()
        queue.name = "community.mcgl.arm64-port.downloads"
        queue.qualityOfService = .utility
        queue.maxConcurrentOperationCount = 6

        let stateLock = NSLock()
        var firstError: Error?
        var completed = 0
        var lastReportedDecile = 0

        for entry in entries {
            queue.addOperation { [self] in
                stateLock.lock()
                let shouldStop = firstError != nil
                stateLock.unlock()
                if shouldStop { return }

                do {
                    let data = try fetch(relativePath: entry.path, from: mirrors)
                    guard md5(data) == entry.md5 else {
                        throw installerError("не совпала контрольная сумма файла \(entry.path)")
                    }
                    let destination = rootURL.appendingPathComponent(entry.path)
                    try fileManager.createDirectory(
                        at: destination.deletingLastPathComponent(),
                        withIntermediateDirectories: true)
                    try data.write(to: destination, options: .atomic)

                    stateLock.lock()
                    completed += 1
                    let decile = Int((Double(completed) / Double(entries.count)) * 10.0)
                    let shouldReport = decile > lastReportedDecile || completed == entries.count
                    if shouldReport { lastReportedDecile = decile }
                    stateLock.unlock()
                    if shouldReport {
                        progress("Загрузка официального клиента MCGL: \(min(decile * 10, 100))%")
                    }
                } catch {
                    stateLock.lock()
                    if firstError == nil { firstError = error }
                    stateLock.unlock()
                }
            }
        }

        queue.waitUntilAllOperationsAreFinished()
        if let firstError { throw firstError }
    }

    private func fetch(relativePath: String, from mirrors: [URL]) throws -> Data {
        var lastError: Error?
        for mirror in mirrors {
            do {
                return try fetch(relativePath: relativePath, from: mirror)
            } catch {
                lastError = error
            }
        }
        throw lastError ?? installerError("не удалось скачать \(relativePath)")
    }

    private func fetch(relativePath: String, from mirror: URL) throws -> Data {
        try validate(relativePath: relativePath)
        var url = mirror
        for component in relativePath.split(separator: "/") {
            url.appendPathComponent(String(component))
        }

        guard let host = mirror.host else {
            throw installerError("в адресе зеркала отсутствует имя сервера")
        }
        var requests: [URLRequest] = []
        for address in resolvedAddresses(for: host) {
            guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
                continue
            }
            components.host = address
            guard let numericURL = components.url else { continue }
            var request = URLRequest(url: numericURL)
            request.setValue(host, forHTTPHeaderField: "Host")
            requests.append(request)
        }
        requests.append(URLRequest(url: url))

        var lastError: Error?
        for request in requests {
            do {
                return try fetch(request: request, displayPath: relativePath)
            } catch {
                lastError = error
            }
        }
        throw lastError ?? installerError("не удалось скачать \(relativePath)")
    }

    private func fetch(request: URLRequest, displayPath: String) throws -> Data {
        let semaphore = DispatchSemaphore(value: 0)
        var result: Result<Data, Error>?
        let task = session.dataTask(with: request) { data, response, error in
            defer { semaphore.signal() }
            if let error {
                result = .failure(error)
                return
            }
            guard let response = response as? HTTPURLResponse,
                  response.statusCode == 200,
                  let data else {
                let code = (response as? HTTPURLResponse)?.statusCode ?? 0
                result = .failure(MirrorHTTPError(status: code, path: displayPath))
                return
            }
            result = .success(data)
        }
        task.resume()
        semaphore.wait()
        guard let result else {
            throw installerError("загрузка \(displayPath) завершилась без результата")
        }
        return try result.get()
    }

    private func resolvedAddresses(for host: String) -> [String] {
        resolverLock.lock()
        if let cached = resolvedAddressCache[host] {
            resolverLock.unlock()
            return cached
        }
        resolverLock.unlock()

        var head: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, nil, nil, &head) == 0, let first = head else {
            resolverLock.lock()
            resolvedAddressCache[host] = []
            resolverLock.unlock()
            return []
        }
        defer { freeaddrinfo(first) }

        var addresses: [String] = []
        var current: UnsafeMutablePointer<addrinfo>? = first
        while let info = current {
            if info.pointee.ai_family == AF_INET || info.pointee.ai_family == AF_INET6 {
                var buffer = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                if getnameinfo(info.pointee.ai_addr,
                               info.pointee.ai_addrlen,
                               &buffer,
                               socklen_t(buffer.count),
                               nil,
                               0,
                               NI_NUMERICHOST) == 0 {
                    let address = String(cString: buffer)
                    if !addresses.contains(address) { addresses.append(address) }
                }
            }
            current = info.pointee.ai_next
        }

        resolverLock.lock()
        resolvedAddressCache[host] = addresses
        resolverLock.unlock()
        return addresses
    }

    private func overlayPortSupport(from sourceRoot: URL, to destinationRoot: URL) throws {
        guard let enumerator = fileManager.enumerator(
            at: sourceRoot,
            includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
            options: [.skipsHiddenFiles]) else {
            throw installerError("не удалось прочитать компоненты ARM64-порта")
        }

        let sourcePrefix = sourceRoot.standardizedFileURL.path + "/"
        for case let source as URL in enumerator {
            let values = try source.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            guard values.isSymbolicLink != true else {
                throw installerError("символические ссылки в ARM64-компонентах запрещены")
            }
            let sourcePath = source.standardizedFileURL.path
            guard sourcePath.hasPrefix(sourcePrefix) else {
                throw installerError("компонент ARM64 вышел за пределы каталога порта")
            }
            let relativePath = String(sourcePath.dropFirst(sourcePrefix.count))
            try validate(relativePath: relativePath)
            let destination = destinationRoot.appendingPathComponent(relativePath)
            if values.isDirectory == true {
                try fileManager.createDirectory(at: destination,
                                                withIntermediateDirectories: true)
            } else {
                try fileManager.createDirectory(
                    at: destination.deletingLastPathComponent(),
                    withIntermediateDirectories: true)
                if fileManager.fileExists(atPath: destination.path) {
                    try fileManager.removeItem(at: destination)
                }
                try fileManager.copyItem(at: source, to: destination)
            }
        }
    }

    private struct AdapterReceipt: Codable {
        let identity: String
        let client: String
    }

    private var bundledAdapterIdentity: String {
        "bundled-\(Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "264")"
    }

    private func compatibilityAdapters(client: String?, progress: (String) -> Void) -> [MCGLCompatibilityAdapter] {
        if let availableAdapters { return availableAdapters }
        do {
            if adapterStore == nil {
                let resources = bundledPatchToolsURL.deletingLastPathComponent()
                var runtimes: [String: String] = [:]
                for name in MCGLCompatibilityAdapter.runtimePaths {
                    runtimes[name] = try Self.sha256File(resources.appendingPathComponent(name))
                }
                let build = Int(Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "264") ?? 264
                let adapterCache = supportRootURL.appendingPathComponent("Compatibility/Adapters")
                let legacyCache = adapterCache.appendingPathComponent("core-17")
                    .appendingPathComponent(MCGLCompatibilityAdapters.channel(for: runtimes), isDirectory: true)
                var interfaces: [String: String]?
                var cache = legacyCache
                do {
                    let binding = try MCGLCompatibilityAdapter.runtimeInterfaces(in: resources, java: javaExecutableURL)
                    interfaces = binding
                    cache = adapterCache.appendingPathComponent("v2/core-17")
                        .appendingPathComponent(MCGLCompatibilityAdapters.channel(for: binding), isDirectory: true)
                } catch {
                    progress("Не удалось определить интерфейс библиотек. Проверка модуля по контрольным суммам файлов.")
                }
                adapterStore = MCGLCompatibilityAdapters(root: cache,
                    build: build, runtimes: runtimes, interfaces: interfaces, legacyRoot: interfaces != nil ? legacyCache : nil)
            }
            let result = adapterStore?.candidates(client: client, progress: progress) ?? []
            availableAdapters = result
            return result
        } catch {
            progress("Модуль совместимости: \(error.localizedDescription)")
            availableAdapters = []
            return []
        }
    }

    // Every attempt owns a disposable copy of the official inputs. A failed
    // downloaded module can never leave half-patched JARs for the next attempt.
    func prepareStagedClient(in gameRoot: URL, progress: (String) -> Void = { _ in }) throws {
        guard gameRoot.resolvingSymlinksInPath().standardizedFileURL !=
                gameDirectoryURL.resolvingSymlinksInPath().standardizedFileURL else {
            throw installerError("патчи разрешены только во временной папке обновления")
        }
        let original = gameRoot.appendingPathComponent("bin/mcgl.jar")
        let client = fileManager.fileExists(atPath: original.path) ? try Self.sha256File(original) : nil
        let modules = compatibilityAdapters(client: client, progress: progress)
        let choices: [MCGLCompatibilityAdapter?] = modules.map { Optional($0) } + [nil]
        preparedAdapter = nil
        var lastError: Error?
        for module in choices {
            let attempt = supportRootURL.appendingPathComponent(".adapter-attempt-\(UUID().uuidString)")
            try fileManager.createDirectory(at: attempt, withIntermediateDirectories: true)
            defer { try? fileManager.removeItem(at: attempt) }
            defer { activeAdapterToolsURL = nil; activeCompatibilityPack = nil }
            var prepared = false
            do {
                if let module {
                    progress("Подготовка модуля совместимости \(module.manifest.revision)…")
                    let archive = attempt.appendingPathComponent("tools.jar")
                    try module.archive.write(to: archive, options: .withoutOverwriting)
                    let tools = attempt.appendingPathComponent("PatchTools")
                    let bootstrap = bundledPatchToolsURL.path + ":" + bundledPatchToolsURL.appendingPathComponent("asm-debug-all.jar").path
                    _ = try runProcess(executable: javaExecutableURL, arguments: [
                        "-Xmx512m", "-cp", bootstrap, "MCGLAdapterArchive", archive.path, tools.path
                    ])
                    try fileManager.copyItem(at: bundledPatchToolsURL.appendingPathComponent("asm-debug-all.jar"),
                                             to: tools.appendingPathComponent("asm-debug-all.jar"))
                    activeAdapterToolsURL = tools
                }
                let staged = attempt.appendingPathComponent("client")
                try fileManager.createDirectory(at: staged.appendingPathComponent("bin"), withIntermediateDirectories: true)
                for path in ["bin/mcgl.jar", "bin/lwjgl_util.jar", "bin/lwjgl.jar", "bin/gson-2.8.5.jar", "Minecraft.jar"] {
                    let source = gameRoot.appendingPathComponent(path)
                    if fileManager.fileExists(atPath: source.path) {
                        try fileManager.copyItem(at: source, to: staged.appendingPathComponent(path))
                    }
                }
                try prepareClient(in: staged, progress: progress)
                prepared = true
                for path in ["bin/mcgl.jar", "bin/lwjgl_util.jar"] {
                    let source = staged.appendingPathComponent(path)
                    if fileManager.fileExists(atPath: source.path) {
                        let destination = gameRoot.appendingPathComponent(path)
                        try fileManager.removeItem(at: destination)
                        try fileManager.moveItem(at: source, to: destination)
                    }
                }
                if let client {
                    let receipt = AdapterReceipt(identity: module?.identity ?? bundledAdapterIdentity, client: client)
                    try JSONEncoder().encode(receipt).write(to: gameRoot.appendingPathComponent(".arm64-adapter.json"), options: .atomic)
                }
                preparedAdapter = module
                return
            } catch {
                if prepared { throw error }
                lastError = error
                if let module {
                    if let client { try? adapterStore?.reject(module, client: client) }
                    progress("Модуль \(module.manifest.revision) не подготовил клиент: \(error.localizedDescription)")
                    progress("Повторная подготовка с предыдущими инструментами совместимости…")
                }
            }
        }
        throw lastError ?? installerError("не удалось подготовить клиент")
    }

    // Only operates on a disposable staging tree. No installed files are applied
    // until normalization, all render patches and name restoration have succeeded.
    private func prepareClient(in gameRoot: URL, progress: (String) -> Void = { _ in }) throws {
        guard gameRoot.resolvingSymlinksInPath().standardizedFileURL !=
                gameDirectoryURL.resolvingSymlinksInPath().standardizedFileURL else {
            throw installerError("патчи разрешены только во временной папке обновления")
        }
        let gameJar = gameRoot.appendingPathComponent("bin/mcgl.jar")
        guard fileManager.fileExists(atPath: gameJar.path) else {
            try adaptLWJGL(in: gameRoot)
            return
        }
        let workURL = supportRootURL.appendingPathComponent(
            ".client-compatibility-\(UUID().uuidString)", isDirectory: true)
        try fileManager.createDirectory(at: workURL, withIntermediateDirectories: true)
        defer { try? fileManager.removeItem(at: workURL) }
        let original = workURL.appendingPathComponent("official.jar")
        let restored = workURL.appendingPathComponent("restored.jar")
        let asmJar = patchToolsURL.appendingPathComponent("asm-debug-all.jar")
        let classpath = patchToolsURL.path + ":" + asmJar.path
        try fileManager.moveItem(at: gameJar, to: original)
        defer { activeCompatibilityPack = nil }
        let requiresPack = try needsSignedPack(original, classpath: classpath)
        let packs = MCGLCompatibilityPacks(cache: supportRootURL.appendingPathComponent("Compatibility/core-17"),
                                           bundled: bundledPatchToolsURL.appendingPathComponent("client-profiles"),
                                           transport: packTransport)
        var compare: ((String, URL) throws -> Void)?
        if requiresPack {
            progress("Поиск подписанного пакета совместимости MCGL…")
            let client = try Self.sha256File(original)
            do {
                let pack = try packs.resolve(client: client) { candidate in
                    _ = try self.runProcess(executable: self.javaExecutableURL, arguments: [
                        "-cp", classpath, "MCGLCompatibilityPack", "verify", candidate.path, client
                    ])
                }
                activeCompatibilityPack = (pack, original, false)
                progress("Подпись и версия пакета совместимости проверены.")
            } catch {
                progress("Подписанный пакет недоступен. Проверка локальной совместимости MCGL…")
                do {
                    compare = try prepareLocalCompatibility(original: original, gameRoot: gameRoot,
                                                            work: workURL, classpath: classpath, packs: packs, progress: progress)
                } catch {
                    progress("Локальная совместимость MCGL: \(error.localizedDescription)")
                    throw Self.compatibilityUnavailable("эту версию MCGL не удалось адаптировать автоматически. Для неё потребуется пакет совместимости. Установленный клиент и настройки не изменены.")
                }
            }
        }
        do {
            _ = try runProcess(executable: javaExecutableURL, arguments: [
                "-cp", classpath, "MCGLClientCompatibility", "normalize", original.path, gameJar.path
            ])
            progress("Проверка структуры экрана загрузки и игрового окна…")
            try patchClient(in: gameRoot)
            progress("Подготовка графики и проверка команд рендера…")
            try adaptLWJGL(in: gameRoot, compare: compare)
            _ = try runProcess(executable: javaExecutableURL, arguments: [
                "-cp", classpath, "MCGLClientCompatibility", "restore", original.path, gameJar.path, restored.path
            ])
            _ = try runProcess(executable: javaExecutableURL, arguments: [
                "-cp", classpath + ":" + gameRoot.appendingPathComponent("bin/lwjgl.jar").path,
                "LWJGL3LinkageAudit", restored.path
            ])
            if requiresPack || activeAdapterToolsURL != nil {
                progress("Проверка совместимости с графическими библиотеками…")
                try verifyLocalClient(original: original, restored: restored, staged: gameRoot, classpath: classpath)
            }
            try fileManager.removeItem(at: gameJar)
            try fileManager.moveItem(at: restored, to: gameJar)
            if compare == nil {
                do { try rememberOfficialClient(original) }
                catch { progress("Не удалось сохранить эталон совместимости MCGL: \(error.localizedDescription)") }
            } else {
                progress("Локальная совместимость MCGL проверена.")
            }
        } catch {
            progress("Ошибка проверки MCGL: \(error.localizedDescription)")
            throw Self.compatibilityUnavailable("Автоматическая адаптация этой версии MCGL не прошла проверку. Подробности есть в журнале. Установленный клиент и настройки не изменены.")
        }
    }

    private var officialReference: URL {
        supportRootURL.appendingPathComponent("Compatibility/core-17/official-reference.jar")
    }

    private func needsSignedPack(_ original: URL, classpath: String) throws -> Bool {
        let probe = try runProcess(executable: javaExecutableURL, arguments: [
            "-cp", classpath, "MCGLClientCompatibility", "probe", original.path
        ], captureStandardOutput: true)
        return String(decoding: probe, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines) == "SIGNED_PACK_REQUIRED"
    }

    private func rememberOfficialClient(_ original: URL) throws {
        try fileManager.createDirectory(at: officialReference.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(contentsOf: original, options: .mappedIfSafe).write(to: officialReference, options: .atomic)
    }

    private func verifyLocalClient(original: URL, restored: URL, staged: URL, classpath: String) throws {
        let libraries = ["Minecraft.jar", "bin/gson-2.8.5.jar"].map { path in
            let candidate = staged.appendingPathComponent(path)
            return fileManager.fileExists(atPath: candidate.path) ? candidate : gameDirectoryURL.appendingPathComponent(path)
        }
        let metal = bundledPatchToolsURL.deletingLastPathComponent().appendingPathComponent("Bgfx/lwjgl.jar")
        var bindings = [staged.appendingPathComponent("bin/lwjgl.jar")]
        if fileManager.fileExists(atPath: metal.path) { bindings.append(metal) }
        for binding in bindings {
            _ = try runProcess(executable: javaExecutableURL, arguments: [
                "-Xmx1024m", "-cp", classpath, "ClientLinkageTest", original.path, restored.path,
                libraries[0].path, binding.path, libraries[1].path
            ])
        }
    }

    private func prepareLocalCompatibility(original: URL, gameRoot: URL, work: URL, classpath: String,
                                           packs: MCGLCompatibilityPacks, progress: (String) -> Void) throws -> (String, URL) throws -> Void {
        let referenceInfo = try? officialReference.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey, .isSymbolicLinkKey])
        guard referenceInfo?.isRegularFile == true, referenceInfo?.isSymbolicLink != true,
              (referenceInfo?.fileSize ?? Int.max) <= 32 * 1024 * 1024,
              fileManager.fileExists(atPath: patchToolsURL.appendingPathComponent("LocalCompatibility.class").path) else {
            throw installerError("для этой установки пока нет проверенного эталона")
        }
        let reference = work.appendingPathComponent("reference.jar")
        try fileManager.copyItem(at: officialReference, to: reference)
        let referenceSHA = try Self.sha256File(reference)
        let referencePack: URL?
        if try needsSignedPack(reference, classpath: classpath) {
            referencePack = try packs.cached(client: referenceSHA) { pack in
                _ = try self.runProcess(executable: self.javaExecutableURL, arguments: [
                    "-cp", classpath, "MCGLCompatibilityPack", "verify", pack.path, referenceSHA
                ])
            }
        } else {
            referencePack = nil
        }
        progress("Подготовка проверенного образца MCGL…")
        let old = work.appendingPathComponent("reference-client")
        let oldJar = old.appendingPathComponent("bin/mcgl.jar")
        let oldNormalized = work.appendingPathComponent("reference-normalized.jar")
        try fileManager.createDirectory(at: oldJar.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fileManager.copyItem(at: gameRoot.appendingPathComponent("bin/lwjgl.jar"),
                                 to: old.appendingPathComponent("bin/lwjgl.jar"))
        if let referencePack { activeCompatibilityPack = (referencePack, reference, false) }
        _ = try runProcess(executable: javaExecutableURL, arguments: [
            "-cp", classpath, "MCGLClientCompatibility", "normalize", reference.path, oldNormalized.path
        ])
        try fileManager.copyItem(at: oldNormalized, to: oldJar)
        try patchClient(in: old)
        try adaptLWJGL(in: old) { stage, jar in
            try self.fileManager.copyItem(at: jar, to: work.appendingPathComponent("reference-\(stage).jar"))
        }

        activeCompatibilityPack = nil
        guard try original.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? Int.max <= 32 * 1024 * 1024 else {
            throw installerError("официальный клиент слишком велик для локальной проверки")
        }
        progress("Сопоставление классов и методов новой версии MCGL…")
        _ = try runProcess(executable: javaExecutableURL, arguments: [
            "-Xmx1024m", "-cp", classpath, "LocalCompatibility", original.path, work.path, oldNormalized.path
        ])
        let client = try Self.sha256File(original)
        let mapping = work.appendingPathComponent("mapping.tsv")
        let guards = patchToolsURL.appendingPathComponent("compatibility-guards.txt")
        var aliases = Set<String>()
        let compare: (String, URL) throws -> Void = { stage, candidate in
            // Derive aliases under the reference's authenticated guard IDs.
            self.activeCompatibilityPack = referencePack.map { ($0, reference, false) }
            let report = work.appendingPathComponent("aliases-\(stage).tsv")
            _ = try self.runProcess(executable: self.javaExecutableURL, arguments: [
                "-Xmx1024m", "-cp", classpath, "GuardDelta",
                work.appendingPathComponent("reference-\(stage).jar").path,
                candidate.path, guards.path, report.path
            ])
            aliases.formUnion(try String(contentsOf: report, encoding: .utf8).split(separator: "\n").map(String.init))
            let combined = work.appendingPathComponent("checked-aliases.tsv")
            try aliases.sorted().joined(separator: "\n").write(to: combined, atomically: true, encoding: .utf8)
            let payload = work.appendingPathComponent("local-\(stage).zip")
            self.activeCompatibilityPack = nil
            _ = try self.runProcess(executable: self.javaExecutableURL, arguments: [
                "-cp", classpath, "CreateCompatibilityPack", client, mapping.path, combined.path, payload.path
            ])
            self.activeCompatibilityPack = (payload, original, true)
        }
        try compare("normalized", work.appendingPathComponent("normalized.jar"))
        return compare
    }

    private func patchClient(in gameRoot: URL) throws {
        let gameJar = gameRoot.appendingPathComponent("bin/mcgl.jar")
        let arm64PatchClass = patchToolsURL.appendingPathComponent("ClassBytePatch.class")
        let fullscreenPatchClass = patchToolsURL.appendingPathComponent("PatchMCGLFullscreen.class")
        let performancePatchClass = patchToolsURL.appendingPathComponent("PatchMCGLPerformance.class")
        let asmJar = patchToolsURL.appendingPathComponent("asm-debug-all.jar")
        guard fileManager.fileExists(atPath: gameJar.path),
              fileManager.fileExists(atPath: arm64PatchClass.path),
              fileManager.fileExists(atPath: fullscreenPatchClass.path),
              fileManager.fileExists(atPath: performancePatchClass.path),
              fileManager.fileExists(atPath: asmJar.path) else {
            throw installerError("не найдены файлы ARM64/fullscreen-патчей")
        }

        let workURL = supportRootURL
            .appendingPathComponent(".patching-\(UUID().uuidString)", isDirectory: true)
        let inputClass = workURL.appendingPathComponent("Minecraft.input.class")
        let stagedRoot = workURL.appendingPathComponent("staged", isDirectory: true)
        let outputClass = stagedRoot
            .appendingPathComponent("net/minecraft/client/Minecraft.class")
        try fileManager.createDirectory(at: outputClass.deletingLastPathComponent(),
                                        withIntermediateDirectories: true)
        defer { try? fileManager.removeItem(at: workURL) }

        let classData = try runProcess(
            executable: URL(fileURLWithPath: "/usr/bin/unzip"),
            arguments: ["-p", gameJar.path, "net/minecraft/client/Minecraft.class"],
            captureStandardOutput: true)
        guard !classData.isEmpty else {
            throw installerError("класс Minecraft не найден в официальном mcgl.jar")
        }
        try classData.write(to: inputClass, options: .atomic)

        // The direct Cocoa launcher from 1.0.0 requires this base patch: it
        // removes the legacy AWT loading-screen calls and prevents the game
        // from replacing the already-created standalone LWJGL Display.  The
        // fullscreen transform is intentionally applied only after it.
        _ = try runProcess(
            executable: javaExecutableURL,
            arguments: [
                "-cp", patchToolsURL.path + ":" + asmJar.path,
                "ClassBytePatch", inputClass.path
            ])
        _ = try runProcess(
            executable: javaExecutableURL,
            arguments: [
                "-cp", patchToolsURL.path + ":" + asmJar.path,
                "PatchMCGLFullscreen", inputClass.path, outputClass.path
            ])
        _ = try runProcess(
            executable: jarExecutableURL,
            arguments: [
                "uf", gameJar.path,
                "-C", stagedRoot.path,
                "net/minecraft/client/Minecraft.class"
            ])
        let optimizedJar = gameRoot.appendingPathComponent("bin/mcgl.optimized.jar")
        _ = try runProcess(
            executable: javaExecutableURL,
            arguments: [
                "-Djava.awt.headless=true", "-cp",
                patchToolsURL.path + ":" + asmJar.path + ":" +
                    gameRoot.appendingPathComponent("bin/*").path + ":" +
                    gameDirectoryURL.appendingPathComponent("bin/*").path,
                "PatchMCGLPerformance", gameJar.path, optimizedJar.path
            ])
        try fileManager.removeItem(at: gameJar)
        try fileManager.moveItem(at: optimizedJar, to: gameJar)
    }

    private func adaptLWJGL(in gameRoot: URL, compare: ((String, URL) throws -> Void)? = nil) throws {
        let asmJar = patchToolsURL.appendingPathComponent("asm-debug-all.jar")
        for tool in ["PatchMCGLLwjgl3.class", "LWJGL3LinkageAudit.class", "PatchMCGLRenderer.class", "PatchMCGLChunks.class", "PatchMCGLGame.class", "render-commands.txt"] {
            guard fileManager.fileExists(atPath: patchToolsURL.appendingPathComponent(tool).path) else {
                throw installerError("не найден инструмент совместимости LWJGL3: \(tool)")
            }
        }
        let toolClasspath = patchToolsURL.path + ":" + asmJar.path
        let bindingClasspath = toolClasspath + ":" +
            gameRoot.appendingPathComponent("bin/lwjgl.jar").path
        for name in ["mcgl", "lwjgl_util"] {
            let input = gameRoot.appendingPathComponent("bin/\(name).jar")
            guard fileManager.fileExists(atPath: input.path) else { continue }
            let output = gameRoot.appendingPathComponent("bin/\(name).lwjgl3.jar")
            _ = try runProcess(executable: javaExecutableURL, arguments: [
                "-cp", toolClasspath, "PatchMCGLLwjgl3", input.path, output.path
            ])
            let rendered = gameRoot.appendingPathComponent("bin/\(name).renderer.jar")
            _ = try runProcess(executable: javaExecutableURL, arguments: [
                "-cp", toolClasspath, "PatchMCGLRenderer", output.path, rendered.path,
                patchToolsURL.appendingPathComponent("render-commands.txt").path
            ])
            var adapted = rendered
            if name == "mcgl" {
                try compare?("rendered", rendered)
                let chunks = gameRoot.appendingPathComponent("bin/\(name).chunks.jar")
                _ = try runProcess(executable: javaExecutableURL, arguments: [
                    "-cp", toolClasspath, "PatchMCGLChunks", rendered.path, chunks.path
                ])
                try compare?("chunks", chunks)
                adapted = chunks
            }
            let game = gameRoot.appendingPathComponent("bin/\(name).game-core.jar")
            _ = try runProcess(executable: javaExecutableURL, arguments: [
                "-cp", toolClasspath, "PatchMCGLGame", adapted.path, game.path,
                patchToolsURL.appendingPathComponent("render-commands.txt").path,
                "--original-chunks"
            ])
            // Reject unknown binding signatures before applying staged files.
            _ = try runProcess(executable: javaExecutableURL, arguments: [
                "-cp", bindingClasspath, "LWJGL3LinkageAudit", game.path
            ])
            try fileManager.removeItem(at: input)
            try fileManager.removeItem(at: output)
            if adapted != rendered { try fileManager.removeItem(at: rendered) }
            try fileManager.removeItem(at: adapted)
            try fileManager.moveItem(at: game, to: input)
        }
    }

    @discardableResult
    private func runProcess(executable: URL,
                            arguments: [String],
                            captureStandardOutput: Bool = false) throws -> Data {
        let process = Process()
        process.executableURL = executable
        if executable.standardizedFileURL == javaExecutableURL.standardizedFileURL,
           let selected = activeCompatibilityPack {
            let property = selected.local ? "local" : "pack"
            process.arguments = ["-Dmcgl.compat.\(property)=\(selected.pack.path)",
                                 "-Dmcgl.compat.official=\(selected.official.path)"] + arguments
        } else { process.arguments = arguments }
        let output = Pipe()
        process.standardOutput = output
        process.standardError = captureStandardOutput ? FileHandle.nullDevice : output
        try process.run()
        let outputData = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            let detail = String(data: outputData, encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if detail?.contains("MCGL_UNSUPPORTED_CLIENT:") == true {
                throw installerError("официальный клиент MCGL изменился и пока не поддерживается этой версией ARM64-лаунчера. Требуется обновление лаунчера; установленный клиент и настройки не изменены.")
            }
            throw installerError(detail?.isEmpty == false
                ? detail!
                : "вспомогательный процесс завершился с кодом \(process.terminationStatus)")
        }
        return captureStandardOutput ? outputData : Data()
    }

    private func validate(relativePath: String) throws {
        guard !relativePath.isEmpty,
              !relativePath.hasPrefix("/"),
              !relativePath.contains("\\") else {
            throw installerError("небезопасный путь в manifest: \(relativePath)")
        }
        let components = relativePath.split(separator: "/", omittingEmptySubsequences: false)
        guard !components.contains(where: { $0.isEmpty || $0 == "." || $0 == ".." }) else {
            throw installerError("небезопасный путь в manifest: \(relativePath)")
        }
    }

    private func firstMD5(in text: String) -> String? {
        for token in text.split(whereSeparator: { $0.isWhitespace }) {
            let value = String(token).lowercased()
            if value.count == 32 && value.allSatisfy({ $0.isHexDigit }) {
                return value
            }
        }
        return nil
    }

    private func md5(_ data: Data) -> String {
        Insecure.MD5.hash(data: data)
            .map { String(format: "%02x", $0) }
            .joined()
    }

    private func installerError(_ description: String) -> NSError {
        NSError(domain: "MCGLBootstrapInstaller", code: 1,
                userInfo: [NSLocalizedDescriptionKey: description])
    }
}

/// Compatibility delivery is independent of application releases. Payloads are
/// authenticated here and parsed/validated again by the Java patch tools.
final class MCGLCompatibilityPacks {
    static let publisherKey = "6bd7980e19d22ca3a68b0af6810fe06df4f6cd4d2f0e2d33291db276860e3c6e"
    static let limit = 8 * 1024 * 1024
    static let endpoint = URL(string: "https://raw.githubusercontent.com/prilepv/mcgl-arm64/compatibility/v1/core-17/")!
    private let cache: URL
    private let base: URL
    private let bundled: URL?
    private let transport: ((URL) throws -> Data)?

    init(cache: URL, base: URL = endpoint, bundled: URL? = nil, transport: ((URL) throws -> Data)? = nil) {
        self.cache = cache; self.base = base; self.bundled = bundled; self.transport = transport
    }

    static func failure(_ text: String) -> NSError {
        NSError(domain: "MinecraftGalaxyARM64.CompatibilityPack", code: 1,
                userInfo: [NSLocalizedDescriptionKey: text])
    }

    static func validateEnvelope(_ data: Data) throws {
        guard data.count > 72, data.count <= limit, data.prefix(8) == Data("MCGLPK1\n".utf8) else {
            throw failure("Некорректный размер или формат пакета совместимости.")
        }
        let raw = stride(from: 0, to: publisherKey.count, by: 2).map { offset -> UInt8 in
            let start = publisherKey.index(publisherKey.startIndex, offsetBy: offset)
            return UInt8(publisherKey[start..<publisherKey.index(start, offsetBy: 2)], radix: 16)!
        }
        let key = try Curve25519.Signing.PublicKey(rawRepresentation: Data(raw))
        guard key.isValidSignature(data.subdata(in: 8..<72), for: data.dropFirst(72)) else {
            throw failure("Подпись издателя пакета совместимости не прошла проверку.")
        }
    }

    func cached(client: String, verifyPayload: (URL) throws -> Void) throws -> URL {
        guard client.count == 64, client.allSatisfy({ "0123456789abcdef".contains($0) }) else {
            throw Self.failure("Некорректный идентификатор пакета.")
        }
        // A fresh installation can start with a bundled signed reference. Apply
        // the same envelope and client-specific Java checks as for downloads.
        if let bundled {
            let seed = bundled.appendingPathComponent(client + ".pack")
            if let verified = try? checked(seed, verifyPayload: verifyPayload) { return verified }
        }
        return try checked(cache.appendingPathComponent(client + ".pack"), verifyPayload: verifyPayload)
    }

    private func checked(_ target: URL, verifyPayload: (URL) throws -> Void) throws -> URL {
        let size = try target.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey, .isSymbolicLinkKey])
        guard size.isRegularFile == true, size.isSymbolicLink != true, (size.fileSize ?? Int.max) <= Self.limit else {
            throw Self.failure("Некорректный файл кэша совместимости.")
        }
        try Self.validateEnvelope(Data(contentsOf: target))
        try verifyPayload(target)
        return target
    }

    func resolve(client: String, verifyPayload: (URL) throws -> Void) throws -> URL {
        guard client.count == 64, client.allSatisfy({ "0123456789abcdef".contains($0) }), base.scheme == "https" else {
            throw Self.failure("Некорректный адрес или идентификатор пакета.")
        }
        if let verified = try? cached(client: client, verifyPayload: verifyPayload) { return verified }
        let fm = FileManager.default, target = cache.appendingPathComponent(client + ".pack")
        let url = base.appendingPathComponent(client + ".pack")
        let data = try transport?(url) ?? BoundedPackRequest.fetch(url)
        try Self.validateEnvelope(data)
        try fm.createDirectory(at: cache, withIntermediateDirectories: true)
        let candidate = cache.appendingPathComponent(".candidate-\(UUID().uuidString).pack")
        try data.write(to: candidate, options: .withoutOverwriting)
        defer { try? fm.removeItem(at: candidate) }
        try verifyPayload(candidate)
        // Retain the authenticated bytes, not a second read of a mutable temp file.
        try data.write(to: target, options: .atomic)
        return target
    }
}

/// Serial URLSession delegate caps both declared and streamed response sizes.
final class BoundedPackRequest: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private var data = Data()
    private var failure: Error?
    private var accepted = false
    struct NotPublished: LocalizedError {
        var errorDescription: String? { "Обновление пока не опубликовано." }
    }
    private let finished = DispatchSemaphore(value: 0)
    private let lock = NSLock()
    private var outcome: Result<Data, Error>?

    private let limit: Int
    private init(limit: Int) { self.limit = limit; super.init() }

    static func fetch(_ url: URL, limit: Int = MCGLCompatibilityPacks.limit) throws -> Data {
        let delegate = BoundedPackRequest(limit: limit)
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 15; config.timeoutIntervalForResource = 20
        let queue = OperationQueue(); queue.maxConcurrentOperationCount = 1
        let session = URLSession(configuration: config, delegate: delegate, delegateQueue: queue)
        defer { session.invalidateAndCancel() }
        var request = URLRequest(url: url)
        request.setValue("MCGL-ARM64-Compatibility/1", forHTTPHeaderField: "User-Agent")
        session.dataTask(with: request).resume()
        guard delegate.finished.wait(timeout: .now() + 25) == .success else {
            throw MCGLCompatibilityPacks.failure("Истекло время загрузки пакета совместимости.")
        }
        delegate.lock.lock(); let result = delegate.outcome!; delegate.lock.unlock()
        return try result.get()
    }
    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        if (response as? HTTPURLResponse)?.statusCode == 404, response.url?.scheme == "https" {
            failure = NotPublished()
            completionHandler(.cancel)
            return
        }
        guard let http = response as? HTTPURLResponse, http.statusCode == 200,
              response.url?.scheme == "https", response.expectedContentLength <= limit else {
            failure = MCGLCompatibilityPacks.failure("Пакет совместимости недоступен или превышает допустимый размер.")
            completionHandler(.cancel); return
        }
        accepted = true; completionHandler(.allow)
    }
    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive chunk: Data) {
        guard chunk.count <= limit - data.count else {
            failure = MCGLCompatibilityPacks.failure("Пакет совместимости превышает допустимый размер.")
            dataTask.cancel(); return
        }
        data.append(chunk)
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        lock.lock()
        if let issue = failure ?? error { outcome = .failure(issue) }
        else if accepted { outcome = .success(data) }
        else { outcome = .failure(MCGLCompatibilityPacks.failure("Некорректный ответ сервера пакетов.")) }
        lock.unlock(); finished.signal()
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(request.url?.scheme == "https" ? request : nil)
    }
}
