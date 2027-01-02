import Foundation

/// Check installation metadata without launching a user-controlled executable at startup.
enum ClaudeCodeVersion {
    static func supportsInterrupt(home: URL, alreadyConfigured: Bool) -> Bool {
        var directories = [home.appendingPathComponent(".local/bin")]
        if home == FileManager.default.homeDirectoryForCurrentUser {
            let path = ProcessInfo.processInfo.environment["PATH"] ?? ""
            directories += (path.split(separator: ":").map(String.init) + ["/opt/homebrew/bin", "/usr/local/bin"])
                .filter { $0.hasPrefix("/") }.map { URL(fileURLWithPath: $0) }
        }
        for directory in directories {
            let launcher = directory.appendingPathComponent("claude")
            guard FileManager.default.fileExists(atPath: launcher.path),
                  let version = version(of: launcher.resolvingSymlinksInPath()) else { continue }
            return version.compare("2.1.335", options: .numeric) != .orderedAscending
        }
        // Keep existing hooks through a temporarily unavailable or custom installation.
        return alreadyConfigured
    }

    private static func version(of executable: URL) -> String? {
        // Native installers link to versions/<version>. Homebrew links into a versioned cask directory.
        let directory = executable.deletingLastPathComponent()
        let semver = /[0-9]+\.[0-9]+\.[0-9]+/
        if directory.lastPathComponent == "versions", executable.lastPathComponent.wholeMatch(of: semver) != nil {
            return executable.lastPathComponent
        }
        if directory.deletingLastPathComponent().lastPathComponent.hasPrefix("claude-code"),
           directory.lastPathComponent.wholeMatch(of: semver) != nil {
            return directory.lastPathComponent
        }
        struct Package: Decodable { let name: String; let version: String }
        guard let data = try? Data(contentsOf: directory.appendingPathComponent("package.json")),
              let package = try? JSONDecoder().decode(Package.self, from: data),
              package.name == "@anthropic-ai/claude-code", package.version.wholeMatch(of: semver) != nil else { return nil }
        return package.version
    }
}
