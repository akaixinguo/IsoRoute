#define _GNU_SOURCE

#include <arpa/inet.h>
#include <errno.h>
#include <fcntl.h>
#include <getopt.h>
#include <inttypes.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <signal.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/epoll.h>
#include <sys/resource.h>
#include <sys/socket.h>
#include <sys/types.h>
#include <time.h>
#include <unistd.h>

#define DEFAULT_HOST "0.0.0.0"
#define DEFAULT_PORT 2620
#define DEFAULT_BACKLOG 8192
#define DEFAULT_READ_BUF (256u * 1024u)
#define DEFAULT_EPOLL_MAX_EVENTS 1024
#define DEFAULT_POLL_TIMEOUT_MS 200
#define FPM_HEADER_LEN 4

struct config {
    const char *host;
    uint16_t port;
    int backlog;
    size_t read_buf_size;
    int epoll_max_events;
    int poll_timeout_ms;
    int socket_rcvbuf;
    uint32_t duration_ms;
    const char *ready_file;
};

struct stats {
    uint64_t accepted_connections;
    uint64_t closed_connections;
    uint64_t active_connections;
    uint64_t header_complete_count;
    uint64_t payload_complete_count;
    uint64_t complete_messages;
    uint64_t bytes_received;
    uint64_t invalid_headers;
    uint64_t read_errors;
    uint64_t first_header_ns;
    uint64_t last_header_ns;
    uint64_t first_payload_ns;
    uint64_t last_payload_ns;
};

struct conn_state {
    uint8_t header[FPM_HEADER_LEN];
    size_t header_have;
    uint32_t payload_remaining;
};

struct server_ctx {
    struct config cfg;
    int listen_fd;
    int epoll_fd;
    struct conn_state **states;
    size_t states_cap;
    struct stats st;
    volatile sig_atomic_t stop;
};

static struct server_ctx *g_ctx = NULL;

static uint64_t now_ns(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (uint64_t)ts.tv_sec * 1000000000ull + (uint64_t)ts.tv_nsec;
}

static void usage(FILE *out, const char *prog) {
    fprintf(out,
            "Usage: %s [options]\n"
            "  --host ADDR            Listen host (default: %s)\n"
            "  --port N               Listen port (default: %u)\n"
            "  --backlog N            Listen backlog (default: %d)\n"
            "  --read-buf BYTES       Per-read buffer size (default: %u)\n"
            "  --epoll-events N       Max epoll events per wait (default: %d)\n"
            "  --poll-timeout-ms N    epoll_wait timeout (default: %d)\n"
            "  --socket-rcvbuf BYTES  Set SO_RCVBUF on accepted sockets if > 0\n"
            "  --duration-ms N        Auto stop after N ms (default: 0 = unlimited)\n"
            "  --ready-file PATH      Write a file once listen() succeeds\n"
            "  -h, --help             Show this help\n",
            prog,
            DEFAULT_HOST,
            DEFAULT_PORT,
            DEFAULT_BACKLOG,
            DEFAULT_READ_BUF,
            DEFAULT_EPOLL_MAX_EVENTS,
            DEFAULT_POLL_TIMEOUT_MS);
}

static void record_first(uint64_t *slot, uint64_t value) {
    if (*slot == 0 || value < *slot) {
        *slot = value;
    }
}

static void signal_handler(int signo) {
    (void)signo;
    if (g_ctx != NULL) {
        g_ctx->stop = 1;
    }
}

static int set_nonblock(int fd) {
    int flags = fcntl(fd, F_GETFL, 0);
    if (flags < 0) {
        return -1;
    }
    if (fcntl(fd, F_SETFL, flags | O_NONBLOCK) != 0) {
        return -1;
    }
    return 0;
}

static void close_connection(struct server_ctx *ctx, int fd) {
    if (fd < 0 || (size_t)fd >= ctx->states_cap || ctx->states[fd] == NULL) {
        return;
    }
    free(ctx->states[fd]);
    ctx->states[fd] = NULL;
    (void)epoll_ctl(ctx->epoll_fd, EPOLL_CTL_DEL, fd, NULL);
    close(fd);
    ctx->st.closed_connections++;
    if (ctx->st.active_connections > 0) {
        ctx->st.active_connections--;
    }
}

