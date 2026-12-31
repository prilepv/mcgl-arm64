import CryptoKit
import Foundation

@main
struct InstallerManifestTest {
    static func main() throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent("mcgl-manifest-test-\(UUID())")
        let profile = root.appendingPathComponent("profile")
        let support = root.appendingPathComponent("PortSupport")
        try files.createDirectory(at: profile.appendingPathComponent("bin"), withIntermediateDirectories: true)
        defer { try? files.removeItem(at: root) }
        try files.createDirectory(at: support, withIntermediateDirectories: true)
        let installer = MCGLInstaller(supportRootURL: root, gameDirectoryURL: profile,
            portSupportURL: support, patchToolsURL: support, javaExecutableURL: support, jarExecutableURL: support)

        let manifest = Data("\(String(repeating: "a", count: 32))  ./bin/mcgl.jar\n".utf8)
        let newer = Data("\(String(repeating: "b", count: 32))  ./bin/mcgl.jar\n".utf8)
        func version(for manifest: Data) -> Data {
            let checksum = Insecure.MD5.hash(data: manifest).map { String(format: "%02x", $0) }.joined()
            return Data("\(checksum)  update.lst\n".utf8)
        }
        for path in ["Minecraft.jar", "bin/mcgl.jar", "bin/lwjgl_util.jar", ".arm64-port-version"] {
            try Data("fixture".utf8).write(to: profile.appendingPathComponent(path))
        }
        try manifest.write(to: profile.appendingPathComponent("update_f.lst"))
        try version(for: manifest).write(to: profile.appendingPathComponent("version.md5"))
        let forbidden = MCGLInstaller.MirrorHTTPError(status: 403, path: "version.md5")
        func blocked(_ path: String, _ mirror: URL) throws -> Data {
            if path == "version.md5" { throw forbidden }
            return mirror.host == "f1.mcgl.ru" ? newer : manifest
        }
        func rejects(_ fetch: (String, URL) throws -> Data) {
            do {
                _ = try installer.fetchVerifiedManifest(progress: { _ in }, fetch: fetch)
                preconditionFailure("An unverified manifest was accepted")
            } catch {}
        }
        rejects(blocked) // Matching local files alone are insufficient.
        try installer.recordSavedClient()
        let (saved, savedVersion, mirrorOrder) = try installer.fetchVerifiedManifest(progress: { _ in }, fetch: blocked)
        precondition(saved == manifest && savedVersion == version(for: manifest) && mirrorOrder.first?.host == "f3.mcgl.ru")
        let (fresh, freshVersion, freshOrder) = try installer.fetchVerifiedManifest(progress: { _ in }, fetch: { path, mirror in
            if mirror.host != "f2.mcgl.ru" { return try blocked(path, mirror) }
            return path == "version.md5" ? version(for: newer) : newer
        })
        precondition(fresh == newer && freshVersion == version(for: newer) && freshOrder.first?.host == "f2.mcgl.ru")
        rejects { path, _ in path == "version.md5" ? version(for: newer) : manifest }
        try Data("modified".utf8).write(to: profile.appendingPathComponent("bin/mcgl.jar"))
        rejects(blocked)
        print("INSTALLER_MANIFEST_PASS denied version, verified cache, fresh mirror priority, hash mismatch, damaged receipt")
    }
}
