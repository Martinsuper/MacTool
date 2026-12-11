#pragma once
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct PvHandle PvHandle;

/* Open an existing vault. vault_path must exist (create it with
 * pv_create_vault first). socket_path may be NULL or "" to skip the
 * pwbd.sock IPC listener; otherwise the plugin process also serves the
 * pv-ipc protocol on that Unix socket so bundled pwb mcp/cli clients
 * keep working unchanged. Returns NULL on failure; fetch the message
 * with pv_take_last_error(). */
PvHandle *pv_open(const char *vault_path, const char *socket_path);

/* Dispatch one pv-ipc Request JSON ({"id":N,"method":"...","params":{...}})
 * and return the Response JSON ({"id":N,"ok":bool,"result":...,"error":...})
 * as a newly allocated NUL-terminated string. Caller owns it: release with
 * pv_free_string. May block (Touch ID approval). Serialized per handle. */
char *pv_dispatch(PvHandle *handle, const char *request_json);

/* Create a brand-new vault (DEK goes to the platform keyring).
 * Returns owned JSON: {"ok":true} or {"ok":false,"error":"..."}. */
char *pv_create_vault(const char *vault_path);

/* Join an existing sync mesh with a pairing code. Blocking (syncs with
 * the relay); call from a background thread. Returns owned JSON:
 * {"ok":bool,"error":...?,"progress":["line",...]}. */
char *pv_join_mesh(const char *vault_path, const char *code,
                   const char *device_name, uint64_t timeout_secs);

/* Owned copy of the last open failure message on this thread, or
 * {"ok":true} shape is not used here: returns plain message string.
 * Caller owns it: release with pv_free_string. Returns "" if none. */
char *pv_take_last_error(void);

/* Run the pwb CLI in-process (same implementation as the standalone
 * pwb binary). argv[0] is the program name ("pwb"); argv must hold
 * argc NUL-terminated strings and stay valid for the call. Blocks
 * until the subcommand finishes (daemon/mcp run until stopped);
 * returns the CLI exit code. The plugin binary enters this mode only
 * when launched through the bundled Resources/pwb launcher, which
 * sets MACTOOL_PASSVAULT_PWB_MODE=1 and execs this binary — stdout
 * stays reserved for command output / MCP JSON-RPC. */
int pv_pwb_main(int argc, const char * const argv[]);

void pv_close(PvHandle *handle);
void pv_free_string(char *s);

#ifdef __cplusplus
}
#endif