static int ensure_state_capacity(struct server_ctx *ctx, int fd) {
    if (fd < 0) {
        return -1;
    }
    if ((size_t)fd < ctx->states_cap) {
        return 0;
    }
    size_t new_cap = ctx->states_cap == 0 ? 1024u : ctx->states_cap;
    while (new_cap <= (size_t)fd) {
        new_cap *= 2u;
    }
    struct conn_state **next = realloc(ctx->states, new_cap * sizeof(*next));
    if (next == NULL) {
        return -1;
    }
    memset(next + ctx->states_cap, 0, (new_cap - ctx->states_cap) * sizeof(*next));
    ctx->states = next;
    ctx->states_cap = new_cap;
    return 0;
}

static int register_connection(struct server_ctx *ctx, int fd) {
    if (ensure_state_capacity(ctx, fd) != 0) {
        return -1;
    }

    struct conn_state *state = calloc(1, sizeof(*state));
    if (state == NULL) {
        return -1;
    }

    if (ctx->cfg.socket_rcvbuf > 0) {
        (void)setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &ctx->cfg.socket_rcvbuf, sizeof(ctx->cfg.socket_rcvbuf));
    }
    {
        int one = 1;
        (void)setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, sizeof(one));
    }

    struct epoll_event ev;
    memset(&ev, 0, sizeof(ev));
    ev.events = EPOLLIN | EPOLLRDHUP | EPOLLHUP | EPOLLERR | EPOLLET;
    ev.data.fd = fd;
    if (epoll_ctl(ctx->epoll_fd, EPOLL_CTL_ADD, fd, &ev) != 0) {
        free(state);
        return -1;
    }

    ctx->states[fd] = state;
    ctx->st.accepted_connections++;
    ctx->st.active_connections++;
    return 0;
}

static bool process_buffer(struct server_ctx *ctx, struct conn_state *state, const uint8_t *buf, size_t len) {
    size_t off = 0;

    while (off < len) {
        if (state->payload_remaining > 0) {
            size_t chunk = state->payload_remaining;
            if (chunk > len - off) {
                chunk = len - off;
            }
            state->payload_remaining -= (uint32_t)chunk;
            off += chunk;
            if (state->payload_remaining == 0) {
                uint64_t payload_ns = now_ns();
                ctx->st.payload_complete_count++;
                ctx->st.complete_messages++;
                record_first(&ctx->st.first_payload_ns, payload_ns);
                ctx->st.last_payload_ns = payload_ns;
            }
            continue;
        }

        size_t need = FPM_HEADER_LEN - state->header_have;
        size_t take = need;
        if (take > len - off) {
            take = len - off;
        }
        memcpy(state->header + state->header_have, buf + off, take);
        state->header_have += take;
        off += take;
        if (state->header_have < FPM_HEADER_LEN) {
            continue;
        }

        uint64_t header_ns = now_ns();
        uint16_t total_len = ((uint16_t)state->header[2] << 8) | (uint16_t)state->header[3];
        state->header_have = 0;

        if (total_len < FPM_HEADER_LEN) {
            ctx->st.invalid_headers++;
            return false;
        }

        ctx->st.header_complete_count++;
        record_first(&ctx->st.first_header_ns, header_ns);
        ctx->st.last_header_ns = header_ns;

        state->payload_remaining = (uint32_t)(total_len - FPM_HEADER_LEN);
        if (state->payload_remaining == 0) {
            ctx->st.payload_complete_count++;
            ctx->st.complete_messages++;
            record_first(&ctx->st.first_payload_ns, header_ns);
            ctx->st.last_payload_ns = header_ns;
        }
    }

    return true;
}

