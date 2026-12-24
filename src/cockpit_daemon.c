/*
 * cockpit-d v2.0.0 — Pure-C11 Persistent PTY Terminal & Car-Touch File Manager Companion Daemon
 *                    for PlaidBox Root Cockpit v2.0 (Tesla INFOZ Zero-Patch L4 Companion Service)
 *
 * Pure C11 + Linux POSIX + setns(CLONE_NEWNET) + posix_openpt(). Zero Python / external runtime deps.
 * Strictly avoids C23 GLIBC_2.38 redirects (no sscanf/strtol/strtoul) for GLIBC <= 2.34 compatibility.
 *
 * Features:
 *   - Multi-netns 127.0.0.1:49520 listener (host + /var/run/netns/chromium + chromium-nointernet)
 *   - Constant-time bridge_token verification against /opt/games/usr/appstore/state/installed.json
 *   - Graceful L3 read-only degradation vs L4 full read/write + persistent PTY shell
 *   - Up to 6 persistent /dev/ptmx bash sessions with 128KB ring buffers (survive app window close)
 *   - Kernel-exact idle/busy detection via TIOCGPGRP + /proc/<pid>/{cwd,cmdline} (smart auto-cd)
 *   - Fast statvfs mount probing, directory listing, binary-safe text preview/atomic save,
 *     protected-root delete guard, USB export, tar pack/unpack, .tpkg PlaidBox installer bridge,
 *     and HTTP 206 Partial Content Range streaming for Sentry MP4 / images.
 */

#define _GNU_SOURCE
#include <arpa/inet.h>
#include <ctype.h>
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <netinet/in.h>
#include <poll.h>
#include <sched.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/file.h>
#include <sys/ioctl.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/statvfs.h>
#include <sys/types.h>
#include <sys/wait.h>
#include <termios.h>
#include <time.h>
#include <unistd.h>

#ifndef COCKPIT_VERSION
#define COCKPIT_VERSION "2.0.7"
#endif

#define COCKPIT_PORT     49520
#define NETNS_DIR        "/var/run/netns"
#define MAX_NETNS_WATCHERS 24
#define INSTALLED_JSON   "/opt/games/usr/appstore/state/installed.json"
#define CTL_SCRIPT       "/opt/games/usr/appstore/bin/appstore-ctl.sh"
#define SVC_RUN_DIR      "/run/appstore/services/root.cockpit"
#define LOCK_PATH        "/run/appstore/services/root.cockpit/cockpit.lock"
#define HEARTBEAT_PATH   "/run/appstore/services/root.cockpit/heartbeat.json"
#define PLUGIN_DATA_DIR  "/opt/games/var/Plugin.root.cockpit"
#define SNIPPETS_PATH    "/opt/games/var/Plugin.root.cockpit/snippets.json"

#define MAX_PTYS         6
#define PTY_RING_SIZE    131072
#define MAX_REQ_BYTES    (1024 * 1024)
#define MAX_READ_TEXT    262144

static volatile sig_atomic_t g_running = 1;

typedef struct {
    int active;
    int id;
    char title[64];
    int master_fd;
    pid_t shell_pid;
    char ring[PTY_RING_SIZE];
    uint64_t total_written;
    time_t created_at;
} PtySession;

static PtySession g_ptys[MAX_PTYS];
static int g_next_pty_id = 1;

/* Cached auth state from installed.json */
static char g_auth_token[96] = {0};
static char g_auth_level[16] = "L4";
static time_t g_auth_mtime = 0;

static void handle_sig(int s) {
    (void)s;
    g_running = 0;
}

/* ---------- Dynamic String Buffer ---------- */
typedef struct {
    char *buf;
    size_t len;
    size_t cap;
} StrBuf;

static void sb_init(StrBuf *sb, size_t init_cap) {
    sb->cap = init_cap > 256 ? init_cap : 256;
    sb->buf = malloc(sb->cap);
    sb->len = 0;
    if (sb->buf) sb->buf[0] = '\0';
}

static void sb_free(StrBuf *sb) {
    free(sb->buf);
    sb->buf = NULL;
    sb->len = 0;
    sb->cap = 0;
}

static void sb_reserve(StrBuf *sb, size_t extra) {
    if (!sb->buf) return;
    if (sb->len + extra + 1 <= sb->cap) return;
    size_t ncap = sb->cap;
    while (ncap < sb->len + extra + 1) ncap *= 2;
    char *nb = realloc(sb->buf, ncap);
    if (!nb) return;
    sb->buf = nb;
    sb->cap = ncap;
}

static void sb_append_mem(StrBuf *sb, const char *s, size_t n) {
    if (!sb->buf || !s || n == 0) return;
    sb_reserve(sb, n);
    if (sb->len + n + 1 > sb->cap) return;
    memcpy(sb->buf + sb->len, s, n);
    sb->len += n;
    sb->buf[sb->len] = '\0';
}

static void sb_append(StrBuf *sb, const char *s) {
    if (s) sb_append_mem(sb, s, strlen(s));
}

static void sb_append_char(StrBuf *sb, char c) {
    sb_append_mem(sb, &c, 1);
}

static void sb_append_i64(StrBuf *sb, long long v) {
    char tmp[32];
    int n = snprintf(tmp, sizeof(tmp), "%lld", v);
    if (n > 0) sb_append_mem(sb, tmp, (size_t)n);
}

static void sb_append_u64(StrBuf *sb, unsigned long long v) {
    char tmp[32];
    int n = snprintf(tmp, sizeof(tmp), "%llu", v);
    if (n > 0) sb_append_mem(sb, tmp, (size_t)n);
}

static void sb_append_json_str(StrBuf *sb, const char *s, size_t n) {
    sb_append_char(sb, '"');
    static const char hex[] = "0123456789abcdef";
    for (size_t i = 0; i < n; i++) {
        unsigned char c = (unsigned char)s[i];
        if (c == '"') sb_append_mem(sb, "\\\"", 2);
        else if (c == '\\') sb_append_mem(sb, "\\\\", 2);
        else if (c == '\b') sb_append_mem(sb, "\\b", 2);
        else if (c == '\f') sb_append_mem(sb, "\\f", 2);
        else if (c == '\n') sb_append_mem(sb, "\\n", 2);
        else if (c == '\r') sb_append_mem(sb, "\\r", 2);
        else if (c == '\t') sb_append_mem(sb, "\\t", 2);
        else if (c < 0x20) {
            char u[6] = { '\\', 'u', '0', '0', hex[(c >> 4) & 0xF], hex[c & 0xF] };
            sb_append_mem(sb, u, 6);
        } else {
            sb_append_char(sb, (char)c);
        }
    }
    sb_append_char(sb, '"');
}

static void sb_append_json_cstr(StrBuf *sb, const char *s) {
    if (!s) s = "";
    sb_append_json_str(sb, s, strlen(s));
}

/* ---------- Safe Manual Parsers (zero sscanf / strtol / strtoul) ---------- */
static int hex_val(char c) {
    if (c >= '0' && c <= '9') return c - '0';
    if (c >= 'a' && c <= 'f') return 10 + (c - 'a');
    if (c >= 'A' && c <= 'F') return 10 + (c - 'A');
    return -1;
}

static long long parse_i64_manual(const char *s, long long defv) {
    if (!s) return defv;
    while (*s == ' ' || *s == '\t' || *s == '\r' || *s == '\n') s++;
    int neg = 0;
    if (*s == '-') { neg = 1; s++; }
    else if (*s == '+') s++;
    if (*s < '0' || *s > '9') return defv;
    long long v = 0;
    while (*s >= '0' && *s <= '9') {
        if (v < 900000000000000000LL) v = v * 10 + (*s - '0');
        s++;
    }
    return neg ? -v : v;
}

static uint64_t parse_u64_manual(const char *s, uint64_t defv) {
    if (!s) return defv;
    while (*s == ' ' || *s == '\t') s++;
    if (*s < '0' || *s > '9') return defv;
    uint64_t v = 0;
    while (*s >= '0' && *s <= '9') {
        v = v * 10ULL + (uint64_t)(*s - '0');
        s++;
    }
    return v;
}

static int parse_octal_mode(const char *s, mode_t *out) {
    if (!s || !*s) return 0;
    mode_t v = 0;
    int digits = 0;
    while (*s >= '0' && *s <= '7' && digits < 4) {
        v = (v << 3) | (mode_t)(*s - '0');
        s++; digits++;
    }
    if (digits < 3 || *s != '\0') return 0;
    *out = v & 07777;
    return 1;
}

static int consttime_eq(const char *a, const char *b) {
    if (!a || !b) return 0;
    size_t la = strlen(a), lb = strlen(b);
    if (la == 0 || la != lb) return 0;
    unsigned char diff = 0;
    for (size_t i = 0; i < la; i++) diff |= (unsigned char)(a[i] ^ b[i]);
    return diff == 0;
}

static void url_decode(const char *src, char *dst, size_t cap) {
    if (!src || !dst || cap == 0) return;
    size_t i = 0;
    while (*src && i + 1 < cap) {
        if (*src == '%' && src[1] && src[2]) {
            int h1 = hex_val(src[1]), h2 = hex_val(src[2]);
            if (h1 >= 0 && h2 >= 0) {
                dst[i++] = (char)((h1 << 4) | h2);
                src += 3;
                continue;
            }
        } else if (*src == '+') {
            dst[i++] = ' ';
            src++;
            continue;
        }
        dst[i++] = *src++;
    }
    dst[i] = '\0';
}

static int get_query_param(const char *path, const char *key, char *out, size_t cap) {
    if (!path || !key || cap == 0) return 0;
    out[0] = '\0';
    const char *q = strchr(path, '?');
    if (!q) return 0;
    q++;
    size_t klen = strlen(key);
    while (*q) {
        const char *amp = strchr(q, '&');
        size_t seg_len = amp ? (size_t)(amp - q) : strlen(q);
        if (seg_len > klen && strncmp(q, key, klen) == 0 && q[klen] == '=') {
            char raw[2048];
            size_t vlen = seg_len - klen - 1;
            if (vlen >= sizeof(raw)) vlen = sizeof(raw) - 1;
            memcpy(raw, q + klen + 1, vlen);
            raw[vlen] = '\0';
            url_decode(raw, out, cap);
            return 1;
        }
        if (!amp) break;
        q = amp + 1;
    }
    return 0;
}

static const char *find_json_key(const char *json, const char *key) {
    if (!json || !key) return NULL;
    char needle[96];
    snprintf(needle, sizeof(needle), "\"%s\"", key);
    size_t nlen = strlen(needle);
    const char *p = json;
    while ((p = strstr(p, needle)) != NULL) {
        const char *q = p + nlen;
        while (*q == ' ' || *q == '\t' || *q == '\r' || *q == '\n') q++;
        if (*q == ':') {
            q++;
            while (*q == ' ' || *q == '\t' || *q == '\r' || *q == '\n') q++;
            return q;
        }
        p += nlen;
    }
    return NULL;
}

static size_t decode_json_string_at(const char *p, char *out, size_t cap) {
    if (!p || *p != '"' || !out || cap == 0) return 0;
    p++;
    size_t i = 0;
    while (*p && *p != '"' && i + 1 < cap) {
        if (*p == '\\' && p[1]) {
            p++;
            if (*p == 'n') { out[i++] = '\n'; p++; }
            else if (*p == 'r') { out[i++] = '\r'; p++; }
            else if (*p == 't') { out[i++] = '\t'; p++; }
            else if (*p == 'b') { out[i++] = '\b'; p++; }
            else if (*p == 'f') { out[i++] = '\f'; p++; }
            else if (*p == '"' || *p == '\\' || *p == '/') { out[i++] = *p++; }
            else if (*p == 'u' && p[1] && p[2] && p[3] && p[4]) {
                int h1 = hex_val(p[1]), h2 = hex_val(p[2]), h3 = hex_val(p[3]), h4 = hex_val(p[4]);
                if (h1 >= 0 && h2 >= 0 && h3 >= 0 && h4 >= 0) {
                    unsigned int cp = (unsigned int)((h1 << 12) | (h2 << 8) | (h3 << 4) | h4);
                    if (cp < 0x80) {
                        out[i++] = (char)cp;
                    } else if (cp < 0x800 && i + 2 < cap) {
                        out[i++] = (char)(0xC0 | (cp >> 6));
                        out[i++] = (char)(0x80 | (cp & 0x3F));
                    } else if (i + 3 < cap) {
                        out[i++] = (char)(0xE0 | (cp >> 12));
                        out[i++] = (char)(0x80 | ((cp >> 6) & 0x3F));
                        out[i++] = (char)(0x80 | (cp & 0x3F));
                    }
                    p += 5;
                } else {
                    out[i++] = *p++;
                }
            } else {
                out[i++] = *p++;
            }
        } else {
            out[i++] = *p++;
        }
    }
    out[i] = '\0';
    return i;
}

static int extract_json_str(const char *json, const char *key, char *out, size_t cap) {
    if (!out || cap == 0) return 0;
    out[0] = '\0';
    const char *v = find_json_key(json, key);
    if (!v || *v != '"') return 0;
    decode_json_string_at(v, out, cap);
    return 1;
}

