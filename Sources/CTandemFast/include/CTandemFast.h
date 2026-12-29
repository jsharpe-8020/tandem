#ifndef CTANDEM_FAST_H
#define CTANDEM_FAST_H

#include <stddef.h>
#include <stdint.h>
#include <sys/types.h>

#ifdef __cplusplus
extern "C" {
#endif

/// Free a C string buffer allocated by CTandemFast functions.
void tandem_fast_free(void *ptr);

/// Execute JavaScript in a specific Chrome tab via raw Mach-port Apple Event (CrSu/ExJa).
/// Returns 0 on success with *out_str populated (caller frees via tandem_fast_free).
/// Returns non-zero on error with *out_osstatus populated (and optional *out_str error message).
int tandem_ae_chrome_exec_js(
    pid_t pid,
    int64_t win_id,
    int64_t tab_id,
    const char *js_utf8,
    int timeout_ms,
    char **out_str,
    int32_t *out_osstatus
);

/// Fetch URL and title of a specific Chrome tab via raw Mach-port Apple Events (core/getd).
int tandem_ae_chrome_get_tab_info(
    pid_t pid,
    int64_t win_id,
    int64_t tab_id,
    int timeout_ms,
    char **out_url,
    char **out_title,
    int32_t *out_osstatus
);

/// Navigate a specific Chrome tab via raw Mach-port Apple Event (core/setd URL ).
int tandem_ae_chrome_set_url(
    pid_t pid,
    int64_t win_id,
    int64_t tab_id,
    const char *url_utf8,
    int timeout_ms,
    int32_t *out_osstatus
);

/// List all Chrome windows and tabs in bulk (6 Mach-port Apple Events total, O(1) vs O(windows*tabs)).
/// Output format matches ChromeBridge.tabsScript(): RS(0x1E)-separated records of
/// US(0x1F)-separated fields: wIdx, tIdx, isActive, wId, tId, bounds, url, title.
int tandem_ae_chrome_list_tabs(
    pid_t pid,
    int timeout_ms,
    char **out_records,
    int32_t *out_osstatus
);

/// Close a specific Chrome tab via raw Mach-port Apple Event (core/clos).
int tandem_ae_chrome_close_tab(
    pid_t pid,
    int64_t win_id,
    int64_t tab_id,
    int timeout_ms,
    int32_t *out_osstatus
);

/// Open a strict loopback-only (127.0.0.1 / ::1 / localhost) RFC 6455 WebSocket connection using C++ POSIX sockets + TCP_NODELAY.
/// Returns 0 on success with *out_handle set. Non-loopback hosts are rejected fail-closed with -2.
int tandem_cdp_ws_open(
    const char *host,
    int port,
    const char *path,
    int timeout_ms,
    void **out_handle,
    char **out_err
);

/// Send a masked RFC 6455 text frame (opcode 0x1). Returns 0 on success, negative on error.
int tandem_cdp_ws_send_text(
    void *handle,
    const char *text,
    size_t len,
    int timeout_ms
);

/// Receive one complete RFC 6455 text message (reassembling fragmented frames, auto-replying to Ping).
/// Returns 0 on success (*out_text allocated, caller frees via tandem_fast_free),
/// 1 on timeout (no complete frame ready yet), -1 on EOF/error (*out_closed set to 1 on close).
int tandem_cdp_ws_recv_text(
    void *handle,
    int timeout_ms,
    char **out_text,
    size_t *out_len,
    int *out_closed
);

/// Close and free a WebSocket handle.
void tandem_cdp_ws_close(void *handle);

#ifdef __cplusplus
}
#endif

#endif