static void drain_connection(struct server_ctx *ctx, int fd, uint8_t *read_buf) {
    struct conn_state *state;
    if (fd < 0 || (size_t)fd >= ctx->states_cap) {
        close(fd);
        return;
    }
    state = ctx->states[fd];
    if (state == NULL) {
        close(fd);
        return;
    }

    while (!ctx->stop) {
        ssize_t n = recv(fd, read_buf, ctx->cfg.read_buf_size, 0);
        if (n > 0) {
            ctx->st.bytes_received += (uint64_t)n;
            if (!process_buffer(ctx, state, read_buf, (size_t)n)) {
                close_connection(ctx, fd);
                return;
            }
            continue;
        }
        if (n == 0) {
            close_connection(ctx, fd);
            return;
        }
        if (errno == EINTR) {
            continue;
        }
        if (errno == EAGAIN || errno == EWOULDBLOCK) {
            return;
        }
        ctx->st.read_errors++;
        close_connection(ctx, fd);
        return;
    }
}

static int parse_args(int argc, char **argv, struct config *cfg) {
    static const struct option opts[] = {
        {"host", required_argument, NULL, 1},
        {"port", required_argument, NULL, 2},
        {"backlog", required_argument, NULL, 3},
        {"read-buf", required_argument, NULL, 4},
        {"epoll-events", required_argument, NULL, 5},
        {"poll-timeout-ms", required_argument, NULL, 6},
        {"socket-rcvbuf", required_argument, NULL, 7},
        {"duration-ms", required_argument, NULL, 8},
        {"ready-file", required_argument, NULL, 9},
        {"help", no_argument, NULL, 'h'},
        {0, 0, 0, 0},
    };

    cfg->host = DEFAULT_HOST;
    cfg->port = DEFAULT_PORT;
    cfg->backlog = DEFAULT_BACKLOG;
    cfg->read_buf_size = DEFAULT_READ_BUF;
    cfg->epoll_max_events = DEFAULT_EPOLL_MAX_EVENTS;
    cfg->poll_timeout_ms = DEFAULT_POLL_TIMEOUT_MS;
    cfg->socket_rcvbuf = 0;
    cfg->duration_ms = 0;
    cfg->ready_file = NULL;

    while (1) {
        int opt = getopt_long(argc, argv, "h", opts, NULL);
        if (opt == -1) {
            break;
        }
        switch (opt) {
        case 1:
            cfg->host = optarg;
            break;
        case 2:
            cfg->port = (uint16_t)strtoul(optarg, NULL, 10);
            break;
        case 3:
            cfg->backlog = (int)strtol(optarg, NULL, 10);
            break;
        case 4:
            cfg->read_buf_size = (size_t)strtoull(optarg, NULL, 10);
            break;
        case 5:
            cfg->epoll_max_events = (int)strtol(optarg, NULL, 10);
            break;
        case 6:
            cfg->poll_timeout_ms = (int)strtol(optarg, NULL, 10);
            break;
        case 7:
            cfg->socket_rcvbuf = (int)strtol(optarg, NULL, 10);
            break;
        case 8:
            cfg->duration_ms = (uint32_t)strtoul(optarg, NULL, 10);
            break;
        case 9:
            cfg->ready_file = optarg;
            break;
        case 'h':
            usage(stdout, argv[0]);
            exit(0);
        default:
            usage(stderr, argv[0]);
            return -1;
        }
    }

    if (cfg->port == 0 || cfg->backlog <= 0 || cfg->read_buf_size == 0 ||
        cfg->epoll_max_events <= 0 || cfg->poll_timeout_ms < 0) {
        return -1;
    }
    return 0;
}

