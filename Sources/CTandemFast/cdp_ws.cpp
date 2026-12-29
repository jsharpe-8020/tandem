#include "CTandemFast.h"

#include <arpa/inet.h>
#include <errno.h>
#include <fcntl.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <poll.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>
#include <sys/socket.h>
#include <sys/types.h>
#include <unistd.h>

#include <algorithm>
#include <chrono>
#include <cstdint>
#include <cstdio>
#include <string>
#include <vector>

namespace {

struct WSConn {
    int fd = -1;
    std::vector<uint8_t> rbuf;
    size_t rpos = 0;
    std::string frag_buf;
    bool in_frag = false;
    bool closed = false;
};

static bool is_strict_loopback(const char *host) {
    if (!host || !*host) return false;
    return strcmp(host, "127.0.0.1") == 0 ||
           strcmp(host, "::1") == 0 ||
           strcasecmp(host, "localhost") == 0;
}

static char *dup_str(const std::string &s) {
    char *p = (char *)malloc(s.size() + 1);
    if (!p) return nullptr;
    memcpy(p, s.data(), s.size());
    p[s.size()] = '\0';
    return p;
}

static std::string base64_encode(const uint8_t *data, size_t len) {
    static const char tbl[] = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
    std::string out;
    out.reserve(((len + 2) / 3) * 4);
    for (size_t i = 0; i < len; i += 3) {
        uint32_t v = ((uint32_t)data[i]) << 16;
        if (i + 1 < len) v |= ((uint32_t)data[i + 1]) << 8;
        if (i + 2 < len) v |= ((uint32_t)data[i + 2]);
        out.push_back(tbl[(v >> 18) & 0x3F]);
        out.push_back(tbl[(v >> 12) & 0x3F]);
        out.push_back(i + 1 < len ? tbl[(v >> 6) & 0x3F] : '=');
        out.push_back(i + 2 < len ? tbl[v & 0x3F] : '=');
    }
    return out;
}

static int64_t remaining_ms(std::chrono::steady_clock::time_point deadline) {
    auto now = std::chrono::steady_clock::now();
    if (now >= deadline) return 0;
    return std::chrono::duration_cast<std::chrono::milliseconds>(deadline - now).count();
}

static int wait_fd(int fd, short events, int timeout_ms) {
    struct pollfd pfd;
    pfd.fd = fd;
    pfd.events = events;
    pfd.revents = 0;
    while (true) {
        int r = poll(&pfd, 1, timeout_ms);
        if (r < 0 && errno == EINTR) continue;
        return r;
    }
}

static bool send_all(int fd, const uint8_t *data, size_t len, std::chrono::steady_clock::time_point deadline) {
    size_t sent = 0;
    while (sent < len) {
        int64_t rem = remaining_ms(deadline);
        if (rem <= 0) return false;
        ssize_t n = send(fd, data + sent, len - sent, MSG_NOSIGNAL);
        if (n > 0) {
            sent += (size_t)n;
        } else if (n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK)) {
            if (wait_fd(fd, POLLOUT, (int)std::min<int64_t>(rem, 1000)) <= 0) return false;
        } else if (n < 0 && errno == EINTR) {
            continue;
        } else {
            return false;
        }
    }
    return true;
}

// Ensure at least `need` unread bytes are in conn->rbuf. Returns 0 ok, 1 timeout, -1 error/EOF.
static int ensure_bytes(WSConn *conn, size_t need, std::chrono::steady_clock::time_point deadline) {
    while ((conn->rbuf.size() - conn->rpos) < need) {
        if (conn->rpos > 0 && conn->rpos >= conn->rbuf.size() / 2) {
            size_t avail = conn->rbuf.size() - conn->rpos;
            if (avail > 0) memmove(conn->rbuf.data(), conn->rbuf.data() + conn->rpos, avail);
            conn->rbuf.resize(avail);
            conn->rpos = 0;
        }
        int64_t rem = remaining_ms(deadline);
        if (rem <= 0) return 1;
        int pr = wait_fd(conn->fd, POLLIN, (int)rem);
        if (pr == 0) return 1;
        if (pr < 0) return -1;

        uint8_t tmp[65536];
        ssize_t n = recv(conn->fd, tmp, sizeof(tmp), 0);
        if (n > 0) {
            conn->rbuf.insert(conn->rbuf.end(), tmp, tmp + n);
        } else if (n == 0) {
            conn->closed = true;
            return -1;
        } else if (errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR) {
            continue;
        } else {
            conn->closed = true;
            return -1;
        }
    }
    return 0;
}

