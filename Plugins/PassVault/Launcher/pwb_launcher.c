/* Bundled `pwb` launcher (Resources/pwb).
 *
 * The plugin package carries the Rust vault core exactly once, linked
 * into the main app binary. MCP/CLI clients invoke this launcher at
 * the historical pwb path; it marks the invocation via environment
 * and execs the main binary with argv unchanged (argv[0] stays this
 * path, so clap derives the "pwb" program name, and the parent
 * process — the agent — is preserved for caller attribution).
 * The Swift entry point sees the marker and dispatches to
 * pv_pwb_main() before any AppKit initialization.
 *
 * Built by Scripts/build-passvault-plugin.sh (universal) into
 * Plugins/PassVault/Lib/pwb; not part of the Xcode target sources.
 */
#include <limits.h>
#include <mach-o/dyld.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

int main(int argc, char *argv[]) {
    char exe[PATH_MAX];
    uint32_t size = sizeof(exe);
    if (_NSGetExecutablePath(exe, &size) != 0) {
        fprintf(stderr, "pwb launcher: cannot resolve executable path\n");
        return 127;
    }
    /* Resolve symlinks first: MCP configs point at the stable
     * packages/<pluginID>/current/.../Resources/pwb path (the host
     * maintains the `current` symlink across version upgrades), and
     * _NSGetExecutablePath returns the path as invoked — without
     * realpath the sibling lookup below would miss the bundle. */
    char resolved[PATH_MAX];
    if (realpath(exe, resolved) != NULL) {
        snprintf(exe, sizeof(exe), "%s", resolved);
    }
    /* exe: <bundle>/Contents/Resources/pwb
     *   -> two levels up: <bundle>/Contents
     *   -> sibling binary: <bundle>/Contents/MacOS/<main binary>
     * The main binary keeps the plugin name in the plugin bundle and
     * is PassVaultStandalone in the standalone bundle; try both. */
    char *slash = strrchr(exe, '/');
    if (!slash) return 127;
    *slash = '\0';
    slash = strrchr(exe, '/');
    if (!slash) return 127;
    *slash = '\0';

    static const char *const candidateNames[] = {
        "MacToolPassVaultPlugin",
        "PassVaultStandalone",
    };
    char target[PATH_MAX];
    int found = 0;
    for (size_t i = 0; i < sizeof(candidateNames) / sizeof(candidateNames[0]); i++) {
        if (snprintf(target, sizeof(target), "%s/MacOS/%s", exe, candidateNames[i])
            >= (int)sizeof(target)) {
            fprintf(stderr, "pwb launcher: bundle path too long\n");
            return 127;
        }
        if (access(target, X_OK) == 0) {
            found = 1;
            break;
        }
    }
    if (!found) {
        fprintf(stderr, "pwb launcher: main binary not found under %s/MacOS\n", exe);
        return 127;
    }

    if (setenv("MACTOOL_PASSVAULT_PWB_MODE", "1", 1) != 0) {
        perror("pwb launcher: setenv");
        return 127;
    }
    execv(target, argv);
    perror("pwb launcher: exec main binary");
    return 127;
}
