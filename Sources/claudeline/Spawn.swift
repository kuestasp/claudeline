import Foundation

// Foundation's Process starts children in their own process group. A child in a background
// group that touches the terminal (a login prompt, an editor) gets stopped by SIGTTIN/SIGTTOU
// and hangs. Interactive children are spawned here with posix_spawn instead, so they stay in
// the terminal's foreground group.

/// Starts `exe` in the foreground process group. `stdinFD` / `stdoutFD`, when given, replace stdin
/// and stdout+stderr. Ctrl-C reaches the child normally; claudeline ignores it while waiting.
/// `ownGroup` starts it as leader of a new process group instead, so the caller can `kill(-pid, …)` the whole tree.
func spawnForeground(_ exe: String, _ args: [String], env: [String: String]? = nil,
                     stdinFD: Int32? = nil, stdoutFD: Int32? = nil, closeInChild: [Int32] = [],
                     ownGroup: Bool = false) -> pid_t? {
    var actions: posix_spawn_file_actions_t?
    posix_spawn_file_actions_init(&actions)
    defer { posix_spawn_file_actions_destroy(&actions) }
    if let fd = stdinFD { posix_spawn_file_actions_adddup2(&actions, fd, STDIN_FILENO) }
    if let fd = stdoutFD {
        posix_spawn_file_actions_adddup2(&actions, fd, STDOUT_FILENO)
        posix_spawn_file_actions_adddup2(&actions, fd, STDERR_FILENO)
    }
    for fd in closeInChild { posix_spawn_file_actions_addclose(&actions, fd) }

    // Child gets default SIGINT handling even while the parent ignores it.
    var attr: posix_spawnattr_t?
    posix_spawnattr_init(&attr)
    defer { posix_spawnattr_destroy(&attr) }
    var defaults = sigset_t()
    sigemptyset(&defaults)
    sigaddset(&defaults, SIGINT)
    posix_spawnattr_setsigdefault(&attr, &defaults)
    var flags = Int32(POSIX_SPAWN_SETSIGDEF)
    if ownGroup { posix_spawnattr_setpgroup(&attr, 0); flags |= Int32(POSIX_SPAWN_SETPGROUP) }
    posix_spawnattr_setflags(&attr, Int16(flags))

    let argv = ([exe] + args).map { strdup($0) } + [nil]
    let envList = (env ?? ProcessInfo.processInfo.environment).map { strdup("\($0.key)=\($0.value)") } + [nil]
    defer { argv.forEach { free($0) }; envList.forEach { free($0) } }

    var pid: pid_t = 0
    let rc = posix_spawn(&pid, exe, &actions, &attr, argv, envList)
    return rc == 0 ? pid : nil
}

/// Waits for a child; returns its exit status (128+signal if killed). Ignores ctrl-c meanwhile so
/// cancelling the child doesn't also quit claudeline. `poll` runs every 150ms while waiting.
func waitForeground(_ pid: pid_t, poll: (() -> Void)? = nil) -> Int32 {
    let previous = signal(SIGINT, SIG_IGN)
    defer { signal(SIGINT, previous) }
    var status: Int32 = 0
    while true {
        let r = waitpid(pid, &status, poll == nil ? 0 : WNOHANG)
        if r == pid { break }
        if r < 0 && errno != EINTR { return 127 }
        poll?()
        if poll != nil { usleep(150_000) }
    }
    let low = status & 0x7f
    return low == 0 ? (status >> 8) & 0xff : 128 + low
}

/// Runs a command attached to this terminal (editors, login flows) and returns its exit status.
func runInteractive(_ exe: String, _ args: [String], env: [String: String]? = nil) -> Int32 {
    guard let pid = spawnForeground(exe, args, env: env) else { return 127 }
    return waitForeground(pid)
}