static int extract_json_str_len(const char *json, const char *key, char *out, size_t cap, size_t *out_len) {
    if (!out || cap == 0) return 0;
    out[0] = '\0';
    const char *v = find_json_key(json, key);
    if (!v || *v != '"') return 0;
    size_t n = decode_json_string_at(v, out, cap);
    if (out_len) *out_len = n;
    return 1;
}

static long long extract_json_i64(const char *json, const char *key, long long defv) {
    const char *v = find_json_key(json, key);
    if (!v) return defv;
    return parse_i64_manual(v, defv);
}

static int extract_json_str_array(const char *json, const char *key, char out[][512], int max_items) {
    const char *v = find_json_key(json, key);
    if (!v || *v != '[') return 0;
    v++;
    int cnt = 0;
    while (*v && *v != ']' && cnt < max_items) {
        while (*v && *v != '"' && *v != ']') v++;
        if (*v != '"') break;
        decode_json_string_at(v, out[cnt], 512);
        v++;
        while (*v && *v != '"') {
            if (*v == '\\' && v[1]) v += 2;
            else v++;
        }
        if (*v == '"') v++;
        if (out[cnt][0]) cnt++;
    }
    return cnt;
}

/* ---------- Auth Reload from installed.json ---------- */
static void reload_auth_config(void) {
    struct stat st;
    if (stat(INSTALLED_JSON, &st) != 0) return;
    if (st.st_mtime == g_auth_mtime && g_auth_token[0] != '\0') return;
    g_auth_mtime = st.st_mtime;

    int fd = open(INSTALLED_JSON, O_RDONLY | O_CLOEXEC);
    if (fd < 0) return;
    char *buf = calloc(1, 65536);
    if (!buf) { close(fd); return; }
    ssize_t n = read(fd, buf, 65535);
    close(fd);
    if (n > 0) {
        const char *rc = strstr(buf, "\"root.cockpit\"");
        if (rc) {
            const char *brace = strchr(rc, '{');
            if (brace) {
                /* Find matching closing brace for root.cockpit object */
                int depth = 0;
                const char *end = brace;
                while (*end) {
                    if (*end == '{') depth++;
                    else if (*end == '}') { depth--; if (depth == 0) break; }
                    end++;
                }
                size_t slen = (size_t)(end - brace + 1);
                char *sub = malloc(slen + 1);
                if (sub) {
                    memcpy(sub, brace, slen);
                    sub[slen] = '\0';
                    char tok[96] = {0}, lv[16] = {0};
                    if (extract_json_str(sub, "bridge_token", tok, sizeof(tok))) {
                        snprintf(g_auth_token, sizeof(g_auth_token), "%s", tok);
                    }
                    if (extract_json_str(sub, "permission_level", lv, sizeof(lv)) && lv[0]) {
                        snprintf(g_auth_level, sizeof(g_auth_level), "%s", lv);
                    }
                    free(sub);
                }
            }
        }
    }
    free(buf);
}

static int is_l4_granted(void) {
    return strcmp(g_auth_level, "L4") == 0;
}

static int is_l3_readable_path(const char *p) {
    if (!p || p[0] != '/') return 0;
    if (strcmp(p, "/mnt/usb") == 0 || strncmp(p, "/mnt/usb/", 9) == 0) return 1;
    if (strcmp(p, "/mnt/media") == 0 || strncmp(p, "/mnt/media/", 11) == 0) return 1;
    if (strcmp(p, "/mnt/lightshow") == 0 || strncmp(p, "/mnt/lightshow/", 15) == 0) return 1;
    if (strcmp(p, "/media") == 0 || strncmp(p, "/media/", 7) == 0) return 1;
    if (strcmp(p, "/opt/games/usr") == 0 || strncmp(p, "/opt/games/usr/", 15) == 0) return 1;
    if (strcmp(p, "/opt/games/var") == 0 || strncmp(p, "/opt/games/var/", 15) == 0) return 1;
    if (strcmp(p, "/run/appstore") == 0 || strncmp(p, "/run/appstore/", 14) == 0) return 1;
    if (strcmp(p, "/var/log") == 0 || strncmp(p, "/var/log/", 9) == 0) return 1;
    return 0;
}

/* ---------- Path Normalization & Safety Guardrails ---------- */
static int sanitize_abs_path(const char *in, char *out, size_t cap) {
    if (!in || !*in || in[0] != '/' || cap < 2) return 0;
    char segs[64][256];
    int scnt = 0;
    const char *p = in;
    while (*p) {
        while (*p == '/') p++;
        if (!*p) break;
        const char *e = p;
        while (*e && *e != '/') e++;
        size_t len = (size_t)(e - p);
        if (len == 1 && p[0] == '.') {
            /* skip */
        } else if (len == 2 && p[0] == '.' && p[1] == '.') {
            if (scnt > 0) scnt--;
        } else if (len > 0 && len < 255 && scnt < 64) {
            memcpy(segs[scnt], p, len);
            segs[scnt][len] = '\0';
            scnt++;
        }
        p = e;
    }
    if (scnt == 0) {
        out[0] = '/'; out[1] = '\0';
        return 1;
    }
    size_t pos = 0;
    for (int i = 0; i < scnt; i++) {
        size_t sl = strlen(segs[i]);
        if (pos + 1 + sl >= cap) return 0;
        out[pos++] = '/';
        memcpy(out + pos, segs[i], sl);
        pos += sl;
    }
    out[pos] = '\0';
    return 1;
}

static int is_protected_delete_path(const char *p) {
    static const char *PROTS[] = {
        "/", "/opt", "/opt/games", "/opt/games/usr", "/opt/games/usr/appstore",
        "/opt/games/var", "/var", "/var/log", "/run", "/run/appstore",
        "/usr", "/etc", "/bin", "/sbin", "/lib", "/lib64", "/dev", "/proc", "/sys",
        "/mnt", "/mnt/usb", "/mnt/media", "/mnt/lightshow", "/media", "/tmp"
    };
    for (size_t i = 0; i < sizeof(PROTS) / sizeof(PROTS[0]); i++) {
        if (strcmp(p, PROTS[i]) == 0) return 1;
    }
    return 0;
}

static int path_is_writable_fs(const char *path) {
    struct statvfs sv;
    if (statvfs(path, &sv) == 0) {
        if (sv.f_flag & ST_RDONLY) return 0;
        return access(path, W_OK) == 0 ? 1 : 0;
    }
    /* Fallback to parent directory if target file doesn't exist yet */
    char par[1024];
    snprintf(par, sizeof(par), "%s", path);
    char *slash = strrchr(par, '/');
    if (slash) {
        if (slash == par) par[1] = '\0';
        else *slash = '\0';
        if (statvfs(par, &sv) == 0) {
            if (sv.f_flag & ST_RDONLY) return 0;
            return access(par, W_OK) == 0 ? 1 : 0;
        }
    }
    return 0;
}

/* ---------- HTTP Helpers ---------- */
static void send_all(int fd, const void *data, size_t len) {
    const char *p = (const char *)data;
    size_t sent = 0;
    while (sent < len) {
        ssize_t n = send(fd, p + sent, len - sent, MSG_NOSIGNAL);
        if (n <= 0) {
            if (n < 0 && errno == EINTR) continue;
            break;
        }
        sent += (size_t)n;
    }
}

static void send_http(int fd, int code, const char *status, const char *ctype, const char *body, size_t blen) {
    char hdr[512];
    int hlen = snprintf(hdr, sizeof(hdr),
        "HTTP/1.1 %d %s\r\n"
        "Content-Type: %s\r\n"
        "Content-Length: %zu\r\n"
        "Access-Control-Allow-Origin: *\r\n"
        "Access-Control-Allow-Methods: GET, POST, OPTIONS\r\n"
        "Access-Control-Allow-Headers: Content-Type, X-Bridge-Token, Range\r\n"
        "Cache-Control: no-store\r\n"
        "Connection: close\r\n\r\n",
        code, status, ctype, blen);
    if (hlen > 0) send_all(fd, hdr, (size_t)hlen);
    if (body && blen > 0) send_all(fd, body, blen);
}

static void send_json(int fd, int code, const char *status, const char *json) {
    send_http(fd, code, status, "application/json; charset=utf-8", json, strlen(json));
}

static void send_err(int fd, int code, const char *status, const char *msg) {
    StrBuf sb;
    sb_init(&sb, 256);
    sb_append(&sb, "{\"ok\":false,\"message\":");
    sb_append_json_cstr(&sb, msg);
    sb_append(&sb, "}");
    send_json(fd, code, status, sb.buf ? sb.buf : "{\"ok\":false}");
    sb_free(&sb);
}

static int get_header_val(const char *req, const char *hdr_end, const char *name, char *out, size_t cap) {
    out[0] = '\0';
    size_t nlen = strlen(name);
    const char *p = req;
    while (p && p < hdr_end) {
        const char *eol = strstr(p, "\r\n");
        if (!eol || eol > hdr_end) eol = hdr_end;
        if ((size_t)(eol - p) > nlen + 1 && strncasecmp(p, name, nlen) == 0 && p[nlen] == ':') {
            const char *v = p + nlen + 1;
            while (v < eol && (*v == ' ' || *v == '\t')) v++;
            size_t vl = (size_t)(eol - v);
            if (vl >= cap) vl = cap - 1;
            memcpy(out, v, vl);
            out[vl] = '\0';
            return 1;
        }
        p = eol + 2;
    }
    return 0;
}

/* ---------- Safe Subprocess Execution (no shell concatenation) ---------- */
static int run_argv_capture(char *const argv[], char *out, size_t out_cap) {
    int pfd[2];
    if (pipe2(pfd, O_CLOEXEC) < 0) return -1;
    pid_t pid = fork();
    if (pid < 0) { close(pfd[0]); close(pfd[1]); return -1; }
    if (pid == 0) {
        signal(SIGPIPE, SIG_DFL);
        signal(SIGTERM, SIG_DFL);
        signal(SIGINT, SIG_DFL);
        signal(SIGCHLD, SIG_DFL);
        dup2(pfd[1], STDOUT_FILENO);
        dup2(pfd[1], STDERR_FILENO);
        close(pfd[0]); close(pfd[1]);
        execvp(argv[0], argv);
        _exit(127);
    }
    close(pfd[1]);
    size_t pos = 0;
    if (out && out_cap > 0) out[0] = '\0';
    char tmp[1024];
    ssize_t n;
    while ((n = read(pfd[0], tmp, sizeof(tmp))) > 0) {
        if (out && pos + 1 < out_cap) {
            size_t cp = (size_t)n;
            if (pos + cp >= out_cap) cp = out_cap - pos - 1;
            memcpy(out + pos, tmp, cp);
            pos += cp;
            out[pos] = '\0';
        }
    }
    close(pfd[0]);
    int st = 0;
    waitpid(pid, &st, 0);
    return WIFEXITED(st) ? WEXITSTATUS(st) : 1;
}

/* ---------- Persistent Multi-Tab PTY Management ---------- */
static void pty_ring_push(PtySession *ps, const char *data, size_t n) {
    for (size_t i = 0; i < n; i++) {
        ps->ring[ps->total_written % PTY_RING_SIZE] = data[i];
        ps->total_written++;
    }
}

static void pty_get_cwd(const PtySession *ps, char *out, size_t cap) {
    char lp[64];
    snprintf(lp, sizeof(lp), "/proc/%d/cwd", (int)ps->shell_pid);
    ssize_t n = readlink(lp, out, cap - 1);
    if (n > 0) { out[n] = '\0'; return; }
    snprintf(out, cap, "/opt/games/usr/appstore");
}

static int pty_check_busy(const PtySession *ps, char *cmd_out, size_t cmd_cap, pid_t *out_fg) {
    if (cmd_out && cmd_cap > 0) cmd_out[0] = '\0';
    if (out_fg) *out_fg = -1;
    if (!ps->active || ps->master_fd < 0) return 0;
    pid_t fg = -1;
    if (ioctl(ps->master_fd, TIOCGPGRP, &fg) != 0) fg = tcgetpgrp(ps->master_fd);
    if (out_fg) *out_fg = fg;
    if (fg <= 0 || fg == ps->shell_pid) return 0;

    if (cmd_out && cmd_cap > 0) {
        char cp[64];
        snprintf(cp, sizeof(cp), "/proc/%d/cmdline", (int)fg);
        int fd = open(cp, O_RDONLY | O_CLOEXEC);
        if (fd >= 0) {
            ssize_t n = read(fd, cmd_out, cmd_cap - 1);
            close(fd);
            if (n > 0) {
                for (ssize_t i = 0; i < n; i++) {
                    if (cmd_out[i] == '\0') cmd_out[i] = ' ';
                }
                while (n > 0 && cmd_out[n - 1] == ' ') n--;
                cmd_out[n] = '\0';
            }
        }
        if (!cmd_out[0]) snprintf(cmd_out, cmd_cap, "pid %d", (int)fg);
    }
    return 1;
}

static void pty_close_slot(int idx) {
    if (idx < 0 || idx >= MAX_PTYS || !g_ptys[idx].active) return;
    PtySession *ps = &g_ptys[idx];
    if (ps->shell_pid > 0) {
        kill(-ps->shell_pid, SIGHUP);
        kill(ps->shell_pid, SIGHUP);
        usleep(40000);
        kill(-ps->shell_pid, SIGKILL);
        kill(ps->shell_pid, SIGKILL);
        waitpid(ps->shell_pid, NULL, WNOHANG);
    }
    if (ps->master_fd >= 0) close(ps->master_fd);
    memset(ps, 0, sizeof(*ps));
    ps->master_fd = -1;
}

