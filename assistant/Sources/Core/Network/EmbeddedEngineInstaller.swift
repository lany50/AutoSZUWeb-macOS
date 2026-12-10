import CryptoKit
import Darwin
import Foundation

enum EmbeddedEngineInstaller {
    /// All replacements happen under the host's own engine directory. The original AutoSZUWeb app,
    /// shared credentials and LaunchAgents are outside this tree.
    static func install(binary: URL, frameworks: URL, into root: URL) throws {
        let fm = FileManager.default
        let names = try fm.contentsOfDirectory(atPath: frameworks.path).filter { $0.hasSuffix(".dylib") }.sorted()
        guard ["libcurl.4.dylib", "libssl.3.dylib", "libcrypto.3.dylib"].allSatisfy(names.contains),
              fm.isReadableFile(atPath: binary.path) else { throw CocoaError(.fileReadCorruptFile) }
        func digest(_ binary: URL, _ libs: URL) throws -> String {
            var hash = SHA256()
            for (name, url) in [("AutoSZUWeb", binary)] + names.map({ ($0, libs.appendingPathComponent($0)) }) {
                let bytes = try Data(contentsOf: url, options: .mappedIfSafe)
                guard !bytes.isEmpty else { throw CocoaError(.fileReadCorruptFile) }
                hash.update(data: Data(name.utf8))
                hash.update(data: Data(SHA256.hash(data: bytes)))
            }
            return hash.finalize().map { String(format: "%02x", $0) }.joined()
        }
        let revision = try digest(binary, frameworks)
        let executable = "Contents/MacOS/AutoSZUWeb", libraries = "Contents/Frameworks", marker = ".installed-revision"
        if fm.isExecutableFile(atPath: root.appendingPathComponent(executable).path),
           (try? String(contentsOf: root.appendingPathComponent(marker), encoding: .utf8)) == revision,
           (try? digest(root.appendingPathComponent(executable), root.appendingPathComponent(libraries))) == revision { return }
        let stage = root.deletingLastPathComponent().appendingPathComponent(".campus-engine-\(UUID().uuidString)")
        try fm.createDirectory(at: stage, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: stage) }
        let exe = stage.appendingPathComponent(executable), libs = stage.appendingPathComponent(libraries)
        try fm.createDirectory(at: exe.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fm.createDirectory(at: libs, withIntermediateDirectories: true)
        try fm.copyItem(at: binary, to: exe)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: exe.path)
        for name in names { try fm.copyItem(at: frameworks.appendingPathComponent(name), to: libs.appendingPathComponent(name)) }
        guard try digest(exe, libs) == revision else { throw CocoaError(.fileReadCorruptFile) }
        try revision.write(to: stage.appendingPathComponent(marker), atomically: true, encoding: .utf8)
        if fm.fileExists(atPath: root.path) {
            guard renameatx_np(AT_FDCWD, stage.path, AT_FDCWD, root.path, UInt32(RENAME_SWAP)) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
        } else { try fm.moveItem(at: stage, to: root) }
    }
}
