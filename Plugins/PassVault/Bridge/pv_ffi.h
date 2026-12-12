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
 * pv_free_string. May block while the user answers an approval: secret
 * disclosures (resolve) surface an in-app popup answered via
 * pv_approval_complete below; unlock / key-distribution operations show
 * the system Touch ID dialog. Serialized per handle. */
char *pv_dispatch(PvHandle *handle, const char *request_json);

/* List pending in-app popup approvals as owned JSON:
 * [{"id":"...","reason":"..."}] (oldest first). Caller owns the string:
 * release with pv_free_string. Safe to call from any thread at any time,
 * including while a pv_dispatch is blocked awaiting one of these — it
 * does not take the dispatch lock. */
char *pv_approval_list(void);

/* Answer one pending popup approval (approved != 0 approves). Returns 1
 * when `id` was pending (and is now consumed), else 0. Same threading
 * guarantees as pv_approval_list. */
int pv_approval_complete(const char *id, int approved);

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