static PtySession *pty_find_by_id(int id) {
    for (int i = 0; i < MAX_PTYS; i++) {
        if (g_ptys[i].active && g_ptys[i].id == id) return &g_ptys[i];
    }
    return NULL;
}

static void pty_reap_dead(void) {
    for (int i = 0; i < MAX_PTYS; i++) {
        if (!g_ptys[i].active) continue;
        int st = 0;
        pid_t r = waitpid(g_ptys[i].shell_pid, &st, WNOHANG);
        if (r == g_ptys[i].shell_pid) {
            /* Drain any final bytes before closing */
            char tmp[2048];
            ssize_t n;
            while ((n = read(g_ptys[i].master_fd, tmp, sizeof(tmp))) > 0) {
                pty_ring_push(&g_ptys[i], tmp, (size_t)n);
            }
            const char *msg = "\r\n\033[33m[会话已结束 · 点击新建或重连]\033[0m\r\n";
            pty_ring_push(&g_ptys[i], msg, strlen(msg));
            close(g_ptys[i].master_fd);
            g_ptys[i].master_fd = -1;
            g_ptys[i].shell_pid = -1;
        }
    }
}

static PtySession *pty_create(const char *init_cwd, const char *title, int cols, int rows) {
    int slot = -1;
    for (int i = 0; i < MAX_PTYS; i++) {
        if (!g_ptys[i].active) { slot = i; break; }
    }
    if (slot < 0) return NULL;

    int mfd = posix_openpt(O_RDWR | O_NOCTTY | O_CLOEXEC);
    if (mfd < 0) return NULL;
    if (grantpt(mfd) != 0 || unlockpt(mfd) != 0) { close(mfd); return NULL; }
    char *sname = ptsname(mfd);
    if (!sname) { close(mfd); return NULL; }
    char slave_path[128];
    snprintf(slave_path, sizeof(slave_path), "%s", sname);

    struct winsize ws;
    memset(&ws, 0, sizeof(ws));
    ws.ws_col = (unsigned short)(cols > 20 && cols < 300 ? cols : 112);
    ws.ws_row = (unsigned short)(rows > 5 && rows < 120 ? rows : 24);
    ioctl(mfd, TIOCSWINSZ, &ws);

    char start_dir[512] = "/opt/games/usr/appstore";
    if (init_cwd && init_cwd[0] == '/' && access(init_cwd, R_OK | X_OK) == 0) {
        sanitize_abs_path(init_cwd, start_dir, sizeof(start_dir));
    }

    pid_t pid = fork();
    if (pid < 0) { close(mfd); return NULL; }
    if (pid == 0) {
        signal(SIGPIPE, SIG_DFL);
        signal(SIGTERM, SIG_DFL);
        signal(SIGINT, SIG_DFL);
        signal(SIGCHLD, SIG_DFL);
        setsid();
        int sfd = open(slave_path, O_RDWR);
        if (sfd < 0) _exit(126);
        ioctl(sfd, TIOCSCTTY, 0);
        ioctl(sfd, TIOCSWINSZ, &ws);
        dup2(sfd, STDIN_FILENO);
        dup2(sfd, STDOUT_FILENO);
        dup2(sfd, STDERR_FILENO);
        if (sfd > 2) close(sfd);
        close(mfd);
        if (chdir(start_dir) != 0) { if (chdir("/") != 0) {} }
        setenv("TERM", "xterm-256color", 1);
        setenv("LANG", "C.UTF-8", 1);
        setenv("HOME", PLUGIN_DATA_DIR, 1);
        setenv("PATH", "/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin", 1);
        setenv("PS1", "\\[\\033[1;32m\\]root@tesla\\[\\033[0m\\]:\\[\\033[1;34m\\]\\w\\[\\033[0m\\]# ", 1);
        setenv("HISTCONTROL", "ignoredups", 1);
        execl("/bin/bash", "bash", "--norc", "-i", NULL);
        _exit(127);
    }

    int fl = fcntl(mfd, F_GETFL, 0);
    if (fl >= 0) fcntl(mfd, F_SETFL, fl | O_NONBLOCK);

    PtySession *ps = &g_ptys[slot];
    memset(ps, 0, sizeof(*ps));
    ps->active = 1;
    ps->id = g_next_pty_id++;
    if (title && *title) snprintf(ps->title, sizeof(ps->title), "%s", title);
    else snprintf(ps->title, sizeof(ps->title), "会话 %d · bash", ps->id);
    ps->master_fd = mfd;
    ps->shell_pid = pid;
    ps->created_at = time(NULL);

    char banner[256];
    int bl = snprintf(banner, sizeof(banner),
                      "\033[90m[cockpit-d v%s] 持久 PTY #%d (%s · PID %d · 关窗不掉线)\033[0m\r\n",
                      COCKPIT_VERSION, ps->id, slave_path, (int)pid);
    if (bl > 0) pty_ring_push(ps, banner, (size_t)bl);
    return ps;
}

static void write_heartbeat(void) {
    mkdir(SVC_RUN_DIR, 0755);
    int act = 0;
    for (int i = 0; i < MAX_PTYS; i++) if (g_ptys[i].active && g_ptys[i].master_fd >= 0) act++;
    char tmp[160];
    snprintf(tmp, sizeof(tmp), "%s.tmp", HEARTBEAT_PATH);
    int fd = open(tmp, O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0644);
    if (fd < 0) return;
    char buf[256];
    int n = snprintf(buf, sizeof(buf),
                     "{\"app_id\":\"root.cockpit\",\"ver\":\"%s\",\"pid\":%d,\"uid\":%d,\"port\":%d,\"active_ptys\":%d,\"ts\":%ld}\n",
                     COCKPIT_VERSION, (int)getpid(), (int)getuid(), COCKPIT_PORT, act, (long)time(NULL));
    if (n > 0) { ssize_t _w = write(fd, buf, (size_t)n); (void)_w; }
    close(fd);
    rename(tmp, HEARTBEAT_PATH);
}

/* ---------- File Type & Mode Formatting ---------- */
static void format_mode_str(mode_t m, char out[11]) {
    out[0] = S_ISDIR(m) ? 'd' : (S_ISLNK(m) ? 'l' : (S_ISCHR(m) ? 'c' : (S_ISBLK(m) ? 'b' : '-')));
    out[1] = (m & S_IRUSR) ? 'r' : '-';
    out[2] = (m & S_IWUSR) ? 'w' : '-';
    out[3] = (m & S_IXUSR) ? 'x' : '-';
    out[4] = (m & S_IRGRP) ? 'r' : '-';
    out[5] = (m & S_IWGRP) ? 'w' : '-';
    out[6] = (m & S_IXGRP) ? 'x' : '-';
    out[7] = (m & S_IROTH) ? 'r' : '-';
    out[8] = (m & S_IWOTH) ? 'w' : '-';
    out[9] = (m & S_IXOTH) ? 'x' : '-';
    out[10] = '\0';
}

static int ends_with_ci(const char *s, const char *suf) {
    size_t sl = strlen(s), fl = strlen(suf);
    if (sl < fl) return 0;
    return strcasecmp(s + sl - fl, suf) == 0;
}

static const char *classify_file_kind(const char *name, mode_t m) {
    if (S_ISDIR(m)) return "dir";
    if (ends_with_ci(name, ".tpkg.tar.gz")) return "tpkg";
    if (ends_with_ci(name, ".mp4") || ends_with_ci(name, ".webm") || ends_with_ci(name, ".mkv")) return "video";
    if (ends_with_ci(name, ".png") || ends_with_ci(name, ".jpg") || ends_with_ci(name, ".jpeg") || ends_with_ci(name, ".svg") || ends_with_ci(name, ".webp")) return "image";
    if (ends_with_ci(name, ".mp3") || ends_with_ci(name, ".wav") || ends_with_ci(name, ".ogg")) return "audio";
    if (ends_with_ci(name, ".json")) return "json";
    if (ends_with_ci(name, ".sh") || ends_with_ci(name, ".bash") || ends_with_ci(name, ".py")) return "script";
    if (ends_with_ci(name, ".log")) return "log";
    if (ends_with_ci(name, ".tar.gz") || ends_with_ci(name, ".tgz") || ends_with_ci(name, ".zip") || ends_with_ci(name, ".gz")) return "archive";
    if (ends_with_ci(name, ".txt") || ends_with_ci(name, ".md") || ends_with_ci(name, ".conf") || ends_with_ci(name, ".vars") ||
        ends_with_ci(name, ".cfg") || ends_with_ci(name, ".ini") || ends_with_ci(name, ".html") || ends_with_ci(name, ".css") ||
        ends_with_ci(name, ".js") || ends_with_ci(name, ".c") || ends_with_ci(name, ".h") || ends_with_ci(name, ".pub") ||
        ends_with_ci(name, ".sha256") || strcmp(name, "config") == 0 || strcmp(name, "fstab") == 0 || strcmp(name, "run") == 0 ||
        strcmp(name, "current_version") == 0 || strcmp(name, "product-release") == 0) return "text";
    if (m & (S_IXUSR | S_IXGRP | S_IXOTH)) return "binary";
    return "text";
}

typedef struct {
    char name[256];
    char target[256];
    mode_t mode;
    int is_dir;
    int is_link;
    long long size;
    long long mtime;
} DirEntry;

static int cmp_dir_entry(const void *a, const void *b) {
    const DirEntry *ea = (const DirEntry *)a;
    const DirEntry *eb = (const DirEntry *)b;
    if (ea->is_dir != eb->is_dir) return eb->is_dir - ea->is_dir;
    return strcasecmp(ea->name, eb->name);
}

/* Detect live Tesla USB mountpoint (/mnt/usb on 2025/2026 INFOZ, /mnt/media, /media fallback).
 * Strictly avoids sscanf/strtol/strtoul to stay GLIBC<=2.34 clean. */
static void detect_primary_usb_dir(char *out, size_t cap) {
    if (!out || cap < 8) return;
    out[0] = '\0';
    FILE *fp = fopen("/proc/mounts", "r");
    if (fp) {
        char line[1024];
        while (fgets(line, sizeof(line), fp) != NULL) {
            char *sp1 = strchr(line, ' ');
            if (!sp1) continue;
            *sp1 = '\0';
            char *mp = sp1 + 1;
            char *sp2 = strchr(mp, ' ');
            if (!sp2) continue;
            *sp2 = '\0';
            if (strncmp(line, "/dev/sd", 7) != 0) continue;
            if (strncmp(mp, "/mnt/", 5) != 0 && strncmp(mp, "/media/", 7) != 0 &&
                strncmp(mp, "/run/media/", 11) != 0) continue;
            if (strstr(mp, "dashcam-ecryptfs") != NULL) continue;
            struct stat st;
            if (stat(mp, &st) == 0 && S_ISDIR(st.st_mode)) {
                snprintf(out, cap, "%s", mp);
                fclose(fp);
                return;
            }
        }
        fclose(fp);
    }
    static const char *CANDS[] = { "/mnt/usb", "/mnt/media", "/mnt/lightshow", "/media" };
    for (size_t i = 0; i < sizeof(CANDS) / sizeof(CANDS[0]); i++) {
        struct stat st;
        if (stat(CANDS[i], &st) == 0 && S_ISDIR(st.st_mode)) {
            snprintf(out, cap, "%s", CANDS[i]);
            return;
        }
    }
    snprintf(out, cap, "/mnt/usb");
}

/* ---------- API Handlers ---------- */
static void handle_fs_mounts(int cfd) {
    char usb_dir[256];
    detect_primary_usb_dir(usb_dir, sizeof(usb_dir));
    struct { const char *id; const char *label; const char *path; } BMS[] = {
        { "media", "U 盘与外设", usb_dir },
        { "usr",   "商店与应用", "/opt/games/usr/appstore" },
        { "var",   "应用数据区", "/opt/games/var" },
        { "log",   "系统运行日志", "/var/log" },
        { "run",   "内存运行态", "/run/appstore" },
        { "root",  "车机根分区", "/" }
    };
    StrBuf sb;
    sb_init(&sb, 2048);
    sb_append(&sb, "{\"ok\":true,\"version\":");
    sb_append_json_cstr(&sb, COCKPIT_VERSION);
    sb_append(&sb, ",\"permission_level\":");
    sb_append_json_cstr(&sb, g_auth_level);
    sb_append(&sb, ",\"is_l4\":");
    sb_append(&sb, is_l4_granted() ? "true" : "false");
    sb_append(&sb, ",\"mounts\":[");
    for (size_t i = 0; i < sizeof(BMS) / sizeof(BMS[0]); i++) {
        if (i > 0) sb_append_char(&sb, ',');
        struct stat st;
        int exists = (stat(BMS[i].path, &st) == 0 && S_ISDIR(st.st_mode));
        int rw = exists ? path_is_writable_fs(BMS[i].path) : 0;
        unsigned long long free_b = 0, tot_b = 0;
        int pct = 0;
        struct statvfs sv;
        if (exists && statvfs(BMS[i].path, &sv) == 0 && sv.f_blocks > 0) {
            tot_b = (unsigned long long)sv.f_blocks * (unsigned long long)sv.f_frsize;
            free_b = (unsigned long long)sv.f_bavail * (unsigned long long)sv.f_frsize;
            unsigned long long used_b = tot_b > free_b ? (tot_b - free_b) : 0;
            pct = (int)((used_b * 100ULL) / (tot_b ? tot_b : 1ULL));
        }
        sb_append(&sb, "{\"id\":"); sb_append_json_cstr(&sb, BMS[i].id);
        sb_append(&sb, ",\"label\":"); sb_append_json_cstr(&sb, BMS[i].label);
        sb_append(&sb, ",\"path\":"); sb_append_json_cstr(&sb, BMS[i].path);
        sb_append(&sb, ",\"exists\":"); sb_append(&sb, exists ? "true" : "false");
        sb_append(&sb, ",\"rw\":"); sb_append(&sb, rw ? "true" : "false");
        sb_append(&sb, ",\"free_bytes\":"); sb_append_u64(&sb, free_b);
        sb_append(&sb, ",\"total_bytes\":"); sb_append_u64(&sb, tot_b);
        sb_append(&sb, ",\"used_pct\":"); sb_append_i64(&sb, pct);
        sb_append_char(&sb, '}');
    }
    sb_append(&sb, "]}");
    send_json(cfd, 200, "OK", sb.buf);
    sb_free(&sb);
}

