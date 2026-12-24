/*
 * toolbox-paird v1.2.1 — Zero-Dependency C11 Temporary Phone QR LAN-Drop Studio Server
 *                        for PlaidBox Tesla Engineering Toolbox (tesla.toolbox)
 *
 * Pure C11 + POSIX sockets. Zero Python / external runtime dependencies.
 * Strictly avoids C23 GLIBC_2.38 redirects (no sscanf/strtol/strtoul) for GLIBC <= 2.34 compatibility.
 *
 * Security & Lifecycle:
 *   - Closed by default; spawned on demand by helper.sh `pair-start` with a 128-bit random token.
 *   - Constant-time token validation on `?t=<token>` or `X-TB-Token` header for all endpoints.
 *   - Auto-exits cleanly after TTL seconds of inactivity (removing its PID file).
 *   - Passes JSON payloads via 0600 temp files to helper.sh via fork()+execve("/bin/bash", ...)
 *     (never system()), eliminating shell injection and lock FD leaks.
 */

#define _GNU_SOURCE
#include <arpa/inet.h>
#include <ctype.h>
#include <errno.h>
#include <fcntl.h>
#include <netinet/in.h>
#include <poll.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/types.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

#ifndef TOOLBOX_PAIRD_VERSION
#define TOOLBOX_PAIRD_VERSION "1.2.1"
#endif

#define MAX_HDR_BYTES   16384
#define MAX_BODY_BYTES  (512 * 1024)
#define MAX_OUT_BYTES   (512 * 1024)
#define HELPER_TIMEOUT_MS 20000

static volatile sig_atomic_t g_running = 1;

static void on_sig(int s) {
    (void)s;
    g_running = 0;
}

static uint64_t mono_ms(void) {
    struct timespec ts;
    if (clock_gettime(CLOCK_MONOTONIC, &ts) != 0) return 0;
    return (uint64_t)ts.tv_sec * 1000ULL + (uint64_t)(ts.tv_nsec / 1000000L);
}

static uint32_t parse_u32(const char *s, uint32_t def) {
    if (!s || !*s) return def;
    uint64_t v = 0;
    int any = 0;
    while (*s == ' ' || *s == '\t') s++;
    while (*s >= '0' && *s <= '9') {
        any = 1;
        v = v * 10ULL + (uint64_t)(*s - '0');
        if (v > 0xFFFFFFFFULL) return def;
        s++;
    }
    return any ? (uint32_t)v : def;
}

static int ct_eq(const char *a, const char *b) {
    size_t la = strlen(a);
    size_t lb = strlen(b);
    size_t maxl = la > lb ? la : lb;
    unsigned char diff = (unsigned char)(la ^ lb);
    for (size_t i = 0; i < maxl; i++) {
        unsigned char ca = i < la ? (unsigned char)a[i] : 0;
        unsigned char cb = i < lb ? (unsigned char)b[i] : 0;
        diff |= (unsigned char)(ca ^ cb);
    }
    return diff == 0;
}

static int write_all(int fd, const void *buf, size_t len) {
    const unsigned char *p = (const unsigned char *)buf;
    size_t off = 0;
    while (off < len) {
        ssize_t n = write(fd, p + off, len - off);
        if (n < 0) {
            if (errno == EINTR) continue;
            return -1;
        }
        off += (size_t)n;
    }
    return 0;
}

static void send_http(int fd, int code, const char *status, const char *ctype,
                      const char *body, size_t body_len, uint32_t rem_sec) {
    char hdr[1024];
    int hlen = snprintf(
        hdr, sizeof(hdr),
        "HTTP/1.1 %d %s\r\n"
        "Content-Type: %s\r\n"
        "Content-Length: %zu\r\n"
        "Cache-Control: no-store, max-age=0\r\n"
        "Access-Control-Allow-Origin: *\r\n"
        "Access-Control-Allow-Methods: GET, POST, OPTIONS\r\n"
        "Access-Control-Allow-Headers: Content-Type, X-TB-Token\r\n"
        "X-TB-Remaining: %u\r\n"
        "Connection: close\r\n\r\n",
        code, status, ctype, body_len, rem_sec);
    if (hlen > 0) {
        (void)write_all(fd, hdr, (size_t)hlen);
    }
    if (body && body_len > 0) {
        (void)write_all(fd, body, body_len);
    }
}

