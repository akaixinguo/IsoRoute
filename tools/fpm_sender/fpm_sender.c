#define _GNU_SOURCE

#include <arpa/inet.h>
#include <errno.h>
#include <getopt.h>
#include <inttypes.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <pthread.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/time.h>
#include <sys/types.h>
#include <time.h>
#include <unistd.h>

#define FPM_VERSION 1
#define FPM_TYPE_NETLINK 1
#define NLMSG_HDR_LEN 16
#define RTMSG_LEN 12
#define NLATTR_HDR_LEN 4
#define RTM_NEWROUTE 24
#define AF_INET_FPM 2
#define RTN_UNICAST 1
#define RTPROT_STATIC 4
#define RT_SCOPE_UNIVERSE 0
#define RT_TABLE_MAIN 254
#define RTA_DST 1
#define RTA_OIF 4
#define RTA_GATEWAY 5
#define FRAME_LEN 56
#define DEFAULT_HOST "127.0.0.1"
#define DEFAULT_PORT 2620
#define DEFAULT_CONNECTIONS 1
#define DEFAULT_ROUTES 100000
#define DEFAULT_BATCH 256
#define DEFAULT_PREFIX_LEN 32
#define DEFAULT_BASE_IP 0x0a000000u
#define DEFAULT_GATEWAY 0xc0000201u
#define DEFAULT_OIF 3u

struct config {
    const char *host;
    const char *source_ip;
    uint16_t port;
    uint32_t connections;
    uint64_t routes;
    uint32_t batch;
    uint8_t prefix_len;
    uint32_t base_ip_host;
    uint32_t gateway_host;
    uint32_t oif;
    int sndbuf;
    bool nodelay;
    uint32_t hold_ms;
    uint64_t start_at_ns;
};

struct thread_stats {
    uint64_t frames_sent;
    uint64_t bytes_sent;
    uint64_t first_send_ns;
    uint64_t last_send_ns;
    uint64_t connect_errors;
    uint64_t send_errors;
};

struct worker_arg {
    struct config *cfg;
    uint32_t thread_index;
    uint64_t start_route;
    uint64_t route_count;
    struct thread_stats stats;
};

static uint64_t now_ns(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (uint64_t)ts.tv_sec * 1000000000ull + (uint64_t)ts.tv_nsec;
}

static void usage(FILE *out, const char *prog) {
    fprintf(out,
            "Usage: %s [options]\n"
            "  --host ADDR           Target host (default: %s)\n"
            "  --source-ip ADDR      Local source IPv4 address to bind before connect\n"
            "  --port N              Target port (default: %u)\n"
            "  --connections N       Parallel TCP connections (default: %u)\n"
            "  --routes N            Total routes to send (default: %u)\n"
            "  --batch N             Frames per send batch (default: %u)\n"
            "  --prefix-len N        Route prefix length (default: %u)\n"
            "  --base-ip A.B.C.D     First prefix base IP (default: 10.0.0.0)\n"
            "  --gateway A.B.C.D     Gateway IP attribute (default: 192.0.2.1)\n"
            "  --oif N               Output ifindex attribute (default: %u)\n"
            "  --sndbuf BYTES        Set SO_SNDBUF if > 0\n"
            "  --start-at-ns N       Wait until CLOCK_MONOTONIC reaches N before send\n"
            "  --hold-ms N           Keep connection open after send (default: 0)\n"
            "  --no-nodelay          Do not set TCP_NODELAY\n"
            "  -h, --help            Show this help\n",
            prog,
            DEFAULT_HOST,
            DEFAULT_PORT,
            DEFAULT_CONNECTIONS,
            DEFAULT_ROUTES,
            DEFAULT_BATCH,
            DEFAULT_PREFIX_LEN,
            DEFAULT_OIF);
}

static int parse_ipv4_host(const char *text, uint32_t *out_host) {
    struct in_addr addr;
    if (inet_pton(AF_INET, text, &addr) != 1) {
        return -1;
    }
    *out_host = ntohl(addr.s_addr);
    return 0;
}

static void put_le16(uint8_t *p, uint16_t v) {
    p[0] = (uint8_t)(v & 0xffu);
    p[1] = (uint8_t)((v >> 8) & 0xffu);
}

static void put_le32(uint8_t *p, uint32_t v) {
    p[0] = (uint8_t)(v & 0xffu);
    p[1] = (uint8_t)((v >> 8) & 0xffu);
    p[2] = (uint8_t)((v >> 16) & 0xffu);
    p[3] = (uint8_t)((v >> 24) & 0xffu);
}