static void handle_fs_list(int cfd, const char *req_path) {
    char raw[1024] = "/opt/games/usr/appstore", clean[1024];
    get_query_param(req_path, "path", raw, sizeof(raw));
    if (!raw[0]) snprintf(raw, sizeof(raw), "/opt/games/usr/appstore");
    if (!sanitize_abs_path(raw, clean, sizeof(clean))) { send_err(cfd, 400, "Bad Request", "无效路径"); return; }
    if (!is_l4_granted() && !is_l3_readable_path(clean)) {
        send_err(cfd, 403, "Forbidden", "当前为 L3 只读权限，仅允许浏览 /mnt/usb、/mnt/media、/media、/opt/games/{usr,var}、/run/appstore、/var/log");
        return;
    }

    DIR *d = opendir(clean);
    if (!d) { send_err(cfd, 404, "Not Found", strerror(errno)); return; }

    DirEntry *arr = calloc(1024, sizeof(DirEntry));
    int cnt = 0;
    struct dirent *ent;
    while (arr && (ent = readdir(d)) != NULL && cnt < 1024) {
        if (strcmp(ent->d_name, ".") == 0 || strcmp(ent->d_name, "..") == 0) continue;
        char full[1400];
        if (strcmp(clean, "/") == 0) snprintf(full, sizeof(full), "/%s", ent->d_name);
        else snprintf(full, sizeof(full), "%s/%s", clean, ent->d_name);

        struct stat lst, st;
        if (lstat(full, &lst) != 0) continue;
        DirEntry *e = &arr[cnt];
        snprintf(e->name, sizeof(e->name), "%s", ent->d_name);
        e->mode = lst.st_mode;
        e->is_link = S_ISLNK(lst.st_mode) ? 1 : 0;
        if (e->is_link) {
            ssize_t tl = readlink(full, e->target, sizeof(e->target) - 1);
            if (tl > 0) e->target[tl] = '\0';
            if (stat(full, &st) == 0) {
                e->is_dir = S_ISDIR(st.st_mode) ? 1 : 0;
                e->size = (long long)st.st_size;
            } else {
                e->is_dir = 0;
                e->size = (long long)lst.st_size;
            }
        } else {
            e->is_dir = S_ISDIR(lst.st_mode) ? 1 : 0;
            e->size = (long long)lst.st_size;
        }
        e->mtime = (long long)lst.st_mtime;
        cnt++;
    }
    closedir(d);
    if (arr && cnt > 1) qsort(arr, (size_t)cnt, sizeof(DirEntry), cmp_dir_entry);

    int rw = path_is_writable_fs(clean);
    unsigned long long free_b = 0;
    struct statvfs sv;
    if (statvfs(clean, &sv) == 0) free_b = (unsigned long long)sv.f_bavail * (unsigned long long)sv.f_frsize;

    StrBuf sb;
    sb_init(&sb, 8192);
    sb_append(&sb, "{\"ok\":true,\"path\":"); sb_append_json_cstr(&sb, clean);
    sb_append(&sb, ",\"rw\":"); sb_append(&sb, (rw && is_l4_granted()) ? "true" : "false");
    sb_append(&sb, ",\"fs_rw\":"); sb_append(&sb, rw ? "true" : "false");
    sb_append(&sb, ",\"free_bytes\":"); sb_append_u64(&sb, free_b);
    sb_append(&sb, ",\"entries\":[");
    for (int i = 0; i < cnt; i++) {
        if (i > 0) sb_append_char(&sb, ',');
        char mstr[11], moct[8];
        format_mode_str(arr[i].mode, mstr);
        snprintf(moct, sizeof(moct), "%04o", (unsigned)(arr[i].mode & 07777));
        const char *kind = arr[i].is_dir ? "dir" : classify_file_kind(arr[i].name, arr[i].mode);
        sb_append(&sb, "{\"name\":"); sb_append_json_cstr(&sb, arr[i].name);
        sb_append(&sb, ",\"type\":"); sb_append_json_cstr(&sb, arr[i].is_dir ? "dir" : (arr[i].is_link ? "link" : "file"));
        sb_append(&sb, ",\"kind\":"); sb_append_json_cstr(&sb, kind);
        sb_append(&sb, ",\"size\":"); sb_append_i64(&sb, arr[i].size);
        sb_append(&sb, ",\"mode_str\":"); sb_append_json_cstr(&sb, mstr);
        sb_append(&sb, ",\"mode_oct\":"); sb_append_json_cstr(&sb, moct);
        sb_append(&sb, ",\"mtime\":"); sb_append_i64(&sb, arr[i].mtime);
        if (arr[i].is_link && arr[i].target[0]) {
            sb_append(&sb, ",\"target\":"); sb_append_json_cstr(&sb, arr[i].target);
        }
        sb_append_char(&sb, '}');
    }
    sb_append(&sb, "]}");
    free(arr);
    send_json(cfd, 200, "OK", sb.buf);
    sb_free(&sb);
}

static void handle_fs_read(int cfd, const char *req_path) {
    char raw[1024] = "", clean[1024], tail_s[16] = "0";
    get_query_param(req_path, "path", raw, sizeof(raw));
    get_query_param(req_path, "tail", tail_s, sizeof(tail_s));
    if (!sanitize_abs_path(raw, clean, sizeof(clean))) { send_err(cfd, 400, "Bad Request", "无效路径"); return; }
    if (!is_l4_granted() && !is_l3_readable_path(clean)) { send_err(cfd, 403, "Forbidden", "L3 权限限制"); return; }

    struct stat st;
    if (stat(clean, &st) != 0 || S_ISDIR(st.st_mode)) { send_err(cfd, 404, "Not Found", "文件不存在或是目录"); return; }

    int fd = open(clean, O_RDONLY | O_CLOEXEC);
    if (fd < 0) { send_err(cfd, 403, "Forbidden", strerror(errno)); return; }

    unsigned char sniff[4096];
    ssize_t sn = read(fd, sniff, sizeof(sniff));
    int is_bin = 0;
    const char *desc = "UTF-8 文本文件";
    if (sn >= 4 && sniff[0] == 0x7f && sniff[1] == 'E' && sniff[2] == 'L' && sniff[3] == 'F') {
        is_bin = 1; desc = "ELF 64-bit Linux 二进制文件";
    } else if (sn >= 2 && sniff[0] == 0x1f && sniff[1] == 0x8b) {
        is_bin = 1; desc = "gzip / tar.gz 压缩归档包";
    } else if (sn >= 4 && sniff[0] == 0x89 && sniff[1] == 'P' && sniff[2] == 'N' && sniff[3] == 'G') {
        is_bin = 1; desc = "PNG 图像文件";
    } else if (sn >= 8 && sniff[4] == 'f' && sniff[5] == 't' && sniff[6] == 'y' && sniff[7] == 'p') {
        is_bin = 1; desc = "MP4 视频媒体文件";
    } else {
        for (ssize_t i = 0; i < sn; i++) {
            if (sniff[i] == 0x00) { is_bin = 1; desc = "二进制数据文件"; break; }
        }
    }

    char mstr[11], moct[8];
    format_mode_str(st.st_mode, mstr);
    snprintf(moct, sizeof(moct), "%04o", (unsigned)(st.st_mode & 07777));
    int rw = path_is_writable_fs(clean) && is_l4_granted();

    StrBuf sb;
    sb_init(&sb, 4096);
    sb_append(&sb, "{\"ok\":true,\"path\":"); sb_append_json_cstr(&sb, clean);
    sb_append(&sb, ",\"size\":"); sb_append_i64(&sb, (long long)st.st_size);
    sb_append(&sb, ",\"mode_str\":"); sb_append_json_cstr(&sb, mstr);
    sb_append(&sb, ",\"mode_oct\":"); sb_append_json_cstr(&sb, moct);
    sb_append(&sb, ",\"mtime\":"); sb_append_i64(&sb, (long long)st.st_mtime);
    sb_append(&sb, ",\"rw\":"); sb_append(&sb, rw ? "true" : "false");
    sb_append(&sb, ",\"is_binary\":"); sb_append(&sb, is_bin ? "true" : "false");
    sb_append(&sb, ",\"desc\":"); sb_append_json_cstr(&sb, desc);

    if (is_bin) {
        close(fd);
        if (st.st_size <= 32 * 1024 * 1024) {
            char sha_out[160] = {0};
            char *av[] = { "sha256sum", clean, NULL };
            if (run_argv_capture(av, sha_out, sizeof(sha_out)) == 0) {
                char *sp = strchr(sha_out, ' ');
                if (sp) *sp = '\0';
                sb_append(&sb, ",\"sha256\":"); sb_append_json_cstr(&sb, sha_out);
            }
        }
        sb_append(&sb, ",\"content\":\"\"}");
        send_json(cfd, 200, "OK", sb.buf);
        sb_free(&sb);
        return;
    }

    int want_tail = (tail_s[0] == '1');
    off_t fsz = st.st_size;
    int truncated = 0;
    size_t to_read = (size_t)fsz;
    if (to_read > MAX_READ_TEXT) {
        truncated = 1;
        to_read = MAX_READ_TEXT;
        if (want_tail) lseek(fd, fsz - (off_t)MAX_READ_TEXT, SEEK_SET);
        else lseek(fd, 0, SEEK_SET);
    } else {
        lseek(fd, 0, SEEK_SET);
    }
    char *tbuf = malloc(to_read + 1);
    size_t got = 0;
    if (tbuf) {
        while (got < to_read) {
            ssize_t r = read(fd, tbuf + got, to_read - got);
            if (r <= 0) break;
            got += (size_t)r;
        }
        tbuf[got] = '\0';
    }
    close(fd);
    sb_append(&sb, ",\"truncated\":"); sb_append(&sb, truncated ? "true" : "false");
    sb_append(&sb, ",\"content\":"); sb_append_json_str(&sb, tbuf ? tbuf : "", got);
    sb_append_char(&sb, '}');
    free(tbuf);
    send_json(cfd, 200, "OK", sb.buf);
    sb_free(&sb);
}

static void handle_fs_write(int cfd, const char *body) {
    if (!is_l4_granted()) { send_err(cfd, 403, "Forbidden", "当前为 L3 只读权限，需在 PlaidBox 授予 L4 权限以保存编辑"); return; }
    char raw[1024] = "", clean[1024];
    if (!extract_json_str(body, "path", raw, sizeof(raw)) || !sanitize_abs_path(raw, clean, sizeof(clean))) {
        send_err(cfd, 400, "Bad Request", "缺少有效文件路径");
        return;
    }
    if (!path_is_writable_fs(clean)) {
        send_err(cfd, 403, "Forbidden", "只读文件系统（SquashFS 系统保护），拒绝写入");
        return;
    }
    char *content = malloc(MAX_REQ_BYTES);
    if (!content) { send_err(cfd, 500, "Internal Server Error", "oom"); return; }
    size_t clen = 0;
    if (!extract_json_str_len(body, "content", content, MAX_REQ_BYTES, &clen)) {
        free(content);
        send_err(cfd, 400, "Bad Request", "缺少 content 字段");
        return;
    }

    struct stat st;
    int existed = (stat(clean, &st) == 0);
    char tmp[1100];
    snprintf(tmp, sizeof(tmp), "%s.cockpit.tmp.%d", clean, (int)getpid());
    int fd = open(tmp, O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, existed ? (st.st_mode & 07777) : 0644);
    if (fd < 0) {
        free(content);
        send_err(cfd, 403, "Forbidden", strerror(errno));
        return;
    }
    size_t wpos = 0;
    while (wpos < clen) {
        ssize_t nw = write(fd, content + wpos, clen - wpos);
        if (nw <= 0) { close(fd); unlink(tmp); free(content); send_err(cfd, 500, "Internal Server Error", "写入失败"); return; }
        wpos += (size_t)nw;
    }
    fsync(fd);
    close(fd);
    free(content);
    if (existed) {
        chmod(tmp, st.st_mode & 07777);
        if (chown(tmp, st.st_uid, st.st_gid) != 0) {}
    }
    if (rename(tmp, clean) != 0) {
        unlink(tmp);
        send_err(cfd, 500, "Internal Server Error", strerror(errno));
        return;
    }
    StrBuf sb;
    sb_init(&sb, 256);
    sb_append(&sb, "{\"ok\":true,\"path\":"); sb_append_json_cstr(&sb, clean);
    sb_append(&sb, ",\"bytes\":"); sb_append_u64(&sb, clen);
    sb_append(&sb, ",\"message\":\"已原子保存文件\"}");
    send_json(cfd, 200, "OK", sb.buf);
    sb_free(&sb);
}

