// Pure C/POSIX hook relay: forwards stdin + minimal process context to Agent
// Notch over a Unix domain socket using v2 binary framing, and prints the reply
// (or the provider's passive fallback when unreachable) so hooks never block.

#include <arpa/inet.h>
#include <errno.h>
#include <limits.h>
#include <mach-o/dyld.h>
#include <pwd.h>
#include <signal.h>
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>
#include <sys/socket.h>
#include <sys/time.h>
#include <sys/uio.h>
#include <sys/un.h>
#include <unistd.h>

enum {
    V2_MAGIC = 0x02,
    MAX_HEADER_BYTES = 65536,
    MAX_PAYLOAD_BYTES = 1048576,
    MAX_RESPONSE_BYTES = 1048576,
    ANSWER_TIMEOUT_SECONDS = 110,
    PASSIVE_TIMEOUT_SECONDS = 3,
    SEND_TIMEOUT_SECONDS = 1,
    IO_CHUNK_BYTES = 65536,
};

static const char *const ENV_KEYS[] = {
    "TERM_PROGRAM",
    "TERM_SESSION_ID",
    "ITERM_SESSION_ID",
    "WEZTERM_PANE",
    "KITTY_WINDOW_ID",
    "KITTY_LISTEN_ON",
    "TMUX",
    "TMUX_PANE",
    "AGENTS_NOTCH_APPLICATION_URL",
    "TTY",
    "__CFBundleIdentifier",
    "AGENTS_NOTCH_BUNDLE_IDENTIFIER",
    "GROK_HOOK_EVENT",
};

typedef struct {
    uint8_t *data;
    size_t len;
    size_t cap;
} Buffer;

static void buf_free(Buffer *buf) {
    free(buf->data);
    buf->data = NULL;
    buf->len = 0;
    buf->cap = 0;
}

static bool buf_reserve(Buffer *buf, size_t extra) {
    if (extra > SIZE_MAX - buf->len) return false;
    size_t needed = buf->len + extra;
    if (needed <= buf->cap) return true;
    size_t next = buf->cap == 0 ? 4096 : buf->cap;
    while (next < needed) {
        if (next > SIZE_MAX / 2) {
            next = needed;
            break;
        }
        next *= 2;
    }
    uint8_t *grown = realloc(buf->data, next);
    if (!grown) return false;
    buf->data = grown;
    buf->cap = next;
    return true;
}

static bool buf_append_bytes(Buffer *buf, const void *src, size_t len) {
    if (len == 0) return true;
    if (!buf_reserve(buf, len)) return false;
    memcpy(buf->data + buf->len, src, len);
    buf->len += len;
    return true;
}

static bool buf_append_cstr(Buffer *buf, const char *str) {
    return buf_append_bytes(buf, str, strlen(str));
}

static bool buf_append_json_string(Buffer *buf, const char *str) {
    if (!buf_append_bytes(buf, "\"", 1)) return false;
    for (const unsigned char *p = (const unsigned char *)str; *p != '\0'; p++) {
        unsigned char c = *p;
        switch (c) {
            case '"':  if (!buf_append_bytes(buf, "\\\"", 2)) return false; break;
            case '\\': if (!buf_append_bytes(buf, "\\\\", 2)) return false; break;
            case '\b': if (!buf_append_bytes(buf, "\\b", 2)) return false; break;
            case '\f': if (!buf_append_bytes(buf, "\\f", 2)) return false; break;
            case '\n': if (!buf_append_bytes(buf, "\\n", 2)) return false; break;
            case '\r': if (!buf_append_bytes(buf, "\\r", 2)) return false; break;
            case '\t': if (!buf_append_bytes(buf, "\\t", 2)) return false; break;
            default:
                if (c < 0x20) {
                    char esc[7];
                    snprintf(esc, sizeof(esc), "\\u%04x", (unsigned int)c);
                    if (!buf_append_bytes(buf, esc, 6)) return false;
                } else {
                    if (!buf_append_bytes(buf, &c, 1)) return false;
                }
                break;
        }
    }
    return buf_append_bytes(buf, "\"", 1);
}

static const char *argument(int argc, char **argv, const char *flag) {
    for (int i = 1; i + 1 < argc; i++) {
        if (strcmp(argv[i], flag) == 0) return argv[i + 1];
    }
    return NULL;
}

static bool has_flag(int argc, char **argv, const char *flag) {
    for (int i = 1; i < argc; i++) {
        if (strcmp(argv[i], flag) == 0) return true;
    }
    return false;
}