static bool send_ws_frame(WSConn *conn, uint8_t opcode, const uint8_t *payload, size_t len, std::chrono::steady_clock::time_point deadline) {
    std::vector<uint8_t> frame;
    frame.reserve(14 + len);
    frame.push_back((uint8_t)(0x80 | (opcode & 0x0F))); // FIN=1

    uint8_t mask[4];
    arc4random_buf(mask, sizeof(mask));

    if (len < 126) {
        frame.push_back((uint8_t)(0x80 | len));
    } else if (len <= 0xFFFF) {
        frame.push_back((uint8_t)(0x80 | 126));
        frame.push_back((uint8_t)((len >> 8) & 0xFF));
        frame.push_back((uint8_t)(len & 0xFF));
    } else {
        frame.push_back((uint8_t)(0x80 | 127));
        for (int s = 56; s >= 0; s -= 8) {
            frame.push_back((uint8_t)((((uint64_t)len) >> s) & 0xFF));
        }
    }
    frame.insert(frame.end(), mask, mask + 4);
    size_t start = frame.size();
    frame.resize(start + len);
    for (size_t i = 0; i < len; i++) {
        frame[start + i] = payload[i] ^ mask[i & 3];
    }
    return send_all(conn->fd, frame.data(), frame.size(), deadline);
}

} // namespace

extern "C" {

int tandem_cdp_ws_open(
    const char *host,
    int port,
    const char *path,
    int timeout_ms,
    void **out_handle,
    char **out_err
) {
    if (out_handle) *out_handle = nullptr;
    if (out_err) *out_err = nullptr;
    if (!is_strict_loopback(host)) {
        if (out_err) *out_err = dup_str("Rejected non-loopback CDP WebSocket host");
        return -2;
    }
    if (port <= 0 || port > 65535 || !path || path[0] != '/') {
        if (out_err) *out_err = dup_str("Invalid CDP WebSocket port or path");
        return -2;
    }
    if (timeout_ms <= 0) timeout_ms = 3000;
    auto deadline = std::chrono::steady_clock::now() + std::chrono::milliseconds(timeout_ms);

    int use_v6 = (strcmp(host, "::1") == 0);
    int fd = socket(use_v6 ? AF_INET6 : AF_INET, SOCK_STREAM, 0);
    if (fd < 0) {
        if (out_err) *out_err = dup_str("socket() failed");
        return -1;
    }

    int one = 1;
    setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, sizeof(one));
#ifdef SO_NOSIGPIPE
    setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof(one));