static void handle_fs_op(int cfd, const char *body) {
    if (!is_l4_granted()) { send_err(cfd, 403, "Forbidden", "当前为 L3 只读权限，需在 PlaidBox 授予 L4 权限以执行文件操作"); return; }
    char op[32] = "";
    if (!extract_json_str(body, "op", op, sizeof(op))) { send_err(cfd, 400, "Bad Request", "缺少 op 字段"); return; }

    char out[4096] = {0};
    if (strcmp(op, "mkdir") == 0 || strcmp(op, "touch") == 0) {
        char raw[512] = "", clean[512];
        if (!extract_json_str(body, "path", raw, sizeof(raw)) || !sanitize_abs_path(raw, clean, sizeof(clean))) {
            send_err(cfd, 400, "Bad Request", "无效路径"); return;
        }
        if (!path_is_writable_fs(clean)) { send_err(cfd, 403, "Forbidden", "只读分区不可新建"); return; }
        int rc = 0;
        if (strcmp(op, "mkdir") == 0) rc = (mkdir(clean, 0755) == 0) ? 0 : -1;
        else {
            int fd = open(clean, O_WRONLY | O_CREAT | O_CLOEXEC, 0644);
            if (fd >= 0) { close(fd); rc = 0; } else rc = -1;
        }
        if (rc != 0) { send_err(cfd, 500, "Internal Server Error", strerror(errno)); return; }
        send_json(cfd, 200, "OK", strcmp(op, "mkdir") == 0 ? "{\"ok\":true,\"message\":\"文件夹已创建\"}" : "{\"ok\":true,\"message\":\"文件已创建\"}");
        return;
    }

    if (strcmp(op, "rename") == 0) {
        char rs[512] = "", rd[512] = "", cs[512], cd[512];
        if (!extract_json_str(body, "src", rs, sizeof(rs)) || !extract_json_str(body, "dst", rd, sizeof(rd)) ||
            !sanitize_abs_path(rs, cs, sizeof(cs)) || !sanitize_abs_path(rd, cd, sizeof(cd))) {
            send_err(cfd, 400, "Bad Request", "无效源或目标路径"); return;
        }
        if (is_protected_delete_path(cs)) { send_err(cfd, 403, "Forbidden", "安全护栏：禁止重命名系统核心根目录"); return; }
        if (!path_is_writable_fs(cs) || !path_is_writable_fs(cd)) { send_err(cfd, 403, "Forbidden", "只读分区不可操作"); return; }
        if (rename(cs, cd) != 0) { send_err(cfd, 500, "Internal Server Error", strerror(errno)); return; }
        send_json(cfd, 200, "OK", "{\"ok\":true,\"message\":\"重命名成功\"}");
        return;
    }

    if (strcmp(op, "chmod") == 0) {
        char raw[512] = "", clean[512], ms[16] = "";
        mode_t m = 0;
        if (!extract_json_str(body, "path", raw, sizeof(raw)) || !sanitize_abs_path(raw, clean, sizeof(clean)) ||
            !extract_json_str(body, "mode", ms, sizeof(ms)) || !parse_octal_mode(ms, &m)) {
            send_err(cfd, 400, "Bad Request", "无效路径或八进制权限位"); return;
        }
        if (!path_is_writable_fs(clean)) { send_err(cfd, 403, "Forbidden", "只读分区不可修改权限"); return; }
        if (chmod(clean, m) != 0) { send_err(cfd, 500, "Internal Server Error", strerror(errno)); return; }
        send_json(cfd, 200, "OK", "{\"ok\":true,\"message\":\"权限位已更新\"}");
        return;
    }

    if (strcmp(op, "clear_log") == 0) {
        char raw[512] = "", clean[512];
        if (!extract_json_str(body, "path", raw, sizeof(raw)) || !sanitize_abs_path(raw, clean, sizeof(clean))) {
            send_err(cfd, 400, "Bad Request", "无效路径"); return;
        }
        if (!path_is_writable_fs(clean)) { send_err(cfd, 403, "Forbidden", "只读分区不可清空"); return; }
        if (truncate(clean, 0) != 0) { send_err(cfd, 500, "Internal Server Error", strerror(errno)); return; }
        send_json(cfd, 200, "OK", "{\"ok\":true,\"message\":\"日志文件已清空\"}");
        return;
    }

    if (strcmp(op, "delete") == 0) {
        char srcs[32][512];
        int cnt = extract_json_str_array(body, "paths", srcs, 32);
        if (cnt <= 0) { send_err(cfd, 400, "Bad Request", "未指定待删除路径"); return; }
        for (int i = 0; i < cnt; i++) {
            char clean[512];
            if (!sanitize_abs_path(srcs[i], clean, sizeof(clean))) { send_err(cfd, 400, "Bad Request", "非法路径"); return; }
            if (is_protected_delete_path(clean)) {
                send_err(cfd, 403, "Forbidden", "安全护栏已拦截：禁止删除系统核心根目录或挂载点");
                return;
            }
            if (!path_is_writable_fs(clean)) { send_err(cfd, 403, "Forbidden", "只读分区不可删除"); return; }
        }
        for (int i = 0; i < cnt; i++) {
            char clean[512];
            sanitize_abs_path(srcs[i], clean, sizeof(clean));
            char *av[] = { "rm", "-rf", "--", clean, NULL };
            if (run_argv_capture(av, out, sizeof(out)) != 0) {
                send_err(cfd, 500, "Internal Server Error", out[0] ? out : "删除失败");
                return;
            }
        }
        send_json(cfd, 200, "OK", "{\"ok\":true,\"message\":\"已安全删除选中项\"}");
        return;
    }

    if (strcmp(op, "copy") == 0 || strcmp(op, "move") == 0) {
        char srcs[32][512], raw_dst[512] = "", clean_dst[512];
        int cnt = extract_json_str_array(body, "sources", srcs, 32);
        if (cnt <= 0 || !extract_json_str(body, "dst_dir", raw_dst, sizeof(raw_dst)) ||
            !sanitize_abs_path(raw_dst, clean_dst, sizeof(clean_dst))) {
            send_err(cfd, 400, "Bad Request", "缺少源列表或目标目录"); return;
        }
        if (!path_is_writable_fs(clean_dst)) { send_err(cfd, 403, "Forbidden", "目标目录为只读分区"); return; }
        int is_mv = (strcmp(op, "move") == 0);
        for (int i = 0; i < cnt; i++) {
            char cs[512];
            if (!sanitize_abs_path(srcs[i], cs, sizeof(cs))) continue;
            if (is_mv && is_protected_delete_path(cs)) { send_err(cfd, 403, "Forbidden", "禁止移动核心根目录"); return; }
            char *av_cp[] = { "cp", "-a", "--", cs, clean_dst, NULL };
            char *av_mv[] = { "mv", "--", cs, clean_dst, NULL };
            if (run_argv_capture(is_mv ? av_mv : av_cp, out, sizeof(out)) != 0) {
                send_err(cfd, 500, "Internal Server Error", out[0] ? out : "操作失败");
                return;
            }
        }
        send_json(cfd, 200, "OK", is_mv ? "{\"ok\":true,\"message\":\"移动完成\"}" : "{\"ok\":true,\"message\":\"复制完成\"}");
        return;
    }

    if (strcmp(op, "export_usb") == 0) {
        char srcs[32][512];
        int cnt = extract_json_str_array(body, "sources", srcs, 32);
        if (cnt <= 0) { send_err(cfd, 400, "Bad Request", "未选择要导出的文件"); return; }
        /* Find writable USB mount (/mnt/usb, /mnt/media subdirs, /mnt/lightshow, /media subdirs, /media) */
        char usb_dst[560] = "";
        char primary_usb[256];
        detect_primary_usb_dir(primary_usb, sizeof(primary_usb));
        struct stat pst;
        if (primary_usb[0] && stat(primary_usb, &pst) == 0 && S_ISDIR(pst.st_mode) && path_is_writable_fs(primary_usb)) {
            snprintf(usb_dst, sizeof(usb_dst), "%s/PlaidBox-Export", primary_usb);
            mkdir(usb_dst, 0755);
        }
        if (!usb_dst[0]) {
            static const char *USB_PARENTS[] = { "/mnt/media", "/media" };
            for (size_t pi = 0; pi < sizeof(USB_PARENTS) / sizeof(USB_PARENTS[0]) && !usb_dst[0]; pi++) {
                DIR *md = opendir(USB_PARENTS[pi]);
                if (!md) continue;
                struct dirent *ent;
                while ((ent = readdir(md)) != NULL) {
                    if (ent->d_name[0] == '.') continue;
                    char cand[512];
                    snprintf(cand, sizeof(cand), "%s/%s", USB_PARENTS[pi], ent->d_name);
                    struct stat st;
                    if (stat(cand, &st) == 0 && S_ISDIR(st.st_mode) && path_is_writable_fs(cand)) {
                        snprintf(usb_dst, sizeof(usb_dst), "%s/PlaidBox-Export", cand);
                        mkdir(usb_dst, 0755);
                        break;
                    }
                }
                closedir(md);
            }
        }
        if (!usb_dst[0]) {
            static const char *DIRECT_USBS[] = { "/mnt/usb", "/mnt/lightshow", "/media" };
            for (size_t di = 0; di < sizeof(DIRECT_USBS) / sizeof(DIRECT_USBS[0]); di++) {
                struct stat st;
                if (stat(DIRECT_USBS[di], &st) == 0 && S_ISDIR(st.st_mode) && path_is_writable_fs(DIRECT_USBS[di])) {
                    snprintf(usb_dst, sizeof(usb_dst), "%s/PlaidBox-Export", DIRECT_USBS[di]);
                    mkdir(usb_dst, 0755);
                    break;
                }
            }
        }
        if (!usb_dst[0]) {
            send_err(cfd, 400, "Bad Request", "未检测到可写 U 盘挂载点 (/mnt/usb 或 /media)，请插入手套箱 U 盘后重试");
            return;
        }
        for (int i = 0; i < cnt; i++) {
            char cs[512];
            if (!sanitize_abs_path(srcs[i], cs, sizeof(cs))) continue;
            char *av[] = { "cp", "-a", "--", cs, usb_dst, NULL };
            if (run_argv_capture(av, out, sizeof(out)) != 0) {
                send_err(cfd, 500, "Internal Server Error", out[0] ? out : "导出 U 盘失败");
                return;
            }
        }
        sync();
        StrBuf sb;
        sb_init(&sb, 256);
        sb_append(&sb, "{\"ok\":true,\"dst\":"); sb_append_json_cstr(&sb, usb_dst);
        sb_append(&sb, ",\"message\":");
        char msg[600];
        snprintf(msg, sizeof(msg), "已导出 %d 项到 U 盘目录 %s 并完成 sync", cnt, usb_dst);
        sb_append_json_cstr(&sb, msg);
        sb_append_char(&sb, '}');
        send_json(cfd, 200, "OK", sb.buf);
        sb_free(&sb);
        return;
    }

    if (strcmp(op, "tar_pack") == 0) {
        char srcs[32][512], raw_cwd[512] = "", clean_cwd[512], arch_name[128] = "archive.tar.gz";
        int cnt = extract_json_str_array(body, "names", srcs, 32);
        extract_json_str(body, "cwd", raw_cwd, sizeof(raw_cwd));
        extract_json_str(body, "archive_name", arch_name, sizeof(arch_name));
        if (cnt <= 0 || !sanitize_abs_path(raw_cwd, clean_cwd, sizeof(clean_cwd)) || strchr(arch_name, '/') != NULL) {
            send_err(cfd, 400, "Bad Request", "打包参数无效"); return;
        }
        if (!path_is_writable_fs(clean_cwd)) { send_err(cfd, 403, "Forbidden", "当前目录只读"); return; }
        char arch_path[700];
        snprintf(arch_path, sizeof(arch_path), "%s/%s", clean_cwd, arch_name);
        char *av[40];
        int ac = 0;
        av[ac++] = "tar"; av[ac++] = "-czf"; av[ac++] = arch_path; av[ac++] = "-C"; av[ac++] = clean_cwd;
        for (int i = 0; i < cnt && ac < 39; i++) {
            if (strchr(srcs[i], '/') == NULL && strcmp(srcs[i], "..") != 0) av[ac++] = srcs[i];
        }
        av[ac] = NULL;
        if (run_argv_capture(av, out, sizeof(out)) != 0) {
            send_err(cfd, 500, "Internal Server Error", out[0] ? out : "tar 打包失败");
            return;
        }
        send_json(cfd, 200, "OK", "{\"ok\":true,\"message\":\"已打包生成 .tar.gz 归档\"}");
        return;
    }

    if (strcmp(op, "install_tpkg") == 0) {
        char raw[512] = "", clean[512];
        if (!extract_json_str(body, "path", raw, sizeof(raw)) || !sanitize_abs_path(raw, clean, sizeof(clean))) {
            send_err(cfd, 400, "Bad Request", "无效安装包路径"); return;
        }
        char *av[] = { "bash", CTL_SCRIPT, "install-archive", clean, NULL };
        int rc = run_argv_capture(av, out, sizeof(out));
        if (out[0] == '{') {
            send_json(cfd, rc == 0 ? 200 : (rc == 43 ? 403 : 400), rc == 0 ? "OK" : "Error", out);
        } else {
            send_err(cfd, rc == 0 ? 200 : 400, "Error", out[0] ? out : "安装返回异常");
        }
        return;
    }

    send_err(cfd, 400, "Bad Request", "未知文件操作 op");
}