static void put_be16(uint8_t *p, uint16_t v) {
    p[0] = (uint8_t)((v >> 8) & 0xffu);
    p[1] = (uint8_t)(v & 0xffu);
}

static void build_frame_template(uint8_t frame[FRAME_LEN], const struct config *cfg) {
    memset(frame, 0, FRAME_LEN);

    frame[0] = FPM_VERSION;
    frame[1] = FPM_TYPE_NETLINK;
    put_be16(&frame[2], FRAME_LEN);

    put_le32(&frame[4], FRAME_LEN - 4);
    put_le16(&frame[8], RTM_NEWROUTE);
    put_le16(&frame[10], 0);
    put_le32(&frame[12], 0);
    put_le32(&frame[16], 0);

    frame[20] = AF_INET_FPM;
    frame[21] = cfg->prefix_len;
    frame[22] = 0;
    frame[23] = 0;
    frame[24] = RT_TABLE_MAIN;
    frame[25] = RTPROT_STATIC;
    frame[26] = RT_SCOPE_UNIVERSE;
    frame[27] = RTN_UNICAST;
    put_le32(&frame[28], 0);

    put_le16(&frame[32], 8);
    put_le16(&frame[34], RTA_DST);

    put_le16(&frame[40], 8);
    put_le16(&frame[42], RTA_GATEWAY);
    put_le32(&frame[44], cfg->gateway_host);

    put_le16(&frame[48], 8);
    put_le16(&frame[50], RTA_OIF);
    put_le32(&frame[52], cfg->oif);
}

static int connect_target(const struct config *cfg) {
    int fd = socket(AF_INET, SOCK_STREAM, 0);
    if (fd < 0) {
        return -1;
    }

    if (cfg->sndbuf > 0) {
        (void)setsockopt(fd, SOL_SOCKET, SO_SNDBUF, &cfg->sndbuf, sizeof(cfg->sndbuf));
    }
    if (cfg->nodelay) {
        int one = 1;
        (void)setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, sizeof(one));
    }

    if (cfg->source_ip != NULL && cfg->source_ip[0] != '\0') {
        struct sockaddr_in local_addr;
        memset(&local_addr, 0, sizeof(local_addr));
        local_addr.sin_family = AF_INET;
        local_addr.sin_port = htons(0);
        if (inet_pton(AF_INET, cfg->source_ip, &local_addr.sin_addr) != 1) {
            close(fd);
            errno = EINVAL;
            return -1;
        }
        if (bind(fd, (struct sockaddr *)&local_addr, sizeof(local_addr)) != 0) {
            int saved = errno;
            close(fd);
            errno = saved;
            return -1;
        }
    }

    struct sockaddr_in addr;
    memset(&addr, 0, sizeof(addr));
    addr.sin_family = AF_INET;
    addr.sin_port = htons(cfg->port);
    if (inet_pton(AF_INET, cfg->host, &addr.sin_addr) != 1) {
        close(fd);
        errno = EINVAL;
        return -1;
    }
    if (connect(fd, (struct sockaddr *)&addr, sizeof(addr)) != 0) {
        int saved = errno;
        close(fd);
        errno = saved;
        return -1;
    }
    return fd;
}

static int send_all(int fd, const uint8_t *buf, size_t len) {
    size_t off = 0;
    while (off < len) {
        ssize_t n = send(fd, buf + off, len - off, 0);
        if (n < 0) {
            if (errno == EINTR) {
                continue;
            }
            return -1;
        }
        if (n == 0) {
            errno = EPIPE;
            return -1;
        }
        off += (size_t)n;
    }
    return 0;
}

static void wait_until_ns(uint64_t target_ns) {
    if (target_ns == 0) {
        return;
    }
    struct timespec ts;
    ts.tv_sec = (time_t)(target_ns / 1000000000ull);
    ts.tv_nsec = (long)(target_ns % 1000000000ull);
    while (clock_nanosleep(CLOCK_MONOTONIC, TIMER_ABSTIME, &ts, NULL) != 0) {
        continue;
    }
}

static void encode_route(uint8_t frame[FRAME_LEN], uint32_t dst_host) {
    put_le32(&frame[36], dst_host);
}