#endif
    int flags = fcntl(fd, F_GETFL, 0);
    if (flags >= 0) fcntl(fd, F_SETFL, flags | O_NONBLOCK);
    fcntl(fd, F_SETFD, FD_CLOEXEC);

    int cret = -1;
    if (use_v6) {
        struct sockaddr_in6 addr6;
        memset(&addr6, 0, sizeof(addr6));
        addr6.sin6_family = AF_INET6;
        addr6.sin6_port = htons((uint16_t)port);
        inet_pton(AF_INET6, "::1", &addr6.sin6_addr);
        cret = connect(fd, (struct sockaddr *)&addr6, sizeof(addr6));
    } else {
        struct sockaddr_in addr4;
        memset(&addr4, 0, sizeof(addr4));
        addr4.sin_family = AF_INET;
        addr4.sin_port = htons((uint16_t)port);
        inet_pton(AF_INET, "127.0.0.1", &addr4.sin_addr);
        cret = connect(fd, (struct sockaddr *)&addr4, sizeof(addr4));
    }
    if (cret < 0 && errno != EINPROGRESS) {
        close(fd);
        if (out_err) *out_err = dup_str("connect() failed");
        return -1;
    }
    if (cret < 0) {
        int64_t rem = remaining_ms(deadline);
        if (rem <= 0 || wait_fd(fd, POLLOUT, (int)rem) <= 0) {
            close(fd);
            if (out_err) *out_err = dup_str("connect() timed out");
            return -1;
        }
        int so_err = 0;
        socklen_t sl = sizeof(so_err);
        if (getsockopt(fd, SOL_SOCKET, SO_ERROR, &so_err, &sl) < 0 || so_err != 0) {
            close(fd);
            if (out_err) *out_err = dup_str("connect() refused");
            return -1;
        }
    }

    uint8_t nonce[16];
    arc4random_buf(nonce, sizeof(nonce));
    std::string ws_key = base64_encode(nonce, sizeof(nonce));
    std::string host_hdr = use_v6 ? ("[::1]:" + std::to_string(port)) : ("127.0.0.1:" + std::to_string(port));
    std::string req =
        "GET " + std::string(path) + " HTTP/1.1\r\n"
        "Host: " + host_hdr + "\r\n"
        "Upgrade: websocket\r\n"
        "Connection: Upgrade\r\n"
        "Sec-WebSocket-Key: " + ws_key + "\r\n"
        "Sec-WebSocket-Version: 13\r\n\r\n";

    if (!send_all(fd, (const uint8_t *)req.data(), req.size(), deadline)) {
        close(fd);
        if (out_err) *out_err = dup_str("WebSocket upgrade write failed");
        return -1;
    }

    WSConn *conn = new WSConn();
    conn->fd = fd;
    std::string hdr;
    while (hdr.find("\r\n\r\n") == std::string::npos) {
        if (hdr.size() > 16384) {
            delete conn;
            close(fd);
            if (out_err) *out_err = dup_str("WebSocket upgrade header too large");
            return -1;
        }
        int er = ensure_bytes(conn, 1, deadline);
        if (er != 0) {
            delete conn;
            close(fd);
            if (out_err) *out_err = dup_str("WebSocket upgrade read failed");
            return -1;
        }
        hdr.push_back((char)conn->rbuf[conn->rpos++]);
    }
    if (hdr.find(" 101 ") == std::string::npos) {
        delete conn;
        close(fd);
        if (out_err) *out_err = dup_str("WebSocket upgrade rejected (expected HTTP 101)");
        return -1;
    }

    if (out_handle) *out_handle = conn;
    return 0;
}

int tandem_cdp_ws_send_text(
    void *handle,
    const char *text,
    size_t len,
    int timeout_ms
) {
    if (!handle || (!text && len > 0)) return -1;
    WSConn *conn = (WSConn *)handle;
    if (conn->closed || conn->fd < 0) return -1;
    auto deadline = std::chrono::steady_clock::now() + std::chrono::milliseconds(timeout_ms > 0 ? timeout_ms : 5000);
    return send_ws_frame(conn, 0x1, (const uint8_t *)text, len, deadline) ? 0 : -1;
}