static const char *mime_for_path(const char *p) {
    if (ends_with_ci(p, ".mp4")) return "video/mp4";
    if (ends_with_ci(p, ".webm")) return "video/webm";
    if (ends_with_ci(p, ".png")) return "image/png";
    if (ends_with_ci(p, ".jpg") || ends_with_ci(p, ".jpeg")) return "image/jpeg";
    if (ends_with_ci(p, ".svg")) return "image/svg+xml";
    if (ends_with_ci(p, ".webp")) return "image/webp";
    if (ends_with_ci(p, ".mp3")) return "audio/mpeg";
    if (ends_with_ci(p, ".wav")) return "audio/wav";
    return "application/octet-stream";
}

static void handle_fs_stream(int cfd, const char *req_path, const char *range_hdr) {
    char raw[1024] = "", clean[1024];
    get_query_param(req_path, "path", raw, sizeof(raw));
    if (!sanitize_abs_path(raw, clean, sizeof(clean))) { send_err(cfd, 400, "Bad Request", "无效路径"); return; }
    if (!is_l4_granted() && !is_l3_readable_path(clean)) { send_err(cfd, 403, "Forbidden", "L3 权限限制"); return; }

    struct stat st;
    if (stat(clean, &st) != 0 || !S_ISREG(st.st_mode)) { send_err(cfd, 404, "Not Found", "文件不存在"); return; }
    int fd = open(clean, O_RDONLY | O_CLOEXEC);
    if (fd < 0) { send_err(cfd, 403, "Forbidden", strerror(errno)); return; }

    off_t fsz = st.st_size;
    off_t r_start = 0, r_end = fsz > 0 ? (fsz - 1) : 0;
    int partial = 0;

    if (range_hdr && strncasecmp(range_hdr, "bytes=", 6) == 0) {
        const char *rp = range_hdr + 6;
        const char *dash = strchr(rp, '-');
        if (dash) {
            if (dash > rp) r_start = (off_t)parse_u64_manual(rp, 0);
            if (dash[1] >= '0' && dash[1] <= '9') r_end = (off_t)parse_u64_manual(dash + 1, (uint64_t)(fsz - 1));
            if (r_start < 0) r_start = 0;
            if (r_end >= fsz) r_end = fsz > 0 ? (fsz - 1) : 0;
            if (r_start <= r_end && fsz > 0) partial = 1;
        }
    }
    off_t send_len = fsz > 0 ? (r_end - r_start + 1) : 0;
    lseek(fd, r_start, SEEK_SET);

    char hdr[512];
    int hlen;
    if (partial) {
        hlen = snprintf(hdr, sizeof(hdr),
            "HTTP/1.1 206 Partial Content\r\n"
            "Content-Type: %s\r\n"
            "Accept-Ranges: bytes\r\n"
            "Content-Range: bytes %lld-%lld/%lld\r\n"
            "Content-Length: %lld\r\n"
            "Access-Control-Allow-Origin: *\r\n"
            "Connection: close\r\n\r\n",
            mime_for_path(clean), (long long)r_start, (long long)r_end, (long long)fsz, (long long)send_len);
    } else {
        hlen = snprintf(hdr, sizeof(hdr),
            "HTTP/1.1 200 OK\r\n"
            "Content-Type: %s\r\n"
            "Accept-Ranges: bytes\r\n"
            "Content-Length: %lld\r\n"
            "Access-Control-Allow-Origin: *\r\n"
            "Connection: close\r\n\r\n",
            mime_for_path(clean), (long long)send_len);
    }
    if (hlen > 0) send_all(cfd, hdr, (size_t)hlen);

    char chunk[65536];
    off_t rem = send_len;
    while (rem > 0) {
        size_t want = rem > (off_t)sizeof(chunk) ? sizeof(chunk) : (size_t)rem;
        ssize_t r = read(fd, chunk, want);
        if (r <= 0) break;
        send_all(cfd, chunk, (size_t)r);
        rem -= r;
    }
    close(fd);
}

/* ---------- PTY HTTP Handlers ---------- */
static void append_pty_meta_json(StrBuf *sb, const PtySession *ps) {
    char cwd[512], bcmd[256];
    pty_get_cwd(ps, cwd, sizeof(cwd));
    int busy = pty_check_busy(ps, bcmd, sizeof(bcmd), NULL);
    sb_append(sb, "{\"id\":"); sb_append_i64(sb, ps->id);
    sb_append(sb, ",\"title\":"); sb_append_json_cstr(sb, ps->title);
    sb_append(sb, ",\"pid\":"); sb_append_i64(sb, (long long)ps->shell_pid);
    sb_append(sb, ",\"alive\":"); sb_append(sb, ps->master_fd >= 0 ? "true" : "false");
    sb_append(sb, ",\"cwd\":"); sb_append_json_cstr(sb, cwd);
    sb_append(sb, ",\"busy\":"); sb_append(sb, busy ? "true" : "false");
    sb_append(sb, ",\"busy_cmd\":"); sb_append_json_cstr(sb, bcmd);
    sb_append(sb, ",\"seq\":"); sb_append_u64(sb, ps->total_written);
    sb_append_char(sb, '}');
}

static void handle_pty_list(int cfd, const char *req_path) {
    if (!is_l4_granted()) { send_err(cfd, 403, "Forbidden", "当前为 L3 只读权限，需 L4 权限启用真终端"); return; }
    pty_reap_dead();
    char ac[16] = "", icwd[512] = "";
    get_query_param(req_path, "autocreate", ac, sizeof(ac));
    get_query_param(req_path, "cwd", icwd, sizeof(icwd));

    int alive_cnt = 0;
    for (int i = 0; i < MAX_PTYS; i++) if (g_ptys[i].active) alive_cnt++;
    if (alive_cnt == 0 && ac[0] == '1') {
        pty_create(icwd[0] ? icwd : "/opt/games/usr/appstore", NULL, 112, 24);
    }

    StrBuf sb;
    sb_init(&sb, 2048);
    sb_append(&sb, "{\"ok\":true,\"sessions\":[");
    int first = 1;
    for (int i = 0; i < MAX_PTYS; i++) {
        if (!g_ptys[i].active) continue;
        if (!first) sb_append_char(&sb, ',');
        first = 0;
        append_pty_meta_json(&sb, &g_ptys[i]);
    }
    sb_append(&sb, "]}");
    send_json(cfd, 200, "OK", sb.buf);
    sb_free(&sb);
}

static void handle_pty_create(int cfd, const char *body) {
    if (!is_l4_granted()) { send_err(cfd, 403, "Forbidden", "需 L4 权限启用真终端"); return; }
    pty_reap_dead();
    char cwd[512] = "", title[64] = "";
    extract_json_str(body, "cwd", cwd, sizeof(cwd));
    extract_json_str(body, "title", title, sizeof(title));
    int cols = (int)extract_json_i64(body, "cols", 112);
    int rows = (int)extract_json_i64(body, "rows", 24);
    PtySession *ps = pty_create(cwd, title, cols, rows);
    if (!ps) { send_err(cfd, 400, "Bad Request", "PTY 会话数量已达上限 (6) 或分配失败"); return; }
    StrBuf sb;
    sb_init(&sb, 512);
    sb_append(&sb, "{\"ok\":true,\"session\":");
    append_pty_meta_json(&sb, ps);
    sb_append_char(&sb, '}');
    send_json(cfd, 200, "OK", sb.buf);
    sb_free(&sb);
}

static void handle_pty_poll(int cfd, const char *req_path) {
    if (!is_l4_granted()) { send_err(cfd, 403, "Forbidden", "需 L4 权限"); return; }
    pty_reap_dead();
    char id_s[16] = "0", since_s[32] = "0";
    get_query_param(req_path, "id", id_s, sizeof(id_s));
    get_query_param(req_path, "since", since_s, sizeof(since_s));
    int id = (int)parse_i64_manual(id_s, 0);
    uint64_t since = parse_u64_manual(since_s, 0);
    PtySession *ps = pty_find_by_id(id);
    if (!ps) { send_err(cfd, 404, "Not Found", "会话不存在"); return; }

    /* Non-blocking drain any pending PTY output right now */
    if (ps->master_fd >= 0) {
        char tmp[4096];
        ssize_t n;
        while ((n = read(ps->master_fd, tmp, sizeof(tmp))) > 0) {
            pty_ring_push(ps, tmp, (size_t)n);
        }
    }

    uint64_t earliest = ps->total_written > PTY_RING_SIZE ? (ps->total_written - PTY_RING_SIZE) : 0;
    int reset = 0;
    if (since < earliest) { since = earliest; reset = 1; }
    if (since > ps->total_written) since = ps->total_written;
    size_t avail = (size_t)(ps->total_written - since);

    char *chunk = avail > 0 ? malloc(avail + 1) : NULL;
    if (chunk) {
        for (size_t i = 0; i < avail; i++) {
            chunk[i] = ps->ring[(since + i) % PTY_RING_SIZE];
        }
        chunk[avail] = '\0';
    }

    char cwd[512], bcmd[256];
    pty_get_cwd(ps, cwd, sizeof(cwd));
    int busy = pty_check_busy(ps, bcmd, sizeof(bcmd), NULL);

    StrBuf sb;
    sb_init(&sb, avail * 2 + 512);
    sb_append(&sb, "{\"ok\":true,\"id\":"); sb_append_i64(&sb, ps->id);
    sb_append(&sb, ",\"alive\":"); sb_append(&sb, ps->master_fd >= 0 ? "true" : "false");
    sb_append(&sb, ",\"cwd\":"); sb_append_json_cstr(&sb, cwd);
    sb_append(&sb, ",\"busy\":"); sb_append(&sb, busy ? "true" : "false");
    sb_append(&sb, ",\"busy_cmd\":"); sb_append_json_cstr(&sb, bcmd);
    sb_append(&sb, ",\"seq\":"); sb_append_u64(&sb, ps->total_written);
    sb_append(&sb, ",\"reset\":"); sb_append(&sb, reset ? "true" : "false");
    sb_append(&sb, ",\"data\":"); sb_append_json_str(&sb, chunk ? chunk : "", avail);
    sb_append_char(&sb, '}');
    free(chunk);
    send_json(cfd, 200, "OK", sb.buf);
    sb_free(&sb);
}

static void handle_pty_input(int cfd, const char *body) {
    if (!is_l4_granted()) { send_err(cfd, 403, "Forbidden", "需 L4 权限"); return; }
    int id = (int)extract_json_i64(body, "id", 0);
    PtySession *ps = pty_find_by_id(id);
    if (!ps || ps->master_fd < 0) { send_err(cfd, 404, "Not Found", "会话未运行"); return; }
    char data[8192];
    size_t dlen = 0;
    if (!extract_json_str_len(body, "data", data, sizeof(data), &dlen)) {
        send_err(cfd, 400, "Bad Request", "缺少 data"); return;
    }
    if (dlen > 0) {
        ssize_t _w = write(ps->master_fd, data, dlen);
        (void)_w;
    }
    send_json(cfd, 200, "OK", "{\"ok\":true}");
}

static void handle_pty_chdir(int cfd, const char *body) {
    if (!is_l4_granted()) { send_err(cfd, 403, "Forbidden", "需 L4 权限"); return; }
    int id = (int)extract_json_i64(body, "id", 0);
    char raw[512] = "", clean[512];
    PtySession *ps = pty_find_by_id(id);
    if (!ps || ps->master_fd < 0) { send_err(cfd, 404, "Not Found", "会话未运行"); return; }
    if (!extract_json_str(body, "cwd", raw, sizeof(raw)) || !sanitize_abs_path(raw, clean, sizeof(clean))) {
        send_err(cfd, 400, "Bad Request", "无效目录路径"); return;
    }

    char cur_cwd[512], bcmd[256];
    pty_get_cwd(ps, cur_cwd, sizeof(cur_cwd));
    if (strcmp(cur_cwd, clean) == 0) {
        send_json(cfd, 200, "OK", "{\"ok\":true,\"synced\":true,\"busy\":false}");
        return;
    }

    int busy = pty_check_busy(ps, bcmd, sizeof(bcmd), NULL);
    if (busy) {
        StrBuf sb;
        sb_init(&sb, 512);
        sb_append(&sb, "{\"ok\":true,\"synced\":false,\"busy\":true,\"busy_cmd\":");
        sb_append_json_cstr(&sb, bcmd);
        sb_append_char(&sb, '}');
        send_json(cfd, 200, "OK", sb.buf);
        sb_free(&sb);
        return;
    }

    /* Safely shell-escape single quotes: ' -> '\'' and send Ctrl+U + cd */
    StrBuf cmd;
    sb_init(&cmd, 600);
    sb_append_char(&cmd, '\x15');
    sb_append(&cmd, "cd -- '");
    for (size_t i = 0; clean[i]; i++) {
        if (clean[i] == '\'') sb_append(&cmd, "'\\''");
        else sb_append_char(&cmd, clean[i]);
    }
    sb_append(&cmd, "'\n");
    ssize_t _w = write(ps->master_fd, cmd.buf, cmd.len);
    (void)_w;
    sb_free(&cmd);
    send_json(cfd, 200, "OK", "{\"ok\":true,\"synced\":true,\"busy\":false}");
}