static void passive_response(const char *provider, const char *event, const char **out_ptr, size_t *out_len) {
    if (provider && (strcmp(provider, "claude-code") == 0 || strcmp(provider, "cursor") == 0)) {
        *out_ptr = "";
        *out_len = 0;
    } else if (provider && strcmp(provider, "antigravity") == 0 && event && strcasecmp(event, "stop") == 0) {
        *out_ptr = "{\"decision\":\"stop\"}\n";
        *out_len = sizeof("{\"decision\":\"stop\"}\n") - 1;
    } else {
        *out_ptr = "{}\n";
        *out_len = sizeof("{}\n") - 1;
    }
}

static bool write_all(int fd, const uint8_t *data, size_t len) {
    size_t offset = 0;
    while (offset < len) {
        ssize_t n = write(fd, data + offset, len - offset);
        if (n < 0) {
            if (errno == EINTR) continue;
            return false;
        }
        if (n == 0) return false;
        offset += (size_t)n;
    }
    return true;
}

static bool write_frame(int fd, const uint8_t prefix[9], const Buffer *header, const Buffer *payload) {
    struct iovec iov[3];
    int count = 0;
    iov[count].iov_base = (void *)prefix;
    iov[count].iov_len = 9;
    count++;
    if (header->len > 0) {
        iov[count].iov_base = header->data;
        iov[count].iov_len = header->len;
        count++;
    }
    if (payload->len > 0) {
        iov[count].iov_base = payload->data;
        iov[count].iov_len = payload->len;
        count++;
    }
    int idx = 0;
    while (idx < count) {
        ssize_t n = writev(fd, &iov[idx], count - idx);
        if (n < 0) {
            if (errno == EINTR) continue;
            return false;
        }
        if (n == 0) return false;
        size_t rem = (size_t)n;
        while (idx < count && rem > 0) {
            if (rem >= iov[idx].iov_len) {
                rem -= iov[idx].iov_len;
                idx++;
            } else {
                iov[idx].iov_base = (uint8_t *)iov[idx].iov_base + rem;
                iov[idx].iov_len -= rem;
                rem = 0;
            }
        }
    }
    return true;
}

// Consume all stdin so providers can finish writing even when payload exceeds the cap.
static bool read_stdin_payload(Buffer *out) {
    uint8_t chunk[IO_CHUNK_BYTES];
    bool overflow = false;
    for (;;) {
        ssize_t n = read(STDIN_FILENO, chunk, sizeof(chunk));
        if (n < 0) {
            if (errno == EINTR) continue;
            return false;
        }
        if (n == 0) break;
        if (!overflow) {
            size_t count = (size_t)n;
            if (out->len + count > MAX_PAYLOAD_BYTES) {
                overflow = true;
            } else if (!buf_append_bytes(out, chunk, count)) {
                return false;
            }
        }
    }
    return !overflow;
}

static bool build_header(Buffer *out, const char *provider, const char *event, bool answer, pid_t ppid) {
    if (!buf_append_cstr(out, "{")) return false;
    if (provider) {
        if (!buf_append_cstr(out, "\"provider\":") || !buf_append_json_string(out, provider) ||
            !buf_append_cstr(out, ",")) {
            return false;
        }
    }
    if (event) {
        if (!buf_append_cstr(out, "\"event\":") || !buf_append_json_string(out, event) ||
            !buf_append_cstr(out, ",")) {
            return false;
        }
    }
    char meta[96];
    int meta_len = snprintf(meta, sizeof(meta), "\"answer\":%s,\"parentPID\":%ld,\"environment\":{",
                            answer ? "true" : "false", (long)ppid);
    if (meta_len < 0 || (size_t)meta_len >= sizeof(meta)) return false;
    if (!buf_append_bytes(out, meta, (size_t)meta_len)) return false;

    bool first = true;
    size_t key_count = sizeof(ENV_KEYS) / sizeof(ENV_KEYS[0]);
    for (size_t i = 0; i < key_count; i++) {
        const char *val = getenv(ENV_KEYS[i]);
        if (!val) continue;
        if (!first && !buf_append_bytes(out, ",", 1)) return false;
        first = false;
        if (!buf_append_json_string(out, ENV_KEYS[i]) || !buf_append_bytes(out, ":", 1) ||
            !buf_append_json_string(out, val)) {
            return false;
        }
    }
    if (!buf_append_cstr(out, "}}")) return false;
    return out->len <= MAX_HEADER_BYTES;
}