static void send_json(int fd, int code, const char *status, const char *json, uint32_t rem_sec) {
    send_http(fd, code, status, "application/json; charset=utf-8", json, strlen(json), rem_sec);
}

static int extract_query_param(const char *query, const char *key, char *out, size_t out_sz) {
    if (!query || !key || !out || out_sz == 0) return 0;
    size_t kl = strlen(key);
    const char *p = query;
    while (*p) {
        if (strncmp(p, key, kl) == 0 && p[kl] == '=') {
            p += kl + 1;
            size_t i = 0;
            while (*p && *p != '&' && i + 1 < out_sz) {
                out[i++] = *p++;
            }
            out[i] = '\0';
            return 1;
        }
        const char *amp = strchr(p, '&');
        if (!amp) break;
        p = amp + 1;
    }
    out[0] = '\0';
    return 0;
}

static int extract_header_ci(const char *hdrs, const char *name, char *out, size_t out_sz) {
    if (!hdrs || !name || !out || out_sz == 0) return 0;
    size_t nl = strlen(name);
    const char *p = hdrs;
    while (*p) {
        const char *eol = strstr(p, "\r\n");
        size_t llen = eol ? (size_t)(eol - p) : strlen(p);
        if (llen == 0) break;
        if (llen > nl + 1 && strncasecmp(p, name, nl) == 0 && p[nl] == ':') {
            const char *v = p + nl + 1;
            while (v < p + llen && (*v == ' ' || *v == '\t')) v++;
            size_t vl = (size_t)((p + llen) - v);
            while (vl > 0 && (v[vl - 1] == ' ' || v[vl - 1] == '\t')) vl--;
            if (vl >= out_sz) vl = out_sz - 1;
            memcpy(out, v, vl);
            out[vl] = '\0';
            return 1;
        }
        if (!eol) break;
        p = eol + 2;
    }
    out[0] = '\0';
    return 0;
}

static int run_helper_cmd(const char *helper, const char *cmd, const char *arg,
                          char *out, size_t out_cap) {
    int pfd[2];
    if (pipe2(pfd, O_CLOEXEC) != 0) return -1;

    pid_t pid = fork();
    if (pid < 0) {
        close(pfd[0]);
        close(pfd[1]);
        return -1;
    }
    if (pid == 0) {
        dup2(pfd[1], STDOUT_FILENO);
        int devnull = open("/dev/null", O_RDWR);
        if (devnull >= 0) {
            dup2(devnull, STDIN_FILENO);
            dup2(devnull, STDERR_FILENO);
            if (devnull > 2) close(devnull);
        }
        for (int fd = 3; fd < 64; fd++) close(fd);
        char *argv[5];
        argv[0] = "/bin/bash";
        argv[1] = (char *)helper;
        argv[2] = (char *)cmd;
        argv[3] = arg ? (char *)arg : NULL;
        argv[4] = NULL;
        execv("/bin/bash", argv);
        _exit(127);
    }

    close(pfd[1]);
    int fl = fcntl(pfd[0], F_GETFL, 0);
    if (fl >= 0) fcntl(pfd[0], F_SETFL, fl | O_NONBLOCK);

    size_t got = 0;
    uint64_t deadline = mono_ms() + HELPER_TIMEOUT_MS;
    int eof = 0;
    while (!eof && mono_ms() < deadline) {
        struct pollfd pf;
        pf.fd = pfd[0];
        pf.events = POLLIN;
        pf.revents = 0;
        int pr = poll(&pf, 1, 200);
        if (pr > 0) {
            char tmp[4096];
            ssize_t n = read(pfd[0], tmp, sizeof(tmp));
            if (n > 0) {
                size_t cp = (size_t)n;
                if (got + cp >= out_cap) cp = (out_cap - 1) - got;
                if (cp > 0) {
                    memcpy(out + got, tmp, cp);
                    got += cp;
                }
            } else if (n == 0) {
                eof = 1;
            }
        } else if (pr == 0) {
            int st = 0;
            if (waitpid(pid, &st, WNOHANG) == pid) {
                eof = 1;
            }
        }
    }
    close(pfd[0]);
    out[got] = '\0';

    int st = 0;
    if (waitpid(pid, &st, WNOHANG) == 0) {
        if (!eof) {
            kill(pid, SIGKILL);
        }
        waitpid(pid, &st, 0);
    }
    if (WIFEXITED(st)) return WEXITSTATUS(st);
    return -1;
}