static void handle_pty_signal(int cfd, const char *body) {
    if (!is_l4_granted()) { send_err(cfd, 403, "Forbidden", "需 L4 权限"); return; }
    int id = (int)extract_json_i64(body, "id", 0);
    char sigs[16] = "INT";
    extract_json_str(body, "sig", sigs, sizeof(sigs));
    PtySession *ps = pty_find_by_id(id);
    if (!ps || ps->master_fd < 0) { send_err(cfd, 404, "Not Found", "会话未运行"); return; }

    pid_t fg = -1;
    pty_check_busy(ps, NULL, 0, &fg);
    int signum = (strcmp(sigs, "KILL") == 0) ? SIGKILL : ((strcmp(sigs, "TERM") == 0) ? SIGTERM : SIGINT);
    if (fg > 0 && fg != ps->shell_pid) {
        kill(-fg, signum);
        kill(fg, signum);
    }
    if (signum == SIGINT) {
        char ctrlc = '\x03';
        ssize_t _w = write(ps->master_fd, &ctrlc, 1);
        (void)_w;
    }
    send_json(cfd, 200, "OK", "{\"ok\":true,\"message\":\"信号已发送\"}");
}

static void handle_pty_complete(int cfd, const char *body) {
    if (!is_l4_granted()) { send_err(cfd, 403, "Forbidden", "需 L4 权限"); return; }
    int id = (int)extract_json_i64(body, "id", 0);
    char line[1024] = "";
    extract_json_str(body, "line", line, sizeof(line));
    PtySession *ps = pty_find_by_id(id);
    if (!ps) { send_err(cfd, 404, "Not Found", "会话不存在"); return; }

    char cwd[512];
    pty_get_cwd(ps, cwd, sizeof(cwd));

    /* Extract last whitespace-separated token */
    const char *tok = line;
    for (const char *p = line; *p; p++) {
        if (*p == ' ' || *p == '\t') tok = p + 1;
    }
    size_t prefix_keep = (size_t)(tok - line);

    char scan_dir[512], name_pre[256], disp_dir[528] = "";
    const char *lslash = strrchr(tok, '/');
    if (lslash) {
        size_t dlen = (size_t)(lslash - tok);
        if (dlen == 0) {
            snprintf(scan_dir, sizeof(scan_dir), "/");
            snprintf(disp_dir, sizeof(disp_dir), "/");
        } else {
            char rel[512];
            if (dlen >= sizeof(rel)) dlen = sizeof(rel) - 1;
            memcpy(rel, tok, dlen); rel[dlen] = '\0';
            snprintf(disp_dir, sizeof(disp_dir), "%s/", rel);
            if (rel[0] == '/') sanitize_abs_path(rel, scan_dir, sizeof(scan_dir));
            else {
                char joined[1024];
                snprintf(joined, sizeof(joined), "%s/%s", cwd, rel);
                sanitize_abs_path(joined, scan_dir, sizeof(scan_dir));
            }
        }
        snprintf(name_pre, sizeof(name_pre), "%s", lslash + 1);
    } else {
        snprintf(scan_dir, sizeof(scan_dir), "%s", cwd);
        snprintf(name_pre, sizeof(name_pre), "%s", tok);
    }

    char matches[32][256];
    int m_isdir[32];
    int mcnt = 0;
    size_t nplen = strlen(name_pre);
    DIR *d = opendir(scan_dir);
    if (d) {
        struct dirent *ent;
        while ((ent = readdir(d)) != NULL && mcnt < 32) {
            if (strcmp(ent->d_name, ".") == 0 || strcmp(ent->d_name, "..") == 0) continue;
            if (nplen == 0 && ent->d_name[0] == '.') continue;
            if (strncmp(ent->d_name, name_pre, nplen) == 0) {
                snprintf(matches[mcnt], sizeof(matches[mcnt]), "%s", ent->d_name);
                char full[1024];
                snprintf(full, sizeof(full), "%s/%s", strcmp(scan_dir, "/") == 0 ? "" : scan_dir, ent->d_name);
                struct stat st;
                m_isdir[mcnt] = (stat(full, &st) == 0 && S_ISDIR(st.st_mode)) ? 1 : 0;
                mcnt++;
            }
        }
        closedir(d);
    }

    /* Compute longest common prefix across matches */
    char completed[2048];
    snprintf(completed, sizeof(completed), "%s", line);
    if (mcnt > 0) {
        size_t lcp = strlen(matches[0]);
        for (int i = 1; i < mcnt; i++) {
            size_t j = 0;
            while (j < lcp && matches[i][j] == matches[0][j]) j++;
            lcp = j;
        }
        char head[1024];
        if (prefix_keep >= sizeof(head)) prefix_keep = sizeof(head) - 1;
        memcpy(head, line, prefix_keep); head[prefix_keep] = '\0';
        char sub[256];
        if (lcp >= sizeof(sub)) lcp = sizeof(sub) - 1;
        memcpy(sub, matches[0], lcp); sub[lcp] = '\0';
        snprintf(completed, sizeof(completed), "%s%s%s%s", head, disp_dir, sub, (mcnt == 1 && m_isdir[0]) ? "/" : (mcnt == 1 ? " " : ""));
    }

    StrBuf sb;
    sb_init(&sb, 1024);
    sb_append(&sb, "{\"ok\":true,\"completed\":"); sb_append_json_cstr(&sb, completed);
    sb_append(&sb, ",\"matches\":[");
    for (int i = 0; i < mcnt; i++) {
        if (i > 0) sb_append_char(&sb, ',');
        char item[270];
        snprintf(item, sizeof(item), "%s%s", matches[i], m_isdir[i] ? "/" : "");
        sb_append_json_cstr(&sb, item);
    }
    sb_append(&sb, "]}");
    send_json(cfd, 200, "OK", sb.buf);
    sb_free(&sb);
}

static void handle_pty_resize(int cfd, const char *body) {
    if (!is_l4_granted()) { send_err(cfd, 403, "Forbidden", "需 L4 权限"); return; }
    int id = (int)extract_json_i64(body, "id", 0);
    int cols = (int)extract_json_i64(body, "cols", 112);
    int rows = (int)extract_json_i64(body, "rows", 24);
    PtySession *ps = pty_find_by_id(id);
    if (!ps || ps->master_fd < 0) { send_err(cfd, 404, "Not Found", "会话未运行"); return; }
    struct winsize ws;
    memset(&ws, 0, sizeof(ws));
    ws.ws_col = (unsigned short)(cols > 20 && cols < 300 ? cols : 112);
    ws.ws_row = (unsigned short)(rows > 5 && rows < 120 ? rows : 24);
    ioctl(ps->master_fd, TIOCSWINSZ, &ws);
    if (ps->shell_pid > 0) kill(-ps->shell_pid, SIGWINCH);
    send_json(cfd, 200, "OK", "{\"ok\":true}");
}

static void handle_pty_close(int cfd, const char *body) {
    if (!is_l4_granted()) { send_err(cfd, 403, "Forbidden", "需 L4 权限"); return; }
    int id = (int)extract_json_i64(body, "id", 0);
    for (int i = 0; i < MAX_PTYS; i++) {
        if (g_ptys[i].active && g_ptys[i].id == id) {
            pty_close_slot(i);
            send_json(cfd, 200, "OK", "{\"ok\":true,\"message\":\"会话已关闭\"}");
            return;
        }
    }
    send_err(cfd, 404, "Not Found", "会话不存在");
}

/* ---------- Snippets Persistence (/opt/games/var/Plugin.root.cockpit/snippets.json) ---------- */
static void handle_snippets_get(int cfd) {
    int fd = open(SNIPPETS_PATH, O_RDONLY | O_CLOEXEC);
    if (fd < 0) {
        send_json(cfd, 200, "OK", "{\"ok\":true,\"snippets\":null}");
        return;
    }
    char *buf = calloc(1, 65536);
    ssize_t n = buf ? read(fd, buf, 65535) : 0;
    close(fd);
    if (n > 0 && buf[0] == '[') {
        StrBuf sb;
        sb_init(&sb, (size_t)n + 64);
        sb_append(&sb, "{\"ok\":true,\"snippets\":");
        sb_append_mem(&sb, buf, (size_t)n);
        sb_append_char(&sb, '}');
        send_json(cfd, 200, "OK", sb.buf);
        sb_free(&sb);
    } else {
        send_json(cfd, 200, "OK", "{\"ok\":true,\"snippets\":null}");
    }
    free(buf);
}

static void handle_snippets_post(int cfd, const char *body, size_t blen) {
    if (!is_l4_granted()) { send_err(cfd, 403, "Forbidden", "需 L4 权限保存收藏命令"); return; }
    if (!body || blen == 0 || blen > 65535 || body[0] != '[') {
        send_err(cfd, 400, "Bad Request", "需要 JSON 数组格式");
        return;
    }
    mkdir(PLUGIN_DATA_DIR, 0755);
    char tmp[256];
    snprintf(tmp, sizeof(tmp), "%s.tmp.%d", SNIPPETS_PATH, (int)getpid());
    int fd = open(tmp, O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0644);
    if (fd < 0) { send_err(cfd, 500, "Internal Server Error", strerror(errno)); return; }
    ssize_t _w = write(fd, body, blen);
    (void)_w;
    fsync(fd);
    close(fd);
    rename(tmp, SNIPPETS_PATH);
    send_json(cfd, 200, "OK", "{\"ok\":true,\"message\":\"常用命令库已保存\"}");
}