int main(int argc, char **argv) {
    struct server_ctx ctx;
    memset(&ctx, 0, sizeof(ctx));
    ctx.listen_fd = -1;
    ctx.epoll_fd = -1;

    if (parse_args(argc, argv, &ctx.cfg) != 0) {
        usage(stderr, argv[0]);
        return 2;
    }

    {
        struct rlimit rl;
        if (getrlimit(RLIMIT_NOFILE, &rl) == 0 && rl.rlim_cur > 0 && rl.rlim_cur < (rlim_t)(1u << 20)) {
            ctx.states_cap = (size_t)rl.rlim_cur;
        } else {
            ctx.states_cap = 65536u;
        }
        ctx.states = calloc(ctx.states_cap, sizeof(*ctx.states));
        if (ctx.states == NULL) {
            perror("calloc(states)");
            return 1;
        }
    }

    g_ctx = &ctx;
    signal(SIGINT, signal_handler);
    signal(SIGTERM, signal_handler);

    ctx.listen_fd = socket(AF_INET, SOCK_STREAM, 0);
    if (ctx.listen_fd < 0) {
        perror("socket");
        free(ctx.states);
        return 1;
    }

    {
        int one = 1;
        (void)setsockopt(ctx.listen_fd, SOL_SOCKET, SO_REUSEADDR, &one, sizeof(one));
        (void)setsockopt(ctx.listen_fd, SOL_SOCKET, SO_REUSEPORT, &one, sizeof(one));
    }
    if (set_nonblock(ctx.listen_fd) != 0) {
        perror("set_nonblock(listen)");
        close(ctx.listen_fd);
        free(ctx.states);
        return 1;
    }

    {
        struct sockaddr_in addr;
        memset(&addr, 0, sizeof(addr));
        addr.sin_family = AF_INET;
        addr.sin_port = htons(ctx.cfg.port);
        if (inet_pton(AF_INET, ctx.cfg.host, &addr.sin_addr) != 1) {
            fprintf(stderr, "invalid host: %s\n", ctx.cfg.host);
            close(ctx.listen_fd);
            free(ctx.states);
            return 1;
        }
        if (bind(ctx.listen_fd, (struct sockaddr *)&addr, sizeof(addr)) != 0) {
            perror("bind");
            close(ctx.listen_fd);
            free(ctx.states);
            return 1;
        }
    }

    if (listen(ctx.listen_fd, ctx.cfg.backlog) != 0) {
        perror("listen");
        close(ctx.listen_fd);
        free(ctx.states);
        return 1;
    }

    ctx.epoll_fd = epoll_create1(EPOLL_CLOEXEC);
    if (ctx.epoll_fd < 0) {
        perror("epoll_create1");
        close(ctx.listen_fd);
        free(ctx.states);
        return 1;
    }

    {
        struct epoll_event ev;
        memset(&ev, 0, sizeof(ev));
        ev.events = EPOLLIN | EPOLLET;
        ev.data.fd = ctx.listen_fd;
        if (epoll_ctl(ctx.epoll_fd, EPOLL_CTL_ADD, ctx.listen_fd, &ev) != 0) {
            perror("epoll_ctl(listen)");
            close(ctx.epoll_fd);
            close(ctx.listen_fd);
            free(ctx.states);
            return 1;
        }
    }

    if (ctx.cfg.ready_file != NULL) {
        FILE *rf = fopen(ctx.cfg.ready_file, "w");
        if (rf != NULL) {
            fprintf(rf, "ready\n");
            fclose(rf);
        }
    }

    uint8_t *read_buf = malloc(ctx.cfg.read_buf_size);
    struct epoll_event *events = calloc((size_t)ctx.cfg.epoll_max_events, sizeof(*events));
    if (read_buf == NULL || events == NULL) {
        perror("alloc buffers");
        free(events);
        free(read_buf);
        close(ctx.epoll_fd);
        close(ctx.listen_fd);
        free(ctx.states);
        return 1;
    }

    uint64_t deadline_ns = 0;
    if (ctx.cfg.duration_ms > 0) {
        deadline_ns = now_ns() + (uint64_t)ctx.cfg.duration_ms * 1000000ull;
    }

    while (!ctx.stop) {
        if (deadline_ns > 0 && now_ns() >= deadline_ns) {
            ctx.stop = 1;
            break;
        }

        int n = epoll_wait(ctx.epoll_fd, events, ctx.cfg.epoll_max_events, ctx.cfg.poll_timeout_ms);
        if (n < 0) {
            if (errno == EINTR) {
                continue;
            }
            perror("epoll_wait");
            ctx.stop = 1;
            break;
        }
        if (n == 0) {
            continue;
        }

        for (int i = 0; i < n; i++) {
            int fd = events[i].data.fd;
            uint32_t evs = events[i].events;

            if (fd == ctx.listen_fd) {
                while (!ctx.stop) {
                    int conn = accept4(ctx.listen_fd, NULL, NULL, SOCK_NONBLOCK | SOCK_CLOEXEC);
                    if (conn < 0) {
                        if (errno == EINTR) {
                            continue;
                        }
                        if (errno == EAGAIN || errno == EWOULDBLOCK) {
                            break;
                        }
                        perror("accept4");
                        ctx.stop = 1;
                        break;
                    }
                    if (register_connection(&ctx, conn) != 0) {
                        close(conn);
                    }
                }
                continue;
            }

            if (evs & (EPOLLERR | EPOLLHUP | EPOLLRDHUP)) {
                drain_connection(&ctx, fd, read_buf);
                if ((size_t)fd < ctx.states_cap && ctx.states[fd] != NULL) {
                    close_connection(&ctx, fd);
                }
                continue;
            }

            if (evs & EPOLLIN) {
                drain_connection(&ctx, fd, read_buf);
            }
        }
    }

    if (ctx.listen_fd >= 0) {
        close(ctx.listen_fd);
        ctx.listen_fd = -1;
    }

    for (size_t fd = 0; fd < ctx.states_cap; fd++) {
        if (ctx.states[fd] != NULL) {
            close_connection(&ctx, (int)fd);
        }
    }

    uint64_t message_window_ns = 0;
    uint64_t header_window_ns = 0;
    if (ctx.st.last_payload_ns > ctx.st.first_payload_ns && ctx.st.first_payload_ns > 0) {
        message_window_ns = ctx.st.last_payload_ns - ctx.st.first_payload_ns;
    }
    if (ctx.st.last_header_ns > ctx.st.first_header_ns && ctx.st.first_header_ns > 0) {
        header_window_ns = ctx.st.last_header_ns - ctx.st.first_header_ns;
    }

    double message_window_s = message_window_ns > 0 ? (double)message_window_ns / 1e9 : 0.0;
    double header_window_s = header_window_ns > 0 ? (double)header_window_ns / 1e9 : 0.0;
    double message_rps = message_window_s > 0 ? (double)ctx.st.complete_messages / message_window_s : 0.0;
    double header_rps = header_window_s > 0 ? (double)ctx.st.header_complete_count / header_window_s : 0.0;
    double bytes_per_s = message_window_s > 0 ? (double)ctx.st.bytes_received / message_window_s : 0.0;

    printf("{\"listen\":\"%s:%u\",\"accepted_connections\":%" PRIu64
           ",\"closed_connections\":%" PRIu64 ",\"active_connections\":%" PRIu64
           ",\"header_complete_count\":%" PRIu64 ",\"payload_complete_count\":%" PRIu64
           ",\"complete_messages\":%" PRIu64 ",\"bytes_received\":%" PRIu64
           ",\"invalid_headers\":%" PRIu64 ",\"read_errors\":%" PRIu64
           ",\"header_window_s\":%.9f,\"message_window_s\":%.9f"
           ",\"header_rps\":%.3f,\"message_rps\":%.3f,\"bytes_per_s\":%.3f}\n",
           ctx.cfg.host, ctx.cfg.port,
           ctx.st.accepted_connections, ctx.st.closed_connections, ctx.st.active_connections,
           ctx.st.header_complete_count, ctx.st.payload_complete_count, ctx.st.complete_messages,
           ctx.st.bytes_received, ctx.st.invalid_headers, ctx.st.read_errors,
           header_window_s, message_window_s, header_rps, message_rps, bytes_per_s);

    free(events);
    free(read_buf);
    if (ctx.epoll_fd >= 0) {
        close(ctx.epoll_fd);
    }
    free(ctx.states);
    return 0;
}