static void bump_seq_file(const char *seq_file) {
    if (!seq_file || !*seq_file) return;
    uint32_t cur = 0;
    int fd = open(seq_file, O_RDONLY | O_CLOEXEC);
    if (fd >= 0) {
        char buf[32];
        ssize_t n = read(fd, buf, sizeof(buf) - 1);
        close(fd);
        if (n > 0) {
            buf[n] = '\0';
            cur = parse_u32(buf, 0);
        }
    }
    cur++;
    char tmp[320];
    snprintf(tmp, sizeof(tmp), "%s.tmp.%d", seq_file, (int)getpid());
    int wfd = open(tmp, O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0644);
    if (wfd >= 0) {
        char out[32];
        int ol = snprintf(out, sizeof(out), "%u\n", cur);
        if (ol > 0) (void)write_all(wfd, out, (size_t)ol);
        close(wfd);
        rename(tmp, seq_file);
    }
}

static int read_file_all(const char *path, char **out_buf, size_t *out_len) {
    int fd = open(path, O_RDONLY | O_CLOEXEC);
    if (fd < 0) return -1;
    struct stat st;
    if (fstat(fd, &st) != 0 || st.st_size < 0 || st.st_size > MAX_BODY_BYTES) {
        close(fd);
        return -1;
    }
    size_t sz = (size_t)st.st_size;
    char *buf = malloc(sz + 1);
    if (!buf) {
        close(fd);
        return -1;
    }
    size_t off = 0;
    while (off < sz) {
        ssize_t n = read(fd, buf + off, sz - off);
        if (n <= 0) break;
        off += (size_t)n;
    }
    close(fd);
    buf[off] = '\0';
    *out_buf = buf;
    *out_len = off;
    return 0;
}

static int write_temp_file(const char *dir, const char *prefix, const char *data, size_t len,
                           char *path_out, size_t path_cap) {
    static uint32_t seq = 0;
    seq++;
    snprintf(path_out, path_cap, "%s/%s_%d_%u.json", dir, prefix, (int)getpid(), seq);
    int fd = open(path_out, O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0600);
    if (fd < 0) return -1;
    int rc = write_all(fd, data, len);
    close(fd);
    if (rc != 0) {
        unlink(path_out);
        return -1;
    }
    return 0;
}

