// From native/: swiftc -O ACERuntime.swift MagentaRuntime.swift tools/MagentaRuntimeCheck.swift -o /tmp/MagentaRuntimeCheck
// Run from native/. --fetch tests a clean install with no model downloads or audio.
import Foundation

@main struct MagentaRuntimeCheck {
    static func main() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appending(path: "Magenta test " + UUID().uuidString)
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: root) }
        let manifest = URL(fileURLWithPath: fm.currentDirectoryPath).appending(path: "Resources/Magenta/requirements.txt")
        let empty = root.appending(path: "empty")
        try Data().write(to: empty, options: .withoutOverwriting)
        func prepare(_ base: URL, _ file: URL) async throws -> URL {
            try await MagentaRuntime.prepare(in: base, requirements: file) { print($0) }
        }
        let clean = root.appending(path: "Fresh Mac")
        do {
            _ = try await prepare(clean, empty)
            fatalError("accepted an altered lock file")
        } catch { precondition(error.localizedDescription.contains("清单")) }
        precondition(!fm.fileExists(atPath: clean.path))
        let cancelled = Task { () -> URL in
            withUnsafeCurrentTask { $0?.cancel() }
            return try await prepare(clean, manifest)
        }
        do { _ = try await cancelled.value; fatalError("ignored cancellation") }
        catch is CancellationError {}
        precondition(!fm.fileExists(atPath: clean.path))

        let blocked = root.appending(path: "Blocked")
        let target = blocked.appending(path: "Runtime/" + MagentaRuntime.name)
        let outside = root.appending(path: "Outside")
        try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fm.createDirectory(at: outside, withIntermediateDirectories: false)
        try fm.createSymbolicLink(at: target, withDestinationURL: outside)
        do {
            _ = try await prepare(blocked, manifest)
            fatalError("followed a redirected runtime directory")
        } catch { precondition(error.localizedDescription.contains("未覆盖")) }
        let redirected = try fm.contentsOfDirectory(atPath: outside.path)
        precondition(redirected.isEmpty)
        print("Refused untrusted lock, cancellation and redirected folders.")
        if CommandLine.arguments.contains("--fetch") {
            let first = try await prepare(clean, manifest)
            let second = try await prepare(clean, manifest)
            precondition(first == second && fm.isExecutableFile(atPath: first.path))
            let runtime = clean.appending(path: "Runtime/" + MagentaRuntime.name)
            let items = Set(try fm.contentsOfDirectory(atPath: runtime.path))
            precondition(items == Set(["uv", "python", "env"]))
            let redirectedRoot = root.appending(path: "Other Mac")
            let other = redirectedRoot.appending(path: "Runtime/" + MagentaRuntime.name)
            try fm.createDirectory(at: other, withIntermediateDirectories: true)
            try fm.copyItem(at: runtime.appending(path: "uv"), to: other.appending(path: "uv"))
            try fm.createSymbolicLink(at: other.appending(path: "env"), withDestinationURL: outside)
            do {
                _ = try await prepare(redirectedRoot, manifest)
                fatalError("accepted a redirected venv")
            } catch { precondition(error.localizedDescription.contains("未覆盖")) }
            print("Locked Python and Metal packages installed, verified, reused offline and isolated from ACE.")
        }
    }
}