/* ---------- HTTP Client Dispatch ---------- */
static void handle_client(int cfd) {
    int fl = fcntl(cfd, F_GETFL, 0);
    if (fl >= 0) fcntl(cfd, F_SETFL, fl & ~O_NONBLOCK);
    struct timeval tv = { 15, 0 };
    setsockopt(cfd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));
    setsockopt(cfd, SOL_SOCKET, SO_SNDTIMEO, &tv, sizeof(tv));

    char *req = calloc(1, MAX_REQ_BYTES + 4096);
    if (!req) { close(cfd); return; }

    ssize_t n = recv(cfd, req, 4096, 0);
    if (n <= 0) { free(req); close(cfd); return; }
    req[n] = '\0';

    char *hdr_end = strstr(req, "\r\n\r\n");
    while (!hdr_end && n < 8192) {
        ssize_t m = recv(cfd, req + n, 8192 - (size_t)n, 0);
        if (m <= 0) break;
        n += m;
        req[n] = '\0';
        hdr_end = strstr(req, "\r\n\r\n");
    }
    if (!hdr_end) { send_err(cfd, 400, "Bad Request", "malformed headers"); free(req); close(cfd); return; }

    char cl_str[32] = "";
    get_header_val(req, hdr_end, "Content-Length", cl_str, sizeof(cl_str));
    long long need = parse_i64_manual(cl_str, 0);
    if (need > MAX_REQ_BYTES) { send_err(cfd, 413, "Payload Too Large", "body > 1MB"); free(req); close(cfd); return; }

    size_t have = (size_t)(req + n - (hdr_end + 4));
    while (need > 0 && have < (size_t)need && (size_t)n < MAX_REQ_BYTES + 4095) {
        ssize_t m = recv(cfd, req + n, (size_t)need - have, 0);
        if (m <= 0) break;
        n += m;
        req[n] = '\0';
        have += (size_t)m;
    }

    /* Parse request line */
    char method[16] = "", full_path[2048] = "";
    const char *sp1 = strchr(req, ' ');
    const char *sp2 = sp1 ? strchr(sp1 + 1, ' ') : NULL;
    if (!sp1 || !sp2 || sp1 > hdr_end || sp2 > hdr_end) {
        send_err(cfd, 400, "Bad Request", "malformed request line");
        free(req); close(cfd); return;
    }
    size_t mlen = (size_t)(sp1 - req);
    if (mlen >= sizeof(method)) mlen = sizeof(method) - 1;
    memcpy(method, req, mlen); method[mlen] = '\0';

    size_t plen = (size_t)(sp2 - (sp1 + 1));
    if (plen >= sizeof(full_path)) plen = sizeof(full_path) - 1;
    memcpy(full_path, sp1 + 1, plen); full_path[plen] = '\0';

    if (strcmp(method, "OPTIONS") == 0) {
        send_http(cfd, 204, "No Content", "text/plain", "", 0);
        free(req); close(cfd); return;
    }

    char route[512];
    snprintf(route, sizeof(route), "%s", full_path);
    char *qm = strchr(route, '?');
    if (qm) *qm = '\0';

    /* Health ping without token leak */
    if (strcmp(method, "GET") == 0 && strcmp(route, "/health") == 0) {
        send_json(cfd, 200, "OK", "{\"ok\":true,\"service\":\"cockpit-d\",\"version\":\"" COCKPIT_VERSION "\"}");
        free(req); close(cfd); return;
    }

    /* Verify bridge_token (header X-Bridge-Token or ?token= for Range media tags) */
    reload_auth_config();
    char tok[128] = "";
    get_header_val(req, hdr_end, "X-Bridge-Token", tok, sizeof(tok));
    if (!tok[0]) get_query_param(full_path, "token", tok, sizeof(tok));
    if (!g_auth_token[0] || !consttime_eq(tok, g_auth_token)) {
        send_err(cfd, 403, "Forbidden", "鉴权失败：无效的 bridge_token");
        free(req); close(cfd); return;
    }

    const char *body = hdr_end + 4;
    size_t blen = have;

    if (strcmp(method, "GET") == 0 && strcmp(route, "/api/fs/mounts") == 0) handle_fs_mounts(cfd);
    else if (strcmp(method, "GET") == 0 && strcmp(route, "/api/fs/list") == 0) handle_fs_list(cfd, full_path);
    else if (strcmp(method, "GET") == 0 && strcmp(route, "/api/fs/read") == 0) handle_fs_read(cfd, full_path);
    else if (strcmp(method, "GET") == 0 && strcmp(route, "/api/fs/stream") == 0) {
        char rh[128] = "";
        get_header_val(req, hdr_end, "Range", rh, sizeof(rh));
        handle_fs_stream(cfd, full_path, rh);
    }
    else if (strcmp(method, "POST") == 0 && strcmp(route, "/api/fs/write") == 0) handle_fs_write(cfd, body);
    else if (strcmp(method, "POST") == 0 && strcmp(route, "/api/fs/op") == 0) handle_fs_op(cfd, body);
    else if (strcmp(method, "GET") == 0 && strcmp(route, "/api/pty/list") == 0) handle_pty_list(cfd, full_path);
    else if (strcmp(method, "POST") == 0 && strcmp(route, "/api/pty/create") == 0) handle_pty_create(cfd, body);
    else if (strcmp(method, "GET") == 0 && strcmp(route, "/api/pty/poll") == 0) handle_pty_poll(cfd, full_path);
    else if (strcmp(method, "POST") == 0 && strcmp(route, "/api/pty/input") == 0) handle_pty_input(cfd, body);
    else if (strcmp(method, "POST") == 0 && strcmp(route, "/api/pty/chdir") == 0) handle_pty_chdir(cfd, body);
    else if (strcmp(method, "POST") == 0 && strcmp(route, "/api/pty/signal") == 0) handle_pty_signal(cfd, body);
    else if (strcmp(method, "POST") == 0 && strcmp(route, "/api/pty/complete") == 0) handle_pty_complete(cfd, body);
    else if (strcmp(method, "POST") == 0 && strcmp(route, "/api/pty/resize") == 0) handle_pty_resize(cfd, body);
    else if (strcmp(method, "POST") == 0 && strcmp(route, "/api/pty/close") == 0) handle_pty_close(cfd, body);
    else if (strcmp(method, "GET") == 0 && strcmp(route, "/api/snippets") == 0) handle_snippets_get(cfd);
    else if (strcmp(method, "POST") == 0 && strcmp(route, "/api/snippets") == 0) handle_snippets_post(cfd, body, blen);
    else send_err(cfd, 404, "Not Found", "unknown route");

    free(req);
    close(cfd);
}

/* ---------- Multi-Netns Listener Setup ---------- */
static int create_loopback_listener(uint16_t port) {
    int fd = socket(AF_INET, SOCK_STREAM | SOCK_NONBLOCK | SOCK_CLOEXEC, 0);
    if (fd < 0) return -1;
    int yes = 1;
    setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, sizeof(yes));
    struct sockaddr_in addr;
    memset(&addr, 0, sizeof(addr));
    addr.sin_family = AF_INET;
    addr.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    addr.sin_port = htons(port);
    if (bind(fd, (struct sockaddr *)&addr, sizeof(addr)) < 0 || listen(fd, 32) < 0) {
        close(fd);
        return -1;
    }
    return fd;
}

static int create_listener_in_netns(const char *ns_path, uint16_t port) {
    int orig_ns = open("/proc/self/ns/net", O_RDONLY | O_CLOEXEC);
    if (orig_ns < 0) return -1;
    int target_ns = open(ns_path, O_RDONLY | O_CLOEXEC);
    if (target_ns < 0) { close(orig_ns); return -1; }
    int lfd = -1;
    if (setns(target_ns, CLONE_NEWNET) == 0) {
        lfd = create_loopback_listener(port);
        if (setns(orig_ns, CLONE_NEWNET) != 0) {}
    }
    close(target_ns);
    close(orig_ns);
    return lfd;
}

typedef struct {
    char path[96];
    int fd;
    dev_t dev;
    ino_t ino;
    int seen;
} CockpitNetnsWatcher;

static void cockpit_refresh_netns(CockpitNetnsWatcher *w) {
    struct stat st;
    if (w->path[0] && stat(w->path, &st) == 0) {
        if (w->fd < 0 || st.st_dev != w->dev || st.st_ino != w->ino) {
            if (w->fd >= 0) {
                close(w->fd);
                w->fd = -1;
            }
            int nfd = create_listener_in_netns(w->path, COCKPIT_PORT);
            if (nfd >= 0) {
                w->fd = nfd;
                w->dev = st.st_dev;
                w->ino = st.st_ino;
                fprintf(stderr, "[cockpit-d] attached :%d in %s (ino=%lu)\n",
                        COCKPIT_PORT, w->path, (unsigned long)w->ino);
                fflush(stderr);
            }
        }
    } else if (w->fd >= 0) {
        close(w->fd);
        w->fd = -1;
        w->dev = 0;
        w->ino = 0;
    }
}

static void cockpit_refresh_all_netns(CockpitNetnsWatcher watchers[MAX_NETNS_WATCHERS]) {
    for (int i = 0; i < MAX_NETNS_WATCHERS; i++) watchers[i].seen = 0;

    DIR *d = opendir(NETNS_DIR);
    if (d) {
        struct dirent *de;
        while ((de = readdir(d)) != NULL) {
            if (strncmp(de->d_name, "chromium", 8) != 0) continue;
            size_t nlen = strlen(de->d_name);
            if (nlen == 0 || nlen >= 70 || strchr(de->d_name, '/') != NULL || strstr(de->d_name, "..") != NULL) continue;
            char full[96];
            int plen = snprintf(full, sizeof(full), "%s/%s", NETNS_DIR, de->d_name);
            if (plen <= 0 || (size_t)plen >= sizeof(full)) continue;

            int slot = -1;
            int free_slot = -1;
            for (int i = 0; i < MAX_NETNS_WATCHERS; i++) {
                if (watchers[i].path[0] && strcmp(watchers[i].path, full) == 0) {
                    slot = i;
                    break;
                }
                if (free_slot < 0 && watchers[i].path[0] == '\0' && watchers[i].fd < 0) {
                    free_slot = i;
                }
            }
            if (slot < 0) {
                if (free_slot < 0) continue;
                slot = free_slot;
                snprintf(watchers[slot].path, sizeof(watchers[slot].path), "%s", full);
                watchers[slot].fd = -1;
                watchers[slot].dev = 0;
                watchers[slot].ino = 0;
            }
            watchers[slot].seen = 1;
            cockpit_refresh_netns(&watchers[slot]);
        }
        closedir(d);
    }

    for (int i = 0; i < MAX_NETNS_WATCHERS; i++) {
        if (!watchers[i].seen && (watchers[i].fd >= 0 || watchers[i].path[0])) {
            if (watchers[i].fd >= 0) close(watchers[i].fd);
            watchers[i].fd = -1;
            watchers[i].dev = 0;
            watchers[i].ino = 0;
            watchers[i].path[0] = '\0';
        }
    }
}

int main(int argc, char **argv) {
    if (argc >= 2 && strcmp(argv[1], "--version") == 0) {
        printf("%s\n", COCKPIT_VERSION);
        return 0;
    }
    if (argc >= 2 && strcmp(argv[1], "--self-test") == 0) {
        if (access("/dev/ptmx", R_OK | W_OK) != 0) {
            fprintf(stderr, "COCKPIT_SELF_TEST_FAIL no /dev/ptmx\n");
            return 1;
        }
        printf("COCKPIT_SELF_TEST_OK %s\n", COCKPIT_VERSION);
        return 0;
    }

    signal(SIGTERM, handle_sig);
    signal(SIGINT, handle_sig);
    signal(SIGPIPE, SIG_IGN);

    mkdir(SVC_RUN_DIR, 0755);
    mkdir(PLUGIN_DATA_DIR, 0755);
    int lock_fd = open(LOCK_PATH, O_RDWR | O_CREAT | O_CLOEXEC, 0644);
    if (lock_fd < 0 || flock(lock_fd, LOCK_EX | LOCK_NB) < 0) {
        fprintf(stderr, "[cockpit-d] already running; exiting\n");
        if (lock_fd >= 0) close(lock_fd);
        return 0;
    }

    for (int i = 0; i < MAX_PTYS; i++) g_ptys[i].master_fd = -1;

    int hfd = create_loopback_listener(COCKPIT_PORT);
    if (hfd < 0) {
        fprintf(stderr, "[cockpit-d] FATAL: failed to bind host 127.0.0.1:%d: %s\n", COCKPIT_PORT, strerror(errno));
        return 1;
    }

    CockpitNetnsWatcher watchers[MAX_NETNS_WATCHERS];
    for (int i = 0; i < MAX_NETNS_WATCHERS; i++) {
        watchers[i].path[0] = '\0';
        watchers[i].fd = -1;
        watchers[i].dev = 0;
        watchers[i].ino = 0;
        watchers[i].seen = 0;
    }
    cockpit_refresh_all_netns(watchers);

    reload_auth_config();
    write_heartbeat();
    time_t last_hb = time(NULL), last_ns_scan = time(NULL);
    fprintf(stderr, "[cockpit-d v%s] listening on host 127.0.0.1:%d (dynamically watching /var/run/netns/chromium*, pid=%d uid=%d)\n",
            COCKPIT_VERSION, COCKPIT_PORT, (int)getpid(), (int)getuid());
    fflush(stderr);

    while (g_running) {
        time_t loop_now = time(NULL);
        if (loop_now != last_ns_scan) {
            last_ns_scan = loop_now;
            cockpit_refresh_all_netns(watchers);
        }

        struct pollfd pfds[1 + MAX_NETNS_WATCHERS + MAX_PTYS];
        int pty_map[1 + MAX_NETNS_WATCHERS + MAX_PTYS];
        int nfds = 0;

        pfds[nfds].fd = hfd;
        pfds[nfds].events = POLLIN;
        pfds[nfds].revents = 0;
        pty_map[nfds] = -1;
        nfds++;

        for (int i = 0; i < MAX_NETNS_WATCHERS; i++) {
            if (watchers[i].fd >= 0) {
                pfds[nfds].fd = watchers[i].fd;
                pfds[nfds].events = POLLIN;
                pfds[nfds].revents = 0;
                pty_map[nfds] = -1;
                nfds++;
            }
        }
        for (int i = 0; i < MAX_PTYS; i++) {
            if (g_ptys[i].active && g_ptys[i].master_fd >= 0) {
                pfds[nfds].fd = g_ptys[i].master_fd;
                pfds[nfds].events = POLLIN;
                pfds[nfds].revents = 0;
                pty_map[nfds] = i;
                nfds++;
            }
        }

        int pr = poll(pfds, (nfds_t)nfds, 250);
        if (pr > 0) {
            for (int i = 0; i < nfds; i++) {
                if (!(pfds[i].revents & (POLLIN | POLLHUP | POLLERR))) continue;
                if (pty_map[i] < 0) {
                    /* Accept incoming HTTP client */
                    for (;;) {
                        int c = accept4(pfds[i].fd, NULL, NULL, SOCK_CLOEXEC);
                        if (c < 0) break;
                        handle_client(c);
                    }
                } else {
                    /* Read streaming PTY output into ring buffer */
                    int idx = pty_map[i];
                    char buf[4096];
                    ssize_t r;
                    while ((r = read(g_ptys[idx].master_fd, buf, sizeof(buf))) > 0) {
                        pty_ring_push(&g_ptys[idx], buf, (size_t)r);
                    }
                }
            }
        }

        pty_reap_dead();
        time_t now = time(NULL);
        if (now - last_hb >= 5) {
            last_hb = now;
            write_heartbeat();
        }
    }

    for (int i = 0; i < MAX_PTYS; i++) pty_close_slot(i);
    for (int i = 0; i < MAX_NETNS_WATCHERS; i++) {
        if (watchers[i].fd >= 0) close(watchers[i].fd);
    }
    close(hfd);
    unlink(LOCK_PATH);
    return 0;
}