static void handle_client(int cfd, const char *token, const char *web_root,
                          const char *helper, const char *tmp_dir, const char *seq_file,
                          uint64_t *deadline_ms, uint32_t ttl_sec) {
    struct timeval tv;
    tv.tv_sec = 8;
    tv.tv_usec = 0;
    setsockopt(cfd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));
    setsockopt(cfd, SOL_SOCKET, SO_SNDTIMEO, &tv, sizeof(tv));

    char *buf = malloc(MAX_HDR_BYTES + 1);
    if (!buf) return;
    size_t got = 0;
    char *hdr_end = NULL;
    while (got < MAX_HDR_BYTES) {
        ssize_t n = read(cfd, buf + got, MAX_HDR_BYTES - got);
        if (n <= 0) break;
        got += (size_t)n;
        buf[got] = '\0';
        hdr_end = strstr(buf, "\r\n\r\n");
        if (hdr_end) break;
    }

    uint64_t now = mono_ms();
    uint32_t rem = (*deadline_ms > now) ? (uint32_t)((*deadline_ms - now) / 1000ULL) : 0;

    if (!hdr_end) {
        free(buf);
        return;
    }

    char method[16] = {0};
    char raw_target[1024] = {0};
    const char *sp1 = strchr(buf, ' ');
    const char *eol1 = strstr(buf, "\r\n");
    if (!sp1 || !eol1 || sp1 > eol1) {
        free(buf);
        send_json(cfd, 400, "Bad Request", "{\"ok\":false,\"message\":\"malformed request\"}", rem);
        return;
    }
    size_t ml = (size_t)(sp1 - buf);
    if (ml >= sizeof(method)) ml = sizeof(method) - 1;
    memcpy(method, buf, ml);
    method[ml] = '\0';

    const char *t_start = sp1 + 1;
    const char *sp2 = strchr(t_start, ' ');
    if (!sp2 || sp2 > eol1) sp2 = eol1;
    size_t tl = (size_t)(sp2 - t_start);
    if (tl >= sizeof(raw_target)) tl = sizeof(raw_target) - 1;
    memcpy(raw_target, t_start, tl);
    raw_target[tl] = '\0';

    if (strcmp(method, "OPTIONS") == 0) {
        free(buf);
        send_http(cfd, 204, "No Content", "text/plain", "", 0, rem);
        return;
    }

    char path[512] = {0};
    const char *qmark = strchr(raw_target, '?');
    const char *query = qmark ? (qmark + 1) : "";
    size_t pl = qmark ? (size_t)(qmark - raw_target) : strlen(raw_target);
    if (pl >= sizeof(path)) pl = sizeof(path) - 1;
    memcpy(path, raw_target, pl);
    path[pl] = '\0';

    char req_tok[128] = {0};
    if (!extract_query_param(query, "t", req_tok, sizeof(req_tok))) {
        (void)extract_header_ci(eol1 + 2, "X-TB-Token", req_tok, sizeof(req_tok));
    }
    if (!ct_eq(req_tok, token)) {
        free(buf);
        send_json(cfd, 403, "Forbidden",
                  "{\"ok\":false,\"message\":\"配对令牌无效或已过期，请重新扫描车机屏幕二维码\"}", rem);
        return;
    }

    /* Valid authenticated activity extends session TTL */
    *deadline_ms = mono_ms() + (uint64_t)ttl_sec * 1000ULL;
    rem = ttl_sec;

    /* Read POST body if present */
    char cl_str[32] = {0};
    uint32_t clen = 0;
    if (extract_header_ci(eol1 + 2, "Content-Length", cl_str, sizeof(cl_str))) {
        clen = parse_u32(cl_str, 0);
    }
    if (clen > MAX_BODY_BYTES) {
        free(buf);
        send_json(cfd, 413, "Payload Too Large",
                  "{\"ok\":false,\"message\":\"数据包超过 512KB 上限\"}", rem);
        return;
    }

    char *body = NULL;
    size_t body_len = 0;
    if (clen > 0) {
        body = malloc(clen + 1);
        if (!body) {
            free(buf);
            send_json(cfd, 500, "Internal Server Error", "{\"ok\":false,\"message\":\"oom\"}", rem);
            return;
        }
        size_t hdr_bytes = (size_t)((hdr_end + 4) - buf);
        size_t already = (got > hdr_bytes) ? (got - hdr_bytes) : 0;
        if (already > clen) already = clen;
        if (already > 0) memcpy(body, hdr_end + 4, already);
        body_len = already;
        while (body_len < clen) {
            ssize_t n = read(cfd, body + body_len, clen - body_len);
            if (n <= 0) break;
            body_len += (size_t)n;
        }
        body[body_len] = '\0';
    }
    free(buf);

    if (strcmp(method, "GET") == 0 && (strcmp(path, "/") == 0 || strcmp(path, "/pair") == 0)) {
        char fp[512];
        snprintf(fp, sizeof(fp), "%s/mobile_pair.html", web_root);
        char *html = NULL;
        size_t hlen = 0;
        if (read_file_all(fp, &html, &hlen) == 0 && html) {
            send_http(cfd, 200, "OK", "text/html; charset=utf-8", html, hlen, rem);
            free(html);
        } else {
            send_json(cfd, 500, "Internal Server Error",
                      "{\"ok\":false,\"message\":\"mobile_pair.html missing\"}", rem);
        }
        free(body);
        return;
    }

    char *out = malloc(MAX_OUT_BYTES);
    if (!out) {
        free(body);
        send_json(cfd, 500, "Internal Server Error", "{\"ok\":false,\"message\":\"oom\"}", rem);
        return;
    }
    out[0] = '\0';

    if (strcmp(method, "GET") == 0 && strcmp(path, "/api/status") == 0) {
        int rc = run_helper_cmd(helper, "custom-export-json", NULL, out, MAX_OUT_BYTES);
        if (rc == 0 && out[0] == '{') {
            send_json(cfd, 200, "OK", out, rem);
        } else {
            send_json(cfd, 500, "Internal Server Error",
                      "{\"ok\":false,\"message\":\"读取车机自定义卡片失败\"}", rem);
        }
    } else if (strcmp(method, "POST") == 0 &&
               (strcmp(path, "/api/fetch-url") == 0 ||
                strcmp(path, "/api/import") == 0 ||
                strcmp(path, "/api/save-card") == 0 ||
                strcmp(path, "/api/delete-card") == 0)) {
        if (!body || body_len == 0) {
            send_json(cfd, 400, "Bad Request", "{\"ok\":false,\"message\":\"请求体为空\"}", rem);
        } else {
            const char *hcmd = "custom-import-file";
            const char *pfx = "imp";
            int should_bump = 1;
            if (strcmp(path, "/api/fetch-url") == 0) {
                hcmd = "custom-preview-url-file";
                pfx = "url";
                should_bump = 0;
            } else if (strcmp(path, "/api/save-card") == 0) {
                hcmd = "custom-save-file";
                pfx = "save";
            } else if (strcmp(path, "/api/delete-card") == 0) {
                hcmd = "custom-delete-file";
                pfx = "del";
            }
            char tmpf[320];
            if (write_temp_file(tmp_dir, pfx, body, body_len, tmpf, sizeof(tmpf)) != 0) {
                send_json(cfd, 500, "Internal Server Error",
                          "{\"ok\":false,\"message\":\"临时文件写入失败\"}", rem);
            } else {
                int rc = run_helper_cmd(helper, hcmd, tmpf, out, MAX_OUT_BYTES);
                unlink(tmpf);
                if (rc == 0 && out[0] == '{') {
                    if (should_bump && (strstr(out, "\"ok\":true") != NULL || strstr(out, "\"ok\": true") != NULL)) {
                        bump_seq_file(seq_file);
                    }
                    send_json(cfd, 200, "OK", out, rem);
                } else if (out[0] == '{') {
                    send_json(cfd, 400, "Bad Request", out, rem);
                } else {
                    send_json(cfd, 500, "Internal Server Error",
                              "{\"ok\":false,\"message\":\"车机助手执行失败\"}", rem);
                }
            }
        }
    } else {
        send_json(cfd, 404, "Not Found", "{\"ok\":false,\"message\":\"not found\"}", rem);
    }

    free(out);
    free(body);
}