int tandem_cdp_ws_recv_text(
    void *handle,
    int timeout_ms,
    char **out_text,
    size_t *out_len,
    int *out_closed
) {
    if (out_text) *out_text = nullptr;
    if (out_len) *out_len = 0;
    if (out_closed) *out_closed = 0;
    if (!handle) return -1;
    WSConn *conn = (WSConn *)handle;
    if (conn->closed || conn->fd < 0) {
        if (out_closed) *out_closed = 1;
        return -1;
    }
    auto deadline = std::chrono::steady_clock::now() + std::chrono::milliseconds(timeout_ms > 0 ? timeout_ms : 5000);

    while (true) {
        int r = ensure_bytes(conn, 2, deadline);
        if (r != 0) {
            if (r < 0 && out_closed) *out_closed = 1;
            return r;
        }
        uint8_t b0 = conn->rbuf[conn->rpos];
        uint8_t b1 = conn->rbuf[conn->rpos + 1];
        bool fin = (b0 & 0x80) != 0;
        uint8_t opcode = b0 & 0x0F;
        bool masked = (b1 & 0x80) != 0;
        uint64_t plen = (uint64_t)(b1 & 0x7F);
        size_t hdr_len = 2;
        if (plen == 126) hdr_len += 2;
        else if (plen == 127) hdr_len += 8;
        if (masked) hdr_len += 4;

        r = ensure_bytes(conn, hdr_len, deadline);
        if (r != 0) {
            if (r < 0 && out_closed) *out_closed = 1;
            return r;
        }
        size_t off = conn->rpos + 2;
        if (plen == 126) {
            plen = (((uint64_t)conn->rbuf[off]) << 8) | conn->rbuf[off + 1];
            off += 2;
        } else if (plen == 127) {
            plen = 0;
            for (int i = 0; i < 8; i++) plen = (plen << 8) | conn->rbuf[off + i];
            off += 8;
        }
        if (plen > (64ULL * 1024ULL * 1024ULL)) {
            conn->closed = true;
            if (out_closed) *out_closed = 1;
            return -1;
        }
        uint8_t mask[4] = {0, 0, 0, 0};
        if (masked) {
            memcpy(mask, &conn->rbuf[off], 4);
            off += 4;
        }
        r = ensure_bytes(conn, hdr_len + (size_t)plen, deadline);
        if (r != 0) {
            if (r < 0 && out_closed) *out_closed = 1;
            return r;
        }
        const uint8_t *p = conn->rbuf.data() + off;
        std::string payload;
        payload.resize((size_t)plen);
        if (masked) {
            for (size_t i = 0; i < (size_t)plen; i++) payload[i] = (char)(p[i] ^ mask[i & 3]);
        } else if (plen > 0) {
            memcpy(&payload[0], p, (size_t)plen);
        }
        conn->rpos += hdr_len + (size_t)plen;

        if (opcode == 0x8) { // Close
            conn->closed = true;
            if (out_closed) *out_closed = 1;
            return -1;
        }
        if (opcode == 0x9) { // Ping -> Pong
            send_ws_frame(conn, 0xA, (const uint8_t *)payload.data(), payload.size(), deadline);
            continue;
        }
        if (opcode == 0xA) { // Pong
            continue;
        }
        if (opcode == 0x1 || opcode == 0x2) { // Text/Binary
            if (fin && !conn->in_frag) {
                if (out_text) *out_text = dup_str(payload);
                if (out_len) *out_len = payload.size();
                return 0;
            }
            conn->frag_buf.assign(payload);
            conn->in_frag = true;
            if (fin) {
                if (out_text) *out_text = dup_str(conn->frag_buf);
                if (out_len) *out_len = conn->frag_buf.size();
                conn->frag_buf.clear();
                conn->in_frag = false;
                return 0;
            }
        } else if (opcode == 0x0 && conn->in_frag) { // Continuation
            conn->frag_buf.append(payload);
            if (fin) {
                if (out_text) *out_text = dup_str(conn->frag_buf);
                if (out_len) *out_len = conn->frag_buf.size();
                conn->frag_buf.clear();
                conn->in_frag = false;
                return 0;
            }
        }
    }
}

void tandem_cdp_ws_close(void *handle) {
    if (!handle) return;
    WSConn *conn = (WSConn *)handle;
    if (conn->fd >= 0) {
        if (!conn->closed) {
            auto d = std::chrono::steady_clock::now() + std::chrono::milliseconds(150);
            send_ws_frame(conn, 0x8, nullptr, 0, d);
        }
        close(conn->fd);
        conn->fd = -1;
    }
    delete conn;
}

} // extern "C"