// A provider may set a private HOME. Skip the account lookup only when HOME
// matches the exact installation path used by HookInstaller.
static const char *relay_home(void) {
    const char *home = getenv("HOME");
    if (home && home[0] == '/') {
        char executable[PATH_MAX];
        uint32_t size = sizeof(executable);
        size_t length = strlen(home);
        if (_NSGetExecutablePath(executable, &size) == 0 &&
            strncmp(executable, home, length) == 0 &&
            strcmp(executable + length, "/.agentnotch/bin/agentnotch-hook") == 0) {
            return home;
        }
    }
    struct passwd *pw = getpwuid(geteuid());
    return pw ? pw->pw_dir : NULL;
}

static bool resolve_socket_path(const char *override_path, char *out, size_t out_size) {
    if (override_path) {
        size_t len = strlen(override_path);
        if (len == 0 || len >= out_size) return false;
        memcpy(out, override_path, len + 1);
        return true;
    }
    const char *home = relay_home();
    if (!home || home[0] == '\0') return false;
    int written = snprintf(out, out_size, "%s/.agentnotch/agent.sock", home);
    return written > 0 && (size_t)written < out_size;
}

static int connect_unix_socket(const char *path) {
    struct sockaddr_un addr;
    memset(&addr, 0, sizeof(addr));
    size_t path_len = strlen(path);
    if (path_len >= sizeof(addr.sun_path)) return -1;

    int fd = socket(AF_UNIX, SOCK_STREAM, 0);
    if (fd < 0) return -1;

    int enabled = 1;
    setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &enabled, sizeof(enabled));
    struct timeval snd = {.tv_sec = SEND_TIMEOUT_SECONDS, .tv_usec = 0};
    setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &snd, sizeof(snd));

    addr.sun_family = AF_UNIX;
    memcpy(addr.sun_path, path, path_len + 1);
    socklen_t len = (socklen_t)(offsetof(struct sockaddr_un, sun_path) + path_len + 1);
    addr.sun_len = (uint8_t)len;

    while (connect(fd, (struct sockaddr *)&addr, len) != 0) {
        if (errno == EINTR) continue;
        close(fd);
        return -1;
    }
    return fd;
}

static bool read_response(int fd, Buffer *out) {
    uint8_t chunk[IO_CHUNK_BYTES];
    for (;;) {
        ssize_t n = read(fd, chunk, sizeof(chunk));
        if (n < 0) {
            if (errno == EINTR) continue;
            return false;
        }
        if (n == 0) return true;
        size_t count = (size_t)n;
        if (out->len + count > MAX_RESPONSE_BYTES) return false;
        if (!buf_append_bytes(out, chunk, count)) return false;
    }
}

int main(int argc, char **argv) {
    signal(SIGPIPE, SIG_IGN);

    const char *provider = argument(argc, argv, "--provider");
    const char *event = argument(argc, argv, "--event");
    const char *socket_arg = argument(argc, argv, "--socket");
    bool answer = has_flag(argc, argv, "--answer");

    const char *fallback_ptr = NULL;
    size_t fallback_len = 0;
    passive_response(provider, event, &fallback_ptr, &fallback_len);

    Buffer payload = {0};
    Buffer header = {0};
    Buffer reply = {0};
    bool use_reply = false;

    if (read_stdin_payload(&payload) && build_header(&header, provider, event, answer, getppid())) {
        char socket_path[sizeof(((struct sockaddr_un *)0)->sun_path)];
        if (resolve_socket_path(socket_arg, socket_path, sizeof(socket_path))) {
            int fd = connect_unix_socket(socket_path);
            if (fd >= 0) {
                struct timeval rcv = {
                    .tv_sec = answer ? ANSWER_TIMEOUT_SECONDS : PASSIVE_TIMEOUT_SECONDS,
                    .tv_usec = 0,
                };
                setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &rcv, sizeof(rcv));

                uint8_t prefix[9];
                prefix[0] = V2_MAGIC;
                uint32_t hlen = htonl((uint32_t)header.len);
                uint32_t plen = htonl((uint32_t)payload.len);
                memcpy(prefix + 1, &hlen, 4);
                memcpy(prefix + 5, &plen, 4);

                if (write_frame(fd, prefix, &header, &payload) && read_response(fd, &reply)) {
                    if (reply.len > 0 || fallback_len == 0) {
                        use_reply = true;
                    }
                }
                close(fd);
            }
        }
    }

    if (use_reply) {
        (void)write_all(STDOUT_FILENO, reply.data, reply.len);
    } else if (fallback_len > 0) {
        (void)write_all(STDOUT_FILENO, (const uint8_t *)fallback_ptr, fallback_len);
    }

    buf_free(&reply);
    buf_free(&header);
    buf_free(&payload);
    return 0;
}
