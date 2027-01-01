import Darwin
import Foundation

/// Spawns the rollback watchdog outside the helper's launchd job process group.
/// The helper process may exit immediately after committing an update; launchd
/// cleans up leftover processes in the job's process group, which would kill a
/// same-group watchdog before it can restore an unhealthy candidate.
public enum HIDHelperWatchdogProcess {
    public static let argument = "--rollback-watchdog"

    public static func spawn(executablePath: String) -> Bool {
        guard let argument0 = strdup(executablePath),
              let argument1 = strdup(argument) else { return false }
        defer { free(argument0); free(argument1) }
        var argv: [UnsafeMutablePointer<CChar>?] = [argument0, argument1, nil]
        var attributes: posix_spawnattr_t?
        guard posix_spawnattr_init(&attributes) == 0 else { return false }
        defer { posix_spawnattr_destroy(&attributes) }
        guard posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETSID)) == 0 else { return false }
        var pid: pid_t = 0
        let result = posix_spawn(&pid, executablePath, nil, &attributes, &argv, environ)
        return result == 0 && pid > 0
    }
}
