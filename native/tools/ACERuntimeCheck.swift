// swiftc -O native/{ACERuntime,tools/ACERuntimeCheck}.swift -o /tmp/ACERuntimeCheck
// Offline by default. --fetch retrieves only the two tools into a new temp folder.
import Foundation

@main struct ACERuntimeCheck {
    static func main() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appending(path: UUID().uuidString)
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: root) }

        if let existing = ACERuntime.executable(in: root) {
            let reused = try await ACERuntime.prepare(in: root)
            precondition(existing == reused)
            let original = ["ACEMUSIC_PYTHON": "existing"]
            var env = original
            ACERuntime.configure(&env, for: reused, in: root)
            precondition(env == original)
        }
        let contents = try fm.contentsOfDirectory(atPath: root.path)
        precondition(contents.isEmpty)

        let external = root.appending(path: "outside")
        let unknown = root.appending(path: "acemusic")
        try Data("another version".utf8).write(to: unknown)
        precondition(!ACERuntime.supportsLiveSampler(unknown))
        precondition(!ACERuntime.supportsLiveSampler(root))
        let isolated = root.appending(path: "test")
        try fm.createDirectory(at: isolated, withIntermediateDirectories: false)
        try fm.createDirectory(at: external, withIntermediateDirectories: false)
        try fm.createSymbolicLink(at: isolated.appending(path: "Runtime"), withDestinationURL: external)
        do {
            _ = try await ACERuntime.installManaged(in: isolated)
            fatalError("Followed a redirected runtime folder")
        } catch { precondition(error.localizedDescription.contains("未覆盖")) }
        let redirected = try fm.contentsOfDirectory(atPath: external.path)
        precondition(redirected.isEmpty)

        let tools = root.appending(path: "Runtime/ACE-0.3.2-arm64")
        try fm.createDirectory(at: tools, withIntermediateDirectories: true)
        let tool = tools.appending(path: "acemusic")
        let custom = Data("keep me".utf8)
        try custom.write(to: tool, options: .withoutOverwriting)
        do {
            _ = try await ACERuntime.installManaged(in: root)
            fatalError("Replaced an unrelated file")
        } catch { precondition(error.localizedDescription.contains("未覆盖")) }
        let unchanged = try Data(contentsOf: tool)
        precondition(unchanged == custom)
        print("Reused existing tools when available. Refused redirected folders and conflicting files.")

        if CommandLine.arguments.contains("--fetch") {
            let clean = root.appending(path: "Clean Mac")
            let cli = try await ACERuntime.installManaged(in: clean)
            let again = try await ACERuntime.installManaged(in: clean)
            precondition(again == cli && fm.isExecutableFile(atPath: cli.path))
            var env = ["ACEMUSIC_PYTHON": "existing", "CONDA_PREFIX": "ignore"]
            ACERuntime.configure(&env, for: cli, in: clean)
            precondition(env["ACEMUSIC_PYTHON"] == nil && env["CONDA_PREFIX"] == nil)
            precondition(fm.isExecutableFile(atPath: env["ACEMUSIC_UV"]!))
            precondition(env.values.allSatisfy { $0.hasPrefix(clean.path + "/") })
            print("Pinned ACE and uv tools installed and rechecked in isolation. No models or Python packages fetched.")
        }
    }
}