static void *worker_main(void *opaque) {
    struct worker_arg *arg = (struct worker_arg *)opaque;
    const struct config *cfg = arg->cfg;
    uint8_t frame_template[FRAME_LEN];
    build_frame_template(frame_template, cfg);

    size_t batch_frames = cfg->batch;
    if (batch_frames == 0) {
        batch_frames = 1;
    }
    uint8_t *batch_buf = malloc(batch_frames * FRAME_LEN);
    if (batch_buf == NULL) {
        arg->stats.send_errors++;
        return NULL;
    }

    int fd = connect_target(cfg);
    if (fd < 0) {
        arg->stats.connect_errors++;
        free(batch_buf);
        return NULL;
    }

    wait_until_ns(cfg->start_at_ns);

    uint64_t sent = 0;
    while (sent < arg->route_count) {
        size_t frames = batch_frames;
        uint64_t remain = arg->route_count - sent;
        if (remain < frames) {
            frames = (size_t)remain;
        }

        for (size_t i = 0; i < frames; i++) {
            uint8_t *frame = batch_buf + i * FRAME_LEN;
            memcpy(frame, frame_template, FRAME_LEN);
            uint32_t route_id = (uint32_t)(arg->start_route + sent + i);
            encode_route(frame, cfg->base_ip_host + route_id);
        }

        uint64_t ts = now_ns();
        if (arg->stats.first_send_ns == 0) {
            arg->stats.first_send_ns = ts;
        }
        if (send_all(fd, batch_buf, frames * FRAME_LEN) != 0) {
            arg->stats.send_errors++;
            break;
        }
        arg->stats.last_send_ns = now_ns();
        arg->stats.frames_sent += frames;
        arg->stats.bytes_sent += frames * FRAME_LEN;
        sent += frames;
    }

    if (cfg->hold_ms > 0) {
        usleep((useconds_t)cfg->hold_ms * 1000u);
    }
    shutdown(fd, SHUT_WR);
    close(fd);
    free(batch_buf);
    return NULL;
}

static int parse_args(int argc, char **argv, struct config *cfg) {
    static const struct option long_opts[] = {
        {"host", required_argument, NULL, 1},
        {"source-ip", required_argument, NULL, 13},
        {"port", required_argument, NULL, 2},
        {"connections", required_argument, NULL, 3},
        {"routes", required_argument, NULL, 4},
        {"batch", required_argument, NULL, 5},
        {"prefix-len", required_argument, NULL, 6},
        {"base-ip", required_argument, NULL, 7},
        {"gateway", required_argument, NULL, 8},
        {"oif", required_argument, NULL, 9},
        {"sndbuf", required_argument, NULL, 10},
        {"start-at-ns", required_argument, NULL, 14},
        {"hold-ms", required_argument, NULL, 11},
        {"no-nodelay", no_argument, NULL, 12},
        {"help", no_argument, NULL, 'h'},
        {0, 0, 0, 0},
    };

    cfg->host = DEFAULT_HOST;
    cfg->source_ip = NULL;
    cfg->port = DEFAULT_PORT;
    cfg->connections = DEFAULT_CONNECTIONS;
    cfg->routes = DEFAULT_ROUTES;
    cfg->batch = DEFAULT_BATCH;
    cfg->prefix_len = DEFAULT_PREFIX_LEN;
    cfg->base_ip_host = DEFAULT_BASE_IP;
    cfg->gateway_host = DEFAULT_GATEWAY;
    cfg->oif = DEFAULT_OIF;
    cfg->sndbuf = 0;
    cfg->nodelay = true;
    cfg->hold_ms = 0;
    cfg->start_at_ns = 0;

    while (1) {
        int opt = getopt_long(argc, argv, "h", long_opts, NULL);
        if (opt == -1) {
            break;
        }
        switch (opt) {
        case 1:
            cfg->host = optarg;
            break;
        case 13:
            cfg->source_ip = optarg;
            break;
        case 2:
            cfg->port = (uint16_t)strtoul(optarg, NULL, 10);
            break;
        case 3:
            cfg->connections = (uint32_t)strtoul(optarg, NULL, 10);
            break;
        case 4:
            cfg->routes = strtoull(optarg, NULL, 10);
            break;
        case 5:
            cfg->batch = (uint32_t)strtoul(optarg, NULL, 10);
            break;
        case 6:
            cfg->prefix_len = (uint8_t)strtoul(optarg, NULL, 10);
            break;
        case 7:
            if (parse_ipv4_host(optarg, &cfg->base_ip_host) != 0) {
                fprintf(stderr, "invalid --base-ip: %s\n", optarg);
                return -1;
            }
            break;
        case 8:
            if (parse_ipv4_host(optarg, &cfg->gateway_host) != 0) {
                fprintf(stderr, "invalid --gateway: %s\n", optarg);
                return -1;
            }
            break;
        case 9:
            cfg->oif = (uint32_t)strtoul(optarg, NULL, 10);
            break;
        case 10:
            cfg->sndbuf = (int)strtol(optarg, NULL, 10);
            break;
        case 14:
            cfg->start_at_ns = strtoull(optarg, NULL, 10);
            break;
        case 11:
            cfg->hold_ms = (uint32_t)strtoul(optarg, NULL, 10);
            break;
        case 12:
            cfg->nodelay = false;
            break;
        case 'h':
            usage(stdout, argv[0]);
            exit(0);
        default:
            usage(stderr, argv[0]);
            return -1;
        }
    }

    if (cfg->connections == 0 || cfg->routes == 0 || cfg->batch == 0 || cfg->prefix_len > 32) {
        fprintf(stderr, "invalid arguments\n");
        return -1;
    }
    return 0;
}