int main(int argc, char **argv) {
    uint32_t port = 49522;
    uint32_t ttl_sec = 180;
    const char *token = "";
    const char *web_root = "/opt/games/usr/appstore/webapps/tesla.toolbox/http";
    const char *helper = "/opt/games/usr/appstore/webapps/tesla.toolbox/backend/helper.sh";
    const char *pid_file = "/run/appstore/toolbox-custom/pair/pair.pid";
    const char *seq_file = "/run/appstore/toolbox-custom/pair/import_seq";
    const char *tmp_dir = "/run/appstore/toolbox-custom/pair";

    for (int i = 1; i < argc; i++) {
        if (strcmp(argv[i], "--version") == 0) {
            printf("toolbox-paird %s\n", TOOLBOX_PAIRD_VERSION);
            return 0;
        }
        if (strcmp(argv[i], "--self-test") == 0) {
            if (!ct_eq("abc123", "abc123") || ct_eq("abc123", "abc124")) return 2;
            if (parse_u32("49522", 0) != 49522) return 3;
            char qv[32];
            if (!extract_query_param("a=1&t=tok99&b=2", "t", qv, sizeof(qv)) || strcmp(qv, "tok99") != 0) return 4;
            printf("SELF_TEST_OK toolbox-paird %s\n", TOOLBOX_PAIRD_VERSION);
            return 0;
        }
        if (strcmp(argv[i], "--port") == 0 && i + 1 < argc) port = parse_u32(argv[++i], 49522);
        else if (strcmp(argv[i], "--ttl") == 0 && i + 1 < argc) ttl_sec = parse_u32(argv[++i], 180);
        else if (strcmp(argv[i], "--token") == 0 && i + 1 < argc) token = argv[++i];
        else if (strcmp(argv[i], "--web-root") == 0 && i + 1 < argc) web_root = argv[++i];
        else if (strcmp(argv[i], "--helper") == 0 && i + 1 < argc) helper = argv[++i];
        else if (strcmp(argv[i], "--pid-file") == 0 && i + 1 < argc) pid_file = argv[++i];
        else if (strcmp(argv[i], "--seq-file") == 0 && i + 1 < argc) seq_file = argv[++i];
        else if (strcmp(argv[i], "--tmp-dir") == 0 && i + 1 < argc) tmp_dir = argv[++i];
    }

    if (!token || strlen(token) < 8) {
        fprintf(stderr, "toolbox-paird: --token (>=8 chars) required\n");
        return 1;
    }
    if (ttl_sec < 15) ttl_sec = 15;
    if (ttl_sec > 900) ttl_sec = 900;

    /* Never inherit parent flock FDs */
    for (int fd = 3; fd < 64; fd++) close(fd);

    signal(SIGPIPE, SIG_IGN);
    signal(SIGTERM, on_sig);
    signal(SIGINT, on_sig);

    int lfd = socket(AF_INET, SOCK_STREAM | SOCK_CLOEXEC, 0);
    if (lfd < 0) {
        perror("socket");
        return 1;
    }
    int one = 1;
    setsockopt(lfd, SOL_SOCKET, SO_REUSEADDR, &one, sizeof(one));

    struct sockaddr_in addr;
    memset(&addr, 0, sizeof(addr));
    addr.sin_family = AF_INET;
    addr.sin_addr.s_addr = htonl(INADDR_ANY);
    addr.sin_port = htons((uint16_t)port);
    if (bind(lfd, (struct sockaddr *)&addr, sizeof(addr)) != 0) {
        perror("bind");
        close(lfd);
        return 1;
    }
    if (listen(lfd, 16) != 0) {
        perror("listen");
        close(lfd);
        return 1;
    }

    if (pid_file && *pid_file) {
        int pfd = open(pid_file, O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0644);
        if (pfd >= 0) {
            char pb[32];
            int pl = snprintf(pb, sizeof(pb), "%d\n", (int)getpid());
            if (pl > 0) (void)write_all(pfd, pb, (size_t)pl);
            close(pfd);
        }
    }

    uint64_t deadline_ms = mono_ms() + (uint64_t)ttl_sec * 1000ULL;

    while (g_running && mono_ms() < deadline_ms) {
        struct pollfd pf;
        pf.fd = lfd;
        pf.events = POLLIN;
        pf.revents = 0;
        int pr = poll(&pf, 1, 500);
        if (pr <= 0) continue;
        if (pf.revents & POLLIN) {
            int cfd = accept4(lfd, NULL, NULL, SOCK_CLOEXEC);
            if (cfd >= 0) {
                handle_client(cfd, token, web_root, helper, tmp_dir, seq_file, &deadline_ms, ttl_sec);
                close(cfd);
            }
        }
    }

    close(lfd);
    if (pid_file && *pid_file) unlink(pid_file);
    return 0;
}
