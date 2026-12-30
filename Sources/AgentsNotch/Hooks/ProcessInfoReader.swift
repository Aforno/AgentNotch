import Darwin
import Foundation

/// Reads another process's identity through libproc and sysctl.
enum ProcessInfoReader {
    /// The hook's agent, past any short-lived `$SHELL -c` wrapper (Cursor),
    /// plus the terminal hints from the hook's environment.
    static func origin(parentPID: Int32, environment: [String: String]) -> AgentOrigin? {
        var pid = parentPID
        var resolved = bsdInfo(pid)
        for _ in 0..<2 {
            guard let info = resolved, ["sh", "bash", "zsh", "dash", "fish", "ksh"].contains(command(info)),
                  info.pbi_ppid > 1 else { break }
            pid = Int32(info.pbi_ppid)
            resolved = bsdInfo(pid)
        }
        let program = environment["TERM_PROGRAM"]?.nonEmpty
        let tmuxSocket = environment["TMUX"]?.split(separator: ",", maxSplits: 1).first.map(String.init)?.nonEmpty
        let startedAt = resolved.map { Date(timeIntervalSince1970: TimeInterval($0.pbi_start_tvsec) + TimeInterval($0.pbi_start_tvusec) / 1e6) }
        let origin = AgentOrigin(
            bundleIdentifier: environment["AGENTS_NOTCH_BUNDLE_IDENTIFIER"]?.nonEmpty
                ?? environment["__CFBundleIdentifier"]?.nonEmpty
                ?? program.flatMap { AgentOrigin.terminalPrograms[$0.lowercased()] },
            processIdentifier: pid > 0 ? pid : nil, processStartedAt: startedAt, terminalProgram: program,
            terminalSessionIdentifier: ["TERM_SESSION_ID", "ITERM_SESSION_ID", "WEZTERM_PANE", "KITTY_WINDOW_ID"]
                .lazy.compactMap { environment[$0]?.nonEmpty }.first,
            tmuxPane: environment["TMUX_PANE"]?.nonEmpty, tmuxSocket: tmuxSocket,
            kittyListenOn: environment["KITTY_LISTEN_ON"]?.nonEmpty,
            tty: environment["TTY"]?.nonEmpty ?? resolved.flatMap { ttyPath($0.e_tdev) }
        )
        return origin == AgentOrigin() ? nil : origin
    }

    static func startedAt(_ pid: Int32) -> Date? {
        bsdInfo(pid).map { Date(timeIntervalSince1970: TimeInterval($0.pbi_start_tvsec) + TimeInterval($0.pbi_start_tvusec) / 1e6) }
    }

    /// The process's argv, or nil when it is gone or unreadable.
    static func arguments(_ pid: Int32) -> [String]? {
        var mib = [CTL_KERN, KERN_PROCARGS2, pid]; var size = 0
        guard pid > 0, sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > 4 else { return nil }
        var buffer = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, 3, &buffer, &size, nil, 0) == 0 else { return nil }
        let argc = buffer.withUnsafeBytes { Int($0.loadUnaligned(as: Int32.self)) }
        let strings = buffer[4..<size].split(separator: 0).map { String(decoding: $0, as: UTF8.self) }
        return Array(strings.dropFirst().prefix(argc))
    }

    private static func ttyPath(_ device: UInt32) -> String? {
        guard device != 0, device != .max, let name = devname(dev_t(device), S_IFCHR) else { return nil }
        return "/dev/" + String(cString: name)
    }

    private static func command(_ info: proc_bsdinfo) -> String {
        withUnsafeBytes(of: info.pbi_comm) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
    }

    private static func bsdInfo(_ pid: Int32) -> proc_bsdinfo? {
        var info = proc_bsdinfo(); let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        return pid > 0 && proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size ? info : nil
    }
}