int main(int argc, char **argv) {
    struct config cfg;
    if (parse_args(argc, argv, &cfg) != 0) {
        return 2;
    }

    pthread_t *threads = calloc(cfg.connections, sizeof(*threads));
    struct worker_arg *args = calloc(cfg.connections, sizeof(*args));
    if (threads == NULL || args == NULL) {
        fprintf(stderr, "allocation failure\n");
        free(threads);
        free(args);
        return 1;
    }

    uint64_t routes_per_conn = cfg.routes / cfg.connections;
    uint64_t extra = cfg.routes % cfg.connections;
    uint64_t next_start = 0;
    for (uint32_t i = 0; i < cfg.connections; i++) {
        args[i].cfg = &cfg;
        args[i].thread_index = i;
        args[i].start_route = next_start;
        args[i].route_count = routes_per_conn + (i < extra ? 1u : 0u);
        next_start += args[i].route_count;
        if (pthread_create(&threads[i], NULL, worker_main, &args[i]) != 0) {
            fprintf(stderr, "pthread_create failed for worker %u\n", i);
            cfg.connections = i;
            break;
        }
    }

    uint64_t frames_sent = 0;
    uint64_t bytes_sent = 0;
    uint64_t first_send_ns = 0;
    uint64_t last_send_ns = 0;
    uint64_t connect_errors = 0;
    uint64_t send_errors = 0;
    for (uint32_t i = 0; i < cfg.connections; i++) {
        pthread_join(threads[i], NULL);
        frames_sent += args[i].stats.frames_sent;
        bytes_sent += args[i].stats.bytes_sent;
        connect_errors += args[i].stats.connect_errors;
        send_errors += args[i].stats.send_errors;
        if (args[i].stats.first_send_ns > 0 &&
            (first_send_ns == 0 || args[i].stats.first_send_ns < first_send_ns)) {
            first_send_ns = args[i].stats.first_send_ns;
        }
        if (args[i].stats.last_send_ns > last_send_ns) {
            last_send_ns = args[i].stats.last_send_ns;
        }
    }

    double wall_s = 0.0;
    if (last_send_ns > first_send_ns && first_send_ns > 0) {
        wall_s = (double)(last_send_ns - first_send_ns) / 1e9;
    }
    double send_rps = 0.0;
    double send_bps = 0.0;
    if (wall_s > 0.0) {
        send_rps = (double)frames_sent / wall_s;
        send_bps = (double)bytes_sent / wall_s;
    }

    printf("{\"host\":\"%s\",\"port\":%u,\"connections\":%u,\"routes_requested\":%" PRIu64
           ",\"frames_sent\":%" PRIu64 ",\"bytes_sent\":%" PRIu64
           ",\"connect_errors\":%" PRIu64 ",\"send_errors\":%" PRIu64
           ",\"first_send_ns\":%" PRIu64 ",\"last_send_ns\":%" PRIu64
           ",\"send_window_s\":%.9f,\"send_rps\":%.3f,\"send_bps\":%.3f}\n",
           cfg.host, cfg.port, cfg.connections, cfg.routes, frames_sent, bytes_sent,
           connect_errors, send_errors, first_send_ns, last_send_ns, wall_s, send_rps, send_bps);

    free(threads);
    free(args);
    return (connect_errors == 0 && send_errors == 0 && frames_sent == cfg.routes) ? 0 : 1;
}
