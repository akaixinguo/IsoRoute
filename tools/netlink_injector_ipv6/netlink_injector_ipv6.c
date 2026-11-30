#define _GNU_SOURCE
#include <arpa/inet.h>
#include <errno.h>
#include <getopt.h>
#include <inttypes.h>
#include <linux/netlink.h>
#include <linux/rtnetlink.h>
#include <poll.h>
#include <pthread.h>
#include <sched.h>
#include <stdatomic.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <time.h>
#include <unistd.h>

#define DEFAULT_COUNT 1000ULL
#define DEFAULT_THREADS 1U
#define DEFAULT_BATCH 64U
#define DEFAULT_TABLE RT_TABLE_MAIN
#define DEFAULT_PREFIX "2001:db8::/64"
#define DEFAULT_MODE "network"
#define DEFAULT_OP "add"
#define DEFAULT_TABLE_MODE "shared"
#define DEFAULT_SOCK_BUF (4U * 1024U * 1024U)
#define MAX_BATCH 65535U
#define MAX_ROUTE_MSG 128U
#define ACK_RECVMMSG_VLEN 8U
#define ACK_IDLE_POLLS_AFTER_SEND 10U
#define LATENCY_HIST_BUCKETS 8192U
#define LATENCY_HIST_BUCKET_NS 10000ULL

enum op_mode {
    OP_MODE_ADD = 0,
    OP_MODE_DELETE = 1,
    OP_MODE_FLUSH = 2,
};

enum prefix_mode {
    PREFIX_MODE_NETWORK = 0,
    PREFIX_MODE_HOST = 1,
    PREFIX_MODE_STRIDE = 2,
};

enum table_mode {
    TABLE_MODE_SHARED = 0,
    TABLE_MODE_PER_THREAD = 1,
};

struct cpu_list {
    int *items;
    size_t count;
    size_t capacity;
};

struct config {
    uint64_t count;
    unsigned int threads;
    unsigned int batch_size;
    uint32_t table;
    enum table_mode table_mode;
    enum op_mode op_mode;
    enum prefix_mode prefix_mode;
    struct in6_addr base_addr;
    uint8_t prefix_len;
    uint64_t stride;
    bool has_nexthop;
    struct in6_addr nexthop;
    uint32_t oif;
    bool ack;
    bool latency;
    char *latency_hist_file;
    bool dry_run;
    unsigned int sndbuf;
    unsigned int rcvbuf;
    struct cpu_list affinity;
};

struct worker_stats {
    uint64_t routes_target;
    uint64_t routes_sent;
    uint64_t batches_sent;
    uint64_t bytes_sent;
    uint64_t send_errors;
    uint64_t recv_calls;
    uint64_t recv_errors;
    uint64_t ack_ok;
    uint64_t ack_err;
    uint64_t ack_ignored;
    uint64_t latency_samples;
    uint64_t latency_skipped;
    uint64_t latency_total_ns;
    uint64_t latency_min_ns;
    uint64_t latency_max_ns;
    int first_errno;
    uint32_t first_seq;
    int assigned_cpu;
};

struct ack_state {
    atomic_ullong expected;
    atomic_ullong seen;
    atomic_int sender_done;
};

struct worker_ctx {
    unsigned int thread_id;
    uint64_t begin;
    uint64_t end;
    uint32_t seq;
    uint32_t seq_base;
    uint32_t table;
    const struct config *cfg;
    int fd;
    atomic_ullong *send_ts;
    uint64_t *latency_hist;
    struct ack_state ack_state;
    struct worker_stats stats;
};

static uint64_t monotonic_ns(void)
{
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (uint64_t) ts.tv_sec * 1000000000ULL + (uint64_t) ts.tv_nsec;
}

static void cpu_list_free(struct cpu_list *list)
{
    free(list->items);
    list->items = NULL;
    list->count = 0;
    list->capacity = 0;
}

static int cpu_list_push(struct cpu_list *list, int cpu)
{
    if (list->count == list->capacity) {
        size_t new_cap = list->capacity == 0 ? 8 : list->capacity * 2;
        int *new_items = realloc(list->items, new_cap * sizeof(*new_items));
        if (new_items == NULL) {
            return -1;
        }
        list->items = new_items;
        list->capacity = new_cap;
    }
    list->items[list->count++] = cpu;
    return 0;
}

static int parse_u32(const char *text, uint32_t *value)
{
    char *end = NULL;
    unsigned long parsed;

    errno = 0;
    parsed = strtoul(text, &end, 10);
    if (errno != 0 || end == text || *end != '\0' || parsed > UINT32_MAX) {
        return -1;
    }
    *value = (uint32_t) parsed;
    return 0;
}

static int parse_u64(const char *text, uint64_t *value)
{
    char *end = NULL;
    unsigned long long parsed;

    errno = 0;
    parsed = strtoull(text, &end, 10);
    if (errno != 0 || end == text || *end != '\0') {
        return -1;
    }
    *value = (uint64_t) parsed;
    return 0;
}

static int parse_ipv6_host(const char *text, struct in6_addr *addr)
{
    if (inet_pton(AF_INET6, text, addr) != 1) {
        return -1;
    }
    return 0;
}

static unsigned __int128 prefix_mask_u128(uint8_t prefix_len)
{
    unsigned __int128 all = ~((unsigned __int128) 0);

    if (prefix_len == 0) {
        return 0;
    }
    if (prefix_len >= 128) {
        return all;
    }
    return all << (128 - prefix_len);
}

static unsigned __int128 in6_to_u128(const struct in6_addr *addr)
{
    unsigned __int128 v = 0;
    unsigned int i = 0;

    for (i = 0; i < 16; i++) {
        v = (v << 8) | (unsigned __int128) addr->s6_addr[i];
    }
    return v;
}

static void u128_to_in6(unsigned __int128 v, struct in6_addr *addr)
{
    int i = 0;

    for (i = 15; i >= 0; i--) {
        addr->s6_addr[i] = (uint8_t) (v & 0xff);
        v >>= 8;
    }
}

static int u128_mul_u64_checked(unsigned __int128 a, uint64_t b, unsigned __int128 *out)
{
    unsigned __int128 prod = 0;

    if (a == 0 || b == 0) {
        *out = 0;
        return 0;
    }
    prod = a * (unsigned __int128) b;
    if (prod / a != (unsigned __int128) b) {
        errno = ERANGE;
        return -1;
    }
    *out = prod;
    return 0;
}

static int u128_add_checked(unsigned __int128 a, unsigned __int128 b, unsigned __int128 *out)
{
    unsigned __int128 sum = a + b;

    if (sum < a) {
        errno = ERANGE;
        return -1;
    }
    *out = sum;
    return 0;
}

static int parse_base_prefix(const char *text, struct in6_addr *addr, uint8_t *prefix_len)
{
    char copy[128];
    char *slash = NULL;
    struct in6_addr parsed;
    unsigned long parsed_len;
    char *end = NULL;
    unsigned __int128 base = 0;

    if (strlen(text) >= sizeof(copy)) {
        return -1;
    }
    strcpy(copy, text);
    slash = strchr(copy, '/');
    if (slash == NULL) {
        return -1;
    }
    *slash = '\0';
    slash++;
    if (parse_ipv6_host(copy, &parsed) != 0) {
        return -1;
    }
    errno = 0;
    parsed_len = strtoul(slash, &end, 10);
    if (errno != 0 || end == slash || *end != '\0' || parsed_len > 128) {
        return -1;
    }
    *prefix_len = (uint8_t) parsed_len;
    base = in6_to_u128(&parsed) & prefix_mask_u128(*prefix_len);
    u128_to_in6(base, addr);
    return 0;
}

static const char *prefix_mode_name(enum prefix_mode mode)
{
    switch (mode) {
    case PREFIX_MODE_NETWORK:
        return "network";
    case PREFIX_MODE_HOST:
        return "host";
    case PREFIX_MODE_STRIDE:
        return "stride";
    default:
        return "unknown";
    }
}

static const char *op_mode_name(enum op_mode mode)
{
    switch (mode) {
    case OP_MODE_ADD:
        return "add";
    case OP_MODE_DELETE:
        return "delete";
    case OP_MODE_FLUSH:
        return "flush";
    default:
        return "unknown";
    }
}

static const char *table_mode_name(enum table_mode mode)
{
    switch (mode) {
    case TABLE_MODE_SHARED:
        return "shared";
    case TABLE_MODE_PER_THREAD:
        return "per-thread";
    default:
        return "unknown";
    }
}

static int parse_prefix_mode(const char *text, enum prefix_mode *mode)
{
    if (strcmp(text, "network") == 0) {
        *mode = PREFIX_MODE_NETWORK;
        return 0;
    }
    if (strcmp(text, "host") == 0) {
        *mode = PREFIX_MODE_HOST;
        return 0;
    }
    if (strcmp(text, "stride") == 0) {
        *mode = PREFIX_MODE_STRIDE;
        return 0;
    }
    return -1;
}

static int parse_op_mode(const char *text, enum op_mode *mode)
{
    if (strcmp(text, "add") == 0) {
        *mode = OP_MODE_ADD;
        return 0;
    }
    if (strcmp(text, "delete") == 0) {
        *mode = OP_MODE_DELETE;
        return 0;
    }
    if (strcmp(text, "flush") == 0) {
        *mode = OP_MODE_FLUSH;
        return 0;
    }
    return -1;
}

static int parse_table_mode(const char *text, enum table_mode *mode)
{
    if (strcmp(text, "shared") == 0) {
        *mode = TABLE_MODE_SHARED;
        return 0;
    }
    if (strcmp(text, "per-thread") == 0) {
        *mode = TABLE_MODE_PER_THREAD;
        return 0;
    }
    return -1;
}

static int parse_bool_switch(const char *text, bool *value)
{
    if (strcmp(text, "on") == 0 || strcmp(text, "true") == 0 || strcmp(text, "1") == 0) {
        *value = true;
        return 0;
    }
    if (strcmp(text, "off") == 0 || strcmp(text, "false") == 0 || strcmp(text, "0") == 0) {
        *value = false;
        return 0;
    }
    return -1;
}

static int parse_cpu_range(const char *token, struct cpu_list *list)
{
    const char *dash = strchr(token, '-');
    uint32_t start = 0;
    uint32_t end = 0;

    if (dash == NULL) {
        if (parse_u32(token, &start) != 0) {
            return -1;
        }
        return cpu_list_push(list, (int) start);
    }

    {
        char left[32];
        char right[32];
        size_t left_len = (size_t) (dash - token);
        size_t right_len = strlen(dash + 1);
        uint32_t cpu = 0;

        if (left_len == 0 || left_len >= sizeof(left) || right_len == 0 || right_len >= sizeof(right)) {
            return -1;
        }
        memcpy(left, token, left_len);
        left[left_len] = '\0';
        memcpy(right, dash + 1, right_len + 1);

        if (parse_u32(left, &start) != 0 || parse_u32(right, &end) != 0 || start > end) {
            return -1;
        }
        for (cpu = start; cpu <= end; cpu++) {
            if (cpu_list_push(list, (int) cpu) != 0) {
                return -1;
            }
        }
    }
    return 0;
}

static int parse_affinity(const char *text, struct cpu_list *list)
{
    char *copy = strdup(text);
    char *save = NULL;
    char *token = NULL;

    if (copy == NULL) {
        return -1;
    }
    for (token = strtok_r(copy, ",", &save); token != NULL; token = strtok_r(NULL, ",", &save)) {
        if (parse_cpu_range(token, list) != 0) {
            free(copy);
            return -1;
        }
    }
    free(copy);
    return list->count == 0 ? -1 : 0;
}

static const char *cpu_choice_for_thread(const struct config *cfg, unsigned int thread_id, int *cpu)
{
    if (cfg->affinity.count == 0) {
        *cpu = -1;
        return NULL;
    }
    *cpu = cfg->affinity.items[thread_id % cfg->affinity.count];
    return "set";
}

static int set_thread_affinity(int cpu)
{
    cpu_set_t set;

    if (cpu < 0 || cpu >= CPU_SETSIZE) {
        errno = EINVAL;
        return -1;
    }
    CPU_ZERO(&set);
    CPU_SET(cpu, &set);
    return pthread_setaffinity_np(pthread_self(), sizeof(set), &set);
}

static int open_netlink_socket(const struct config *cfg)
{
    int fd = -1;
    struct sockaddr_nl local;
    struct sockaddr_nl peer;
    int value = 0;

    fd = socket(AF_NETLINK, SOCK_RAW | SOCK_CLOEXEC, NETLINK_ROUTE);
    if (fd < 0) {
        return -1;
    }

    value = (int) cfg->sndbuf;
    setsockopt(fd, SOL_SOCKET, SO_SNDBUF, &value, sizeof(value));
    value = (int) cfg->rcvbuf;
    setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &value, sizeof(value));
    value = 1;
    setsockopt(fd, SOL_NETLINK, NETLINK_EXT_ACK, &value, sizeof(value));

    memset(&local, 0, sizeof(local));
    local.nl_family = AF_NETLINK;
    if (bind(fd, (struct sockaddr *) &local, sizeof(local)) < 0) {
        close(fd);
        return -1;
    }

    memset(&peer, 0, sizeof(peer));
    peer.nl_family = AF_NETLINK;
    if (connect(fd, (struct sockaddr *) &peer, sizeof(peer)) < 0) {
        close(fd);
        return -1;
    }

    return fd;
}

static int add_rtattr(struct nlmsghdr *nlh, size_t max_len, uint16_t type, const void *data, uint16_t len)
{
    size_t aligned = NLMSG_ALIGN(nlh->nlmsg_len);
    size_t attr_len = RTA_LENGTH(len);
    size_t new_len = aligned + RTA_ALIGN(attr_len);
    struct rtattr *rta = NULL;

    if (new_len > max_len) {
        errno = ENOSPC;
        return -1;
    }

    rta = (struct rtattr *) ((char *) nlh + aligned);
    rta->rta_type = type;
    rta->rta_len = attr_len;
    memcpy(RTA_DATA(rta), data, len);
    nlh->nlmsg_len = (uint32_t) new_len;
    return 0;
}

static bool is_flush_not_found_error(int error_code)
{
    return error_code == ESRCH || error_code == ENOENT;
}

static int build_route_message(char *buffer, size_t max_len, const struct config *cfg, uint32_t table,
                               const struct in6_addr *dst_addr, uint32_t seq)
{
    struct nlmsghdr *nlh = (struct nlmsghdr *) buffer;
    struct rtmsg *rtm = NULL;
    uint32_t oif = cfg->oif;

    if (max_len < NLMSG_SPACE(sizeof(*rtm))) {
        errno = ENOSPC;
        return -1;
    }

    memset(buffer, 0, max_len);
    nlh->nlmsg_len = NLMSG_LENGTH(sizeof(*rtm));
    nlh->nlmsg_type = cfg->op_mode == OP_MODE_ADD ? RTM_NEWROUTE : RTM_DELROUTE;
    nlh->nlmsg_flags = NLM_F_REQUEST;
    if (cfg->op_mode == OP_MODE_ADD) {
        nlh->nlmsg_flags |= NLM_F_CREATE | NLM_F_REPLACE;
    }
    if (cfg->ack) {
        nlh->nlmsg_flags |= NLM_F_ACK;
    }
    nlh->nlmsg_seq = seq;

    rtm = (struct rtmsg *) NLMSG_DATA(nlh);
    rtm->rtm_family = AF_INET6;
    rtm->rtm_dst_len = cfg->prefix_len;
    rtm->rtm_protocol = RTPROT_STATIC;
    rtm->rtm_scope = cfg->has_nexthop ? RT_SCOPE_UNIVERSE : (cfg->oif != 0 ? RT_SCOPE_LINK : RT_SCOPE_UNIVERSE);
    rtm->rtm_type = RTN_UNICAST;
    rtm->rtm_table = table <= UINT8_MAX ? (uint8_t) table : RT_TABLE_UNSPEC;

    if (cfg->prefix_len != 0 && add_rtattr(nlh, max_len, RTA_DST, dst_addr, (uint16_t) sizeof(*dst_addr)) != 0) {
        return -1;
    }
    if (cfg->has_nexthop && add_rtattr(nlh, max_len, RTA_GATEWAY, &cfg->nexthop, (uint16_t) sizeof(cfg->nexthop)) != 0) {
        return -1;
    }
    if (cfg->oif != 0 && add_rtattr(nlh, max_len, RTA_OIF, &oif, sizeof(oif)) != 0) {
        return -1;
    }
    if (table > UINT8_MAX && add_rtattr(nlh, max_len, RTA_TABLE, &table, sizeof(table)) != 0) {
        return -1;
    }

    return (int) nlh->nlmsg_len;
}

static int prefix_for_index(const struct config *cfg, uint64_t index, struct in6_addr *addr)
{
    unsigned __int128 base = in6_to_u128(&cfg->base_addr);
    unsigned __int128 step = 0;
    unsigned __int128 prod = 0;
    unsigned __int128 value = 0;

    switch (cfg->prefix_mode) {
    case PREFIX_MODE_NETWORK:
        if (cfg->prefix_len == 0) {
            if (index != 0) {
                errno = ERANGE;
                return -1;
            }
            value = base;
            u128_to_in6(value, addr);
            return 0;
        }
        step = (unsigned __int128) 1 << (128 - cfg->prefix_len);
        if (u128_mul_u64_checked(step, index, &prod) != 0) {
            return -1;
        }
        if (u128_add_checked(base, prod, &value) != 0) {
            return -1;
        }
        u128_to_in6(value, addr);
        return 0;
    case PREFIX_MODE_HOST:
        if (cfg->prefix_len != 128) {
            errno = EINVAL;
            return -1;
        }
        if (u128_add_checked(base, (unsigned __int128) index, &value) != 0) {
            return -1;
        }
        u128_to_in6(value, addr);
        return 0;
    case PREFIX_MODE_STRIDE:
        step = (unsigned __int128) (cfg->stride == 0 ? 1ULL : cfg->stride);
        if (u128_mul_u64_checked(step, index, &prod) != 0) {
            return -1;
        }
        if (u128_add_checked(base, prod, &value) != 0) {
            return -1;
        }
        value &= prefix_mask_u128(cfg->prefix_len);
        u128_to_in6(value, addr);
        return 0;
    default:
        errno = EINVAL;
        return -1;
    }
}

static void record_first_error(struct worker_stats *stats, int err, uint32_t seq)
{
    if (stats->first_errno == 0) {
        stats->first_errno = err;
        stats->first_seq = seq;
    }
}

static void record_latency_sample(struct worker_stats *stats, uint64_t latency_ns)
{
    stats->latency_samples++;
    stats->latency_total_ns += latency_ns;
    if (latency_ns < stats->latency_min_ns) {
        stats->latency_min_ns = latency_ns;
    }
    if (latency_ns > stats->latency_max_ns) {
        stats->latency_max_ns = latency_ns;
    }
}

static void record_latency_histogram(uint64_t *hist, uint64_t latency_ns)
{
    uint64_t bucket = latency_ns / LATENCY_HIST_BUCKET_NS;

    if (bucket > LATENCY_HIST_BUCKETS) {
        bucket = LATENCY_HIST_BUCKETS;
    }
    hist[bucket]++;
}

static int write_latency_histogram(const char *path, struct worker_ctx *workers, unsigned int worker_count)
{
    FILE *fp = NULL;
    uint64_t *merged = NULL;
    uint64_t total_samples = 0;
    unsigned int i = 0;

    fp = fopen(path, "w");
    if (fp == NULL) {
        return -1;
    }

    merged = calloc((size_t) LATENCY_HIST_BUCKETS + 1U, sizeof(*merged));
    if (merged == NULL) {
        fclose(fp);
        errno = ENOMEM;
        return -1;
    }

    for (i = 0; i < worker_count; i++) {
        uint32_t bucket = 0;

        total_samples += workers[i].stats.latency_samples;
        if (workers[i].latency_hist == NULL) {
            continue;
        }
        for (bucket = 0; bucket <= LATENCY_HIST_BUCKETS; bucket++) {
            merged[bucket] += workers[i].latency_hist[bucket];
        }
    }

    fprintf(fp, "bucket_index,start_ns,end_ns,count,probability,density_per_us\n");
    for (i = 0; i <= LATENCY_HIST_BUCKETS; i++) {
        uint64_t start_ns = (uint64_t) i * LATENCY_HIST_BUCKET_NS;
        uint64_t end_ns = i == LATENCY_HIST_BUCKETS ? UINT64_MAX : start_ns + LATENCY_HIST_BUCKET_NS - 1ULL;
        double probability = total_samples == 0 ? 0.0 : (double) merged[i] / (double) total_samples;
        double density_per_us = i == LATENCY_HIST_BUCKETS ? 0.0 : probability / ((double) LATENCY_HIST_BUCKET_NS / 1000.0);

        fprintf(fp, "%u,%" PRIu64 ",%" PRIu64 ",%" PRIu64 ",%.12f,%.12f\n", i, start_ns, end_ns, merged[i],
                probability, density_per_us);
    }

    free(merged);
    fclose(fp);
    return 0;
}

static void *ack_receiver_main(void *arg)
{
    struct worker_ctx *ctx = arg;
    struct mmsghdr msgs[ACK_RECVMMSG_VLEN];
    struct iovec iovecs[ACK_RECVMMSG_VLEN];
    char *buffers[ACK_RECVMMSG_VLEN];
    struct pollfd pfd;
    unsigned int i = 0;
    unsigned int idle_polls_after_send = 0;

    memset(msgs, 0, sizeof(msgs));
    memset(iovecs, 0, sizeof(iovecs));
    memset(buffers, 0, sizeof(buffers));

    for (i = 0; i < ACK_RECVMMSG_VLEN; i++) {
        buffers[i] = malloc((size_t) ctx->cfg->rcvbuf);
        if (buffers[i] == NULL) {
            ctx->stats.recv_errors++;
            record_first_error(&ctx->stats, ENOMEM, 0);
            while (i > 0) {
                i--;
                free(buffers[i]);
            }
            return NULL;
        }
        iovecs[i].iov_base = buffers[i];
        iovecs[i].iov_len = ctx->cfg->rcvbuf;
        msgs[i].msg_hdr.msg_iov = &iovecs[i];
        msgs[i].msg_hdr.msg_iovlen = 1;
    }

    memset(&pfd, 0, sizeof(pfd));
    pfd.fd = ctx->fd;
    pfd.events = POLLIN;

    while (1) {
        uint64_t expected = atomic_load_explicit(&ctx->ack_state.expected, memory_order_acquire);
        uint64_t seen = atomic_load_explicit(&ctx->ack_state.seen, memory_order_acquire);
        int sender_done = atomic_load_explicit(&ctx->ack_state.sender_done, memory_order_acquire);

        if (sender_done != 0 && seen >= expected) {
            break;
        }
        if (expected == seen && sender_done == 0) {
            struct timespec wait = {.tv_sec = 0, .tv_nsec = 1000000L};
            nanosleep(&wait, NULL);
            continue;
        }

        if (poll(&pfd, 1, 100) < 0) {
            if (errno == EINTR) {
                continue;
            }
            ctx->stats.recv_errors++;
            record_first_error(&ctx->stats, errno, 0);
            break;
        }
        if ((pfd.revents & POLLIN) == 0) {
            if (sender_done != 0 && expected > seen) {
                idle_polls_after_send++;
                if (idle_polls_after_send >= ACK_IDLE_POLLS_AFTER_SEND) {
                    uint64_t missing = expected - seen;
                    ctx->stats.ack_err += missing;
                    record_first_error(&ctx->stats, ETIMEDOUT, 0);
                    atomic_fetch_add_explicit(&ctx->ack_state.seen, missing, memory_order_acq_rel);
                    break;
                }
            }
            continue;
        }
        idle_polls_after_send = 0;

        {
            int received_packets = recvmmsg(ctx->fd, msgs, ACK_RECVMMSG_VLEN, MSG_DONTWAIT | MSG_WAITFORONE, NULL);
            int packet_index = 0;

            if (received_packets < 0) {
                if (errno == EINTR || errno == EAGAIN) {
                    continue;
                }
                ctx->stats.recv_errors++;
                record_first_error(&ctx->stats, errno, 0);
                break;
            }

            ctx->stats.recv_calls += (uint64_t) received_packets;
            for (packet_index = 0; packet_index < received_packets; packet_index++) {
                ssize_t packet_len = (ssize_t) msgs[packet_index].msg_len;
                struct nlmsghdr *nlh = (struct nlmsghdr *) buffers[packet_index];

                for (; NLMSG_OK(nlh, (unsigned int) packet_len); nlh = NLMSG_NEXT(nlh, packet_len)) {
                    if (nlh->nlmsg_type != NLMSG_ERROR) {
                        continue;
                    }

                    {
                        struct nlmsgerr *err = (struct nlmsgerr *) NLMSG_DATA(nlh);
                        uint32_t ack_seq = err->msg.nlmsg_seq;
                        uint64_t new_seen = atomic_fetch_add_explicit(&ctx->ack_state.seen, 1, memory_order_acq_rel) + 1;
                        (void) new_seen;

                        if (err->error == 0) {
                            ctx->stats.ack_ok++;
                            if (ctx->cfg->latency && ack_seq >= ctx->seq_base) {
                                uint64_t index = (uint64_t) (ack_seq - ctx->seq_base);
                                uint64_t t_send = 0;
                                uint64_t t_ack = 0;

                                if (index < ctx->stats.routes_target) {
                                    t_send = atomic_load_explicit(&ctx->send_ts[index], memory_order_acquire);
                                }
                                if (t_send != 0) {
                                    t_ack = monotonic_ns();
                                    record_latency_sample(&ctx->stats, t_ack - t_send);
                                    record_latency_histogram(ctx->latency_hist, t_ack - t_send);
                                } else {
                                    ctx->stats.latency_skipped++;
                                }
                            }
                        } else if (ctx->cfg->op_mode == OP_MODE_FLUSH && is_flush_not_found_error(-err->error)) {
                            ctx->stats.ack_ignored++;
                        } else {
                            ctx->stats.ack_err++;
                            record_first_error(&ctx->stats, -err->error, ack_seq);
                        }
                    }
                }
            }
        }
    }

    for (i = 0; i < ACK_RECVMMSG_VLEN; i++) {
        free(buffers[i]);
    }
    return NULL;
}

static void *worker_main(void *arg)
{
    struct worker_ctx *ctx = arg;
    const struct config *cfg = ctx->cfg;
    pthread_t ack_thread;
    bool ack_thread_started = false;
    char *txbuf = NULL;
    uint64_t cursor = ctx->begin;
    int cpu = -1;

    ctx->stats.routes_target = ctx->end - ctx->begin;
    ctx->stats.latency_min_ns = UINT64_MAX;
    ctx->fd = -1;
    ctx->send_ts = NULL;
    ctx->latency_hist = NULL;
    atomic_init(&ctx->ack_state.expected, 0);
    atomic_init(&ctx->ack_state.seen, 0);
    atomic_init(&ctx->ack_state.sender_done, 0);
    cpu_choice_for_thread(cfg, ctx->thread_id, &cpu);
    ctx->stats.assigned_cpu = cpu;
    if (cpu >= 0 && set_thread_affinity(cpu) != 0) {
        ctx->stats.send_errors++;
        record_first_error(&ctx->stats, errno, 0);
        return NULL;
    }

    txbuf = malloc((size_t) cfg->batch_size * MAX_ROUTE_MSG);
    if (txbuf == NULL) {
        ctx->stats.send_errors++;
        record_first_error(&ctx->stats, ENOMEM, 0);
        return NULL;
    }

    if (!cfg->dry_run) {
        if (cfg->latency) {
            ctx->send_ts = calloc((size_t) ctx->stats.routes_target, sizeof(*ctx->send_ts));
            if (ctx->send_ts == NULL) {
                ctx->stats.send_errors++;
                record_first_error(&ctx->stats, ENOMEM, 0);
                free(txbuf);
                return NULL;
            }
            ctx->latency_hist = calloc((size_t) LATENCY_HIST_BUCKETS + 1U, sizeof(*ctx->latency_hist));
            if (ctx->latency_hist == NULL) {
                ctx->stats.send_errors++;
                record_first_error(&ctx->stats, ENOMEM, 0);
                free(ctx->send_ts);
                free(txbuf);
                return NULL;
            }
        }
        ctx->fd = open_netlink_socket(cfg);
        if (ctx->fd < 0) {
            record_first_error(&ctx->stats, errno, 0);
            ctx->stats.send_errors++;
            free(ctx->send_ts);
            free(txbuf);
            return NULL;
        }
        if (cfg->ack && pthread_create(&ack_thread, NULL, ack_receiver_main, ctx) == 0) {
            ack_thread_started = true;
        } else if (cfg->ack) {
            ctx->stats.recv_errors++;
            record_first_error(&ctx->stats, errno == 0 ? EIO : errno, 0);
            close(ctx->fd);
            free(ctx->send_ts);
            free(txbuf);
            return NULL;
        }
    }

    while (cursor < ctx->end) {
        uint64_t remaining = ctx->end - cursor;
        unsigned int batch = remaining > cfg->batch_size ? cfg->batch_size : (unsigned int) remaining;
        size_t offset = 0;
        unsigned int i = 0;

        for (i = 0; i < batch; i++) {
            struct in6_addr dst_addr;
            int built = 0;

            if (prefix_for_index(cfg, cursor + i, &dst_addr) != 0) {
                ctx->stats.send_errors++;
                record_first_error(&ctx->stats, errno, ctx->seq);
                batch = i;
                break;
            }

            built = build_route_message(txbuf + offset, MAX_ROUTE_MSG, cfg, ctx->table, &dst_addr, ctx->seq++);
            if (built < 0) {
                ctx->stats.send_errors++;
                record_first_error(&ctx->stats, errno, ctx->seq - 1);
                batch = i;
                break;
            }
            offset += (size_t) built;
        }

        if (batch == 0) {
            break;
        }

        if (cfg->dry_run) {
            ctx->stats.routes_sent += batch;
            ctx->stats.batches_sent++;
            ctx->stats.bytes_sent += offset;
            cursor += batch;
            continue;
        }

        {
            if (cfg->latency) {
                uint32_t first_seq = ctx->seq - batch;
                uint64_t send_ns = monotonic_ns();
                unsigned int seq_index = 0;

                for (seq_index = 0; seq_index < batch; seq_index++) {
                    uint64_t ts_index = (uint64_t) ((first_seq + seq_index) - ctx->seq_base);
                    atomic_store_explicit(&ctx->send_ts[ts_index], send_ns, memory_order_release);
                }
            }
            ssize_t sent = send(ctx->fd, txbuf, offset, 0);
            if (sent < 0 || (size_t) sent != offset) {
                ctx->stats.send_errors++;
                record_first_error(&ctx->stats, sent < 0 ? errno : EIO, ctx->seq - batch);
                break;
            }
            ctx->stats.routes_sent += batch;
            ctx->stats.batches_sent++;
            ctx->stats.bytes_sent += (uint64_t) sent;
            if (cfg->ack) {
                atomic_fetch_add_explicit(&ctx->ack_state.expected, batch, memory_order_acq_rel);
            }
        }

        cursor += batch;
    }

    atomic_store_explicit(&ctx->ack_state.sender_done, 1, memory_order_release);
    if (ack_thread_started) {
        pthread_join(ack_thread, NULL);
    }
    if (ctx->fd >= 0) {
        close(ctx->fd);
    }
    free(ctx->send_ts);
    free(txbuf);
    return NULL;
}

static void print_ipv6_with_prefix(const struct in6_addr *addr, uint8_t prefix_len)
{
    char text[INET6_ADDRSTRLEN];

    if (inet_ntop(AF_INET6, addr, text, sizeof(text)) == NULL) {
        strcpy(text, "invalid");
    }
    printf("%s/%u", text, prefix_len);
}

static void usage(FILE *out, const char *prog)
{
    fprintf(out,
            "Usage: %s [options]\n"
            "  --mode MODE          add|delete|flush, default %s\n"
            "  --count N             Route count, default %" PRIu64 "\n"
            "  --threads N           Worker threads, default %u\n"
            "  --batch N             Messages per send syscall, default %u\n"
            "  --table ID            Routing table id, default %u\n"
            "  --table-mode MODE     shared|per-thread, default %s\n"
            "  --base-prefix CIDR    Base prefix, default %s\n"
            "  --prefix-mode MODE    network|host|stride, default %s\n"
            "  --stride N            Address stride for stride mode (as integer addend)\n"
            "  --nexthop IPv6        Gateway IPv6 address\n"
            "  --oif INDEX           Output ifindex\n"
            "  --ack on|off          Request per-route ACK and collect stats\n"
            "  --latency on|off      Track ACK latency statistics for add mode\n"
            "  --latency-hist-file PATH  Write latency histogram CSV for PDF plotting\n"
            "  --affinity LIST       CPU list like 0-3,8,10\n"
            "  --sndbuf BYTES        Socket send buffer, default %u\n"
            "  --rcvbuf BYTES        Socket receive buffer, default %u\n"
            "  --dry-run             Build batches without sending to kernel\n"
            "  -h, --help            Show help\n"
            "\n"
            "Examples:\n"
            "  %s --mode add --count 100000 --threads 8 --batch 128 --table 123 \\\n"
            "     --base-prefix 2001:db8::/64 --prefix-mode network --nexthop 2001:db8::1 --oif 2 --latency on \\\n"
            "     --latency-hist-file latency.csv\n"
            "  %s --mode delete --count 50000 --threads 4 --prefix-mode host --base-prefix 2001:db8::1/128 \\\n"
            "     --ack on --affinity 0-3 --nexthop fe80::1 --oif 3\n",
            prog, DEFAULT_OP, (uint64_t) DEFAULT_COUNT, DEFAULT_THREADS, DEFAULT_BATCH, DEFAULT_TABLE,
            DEFAULT_TABLE_MODE, DEFAULT_PREFIX, DEFAULT_MODE, DEFAULT_SOCK_BUF, DEFAULT_SOCK_BUF, prog, prog);
}

static int validate_config(const struct config *cfg)
{
    if (cfg->threads == 0) {
        fprintf(stderr, "threads must be greater than zero\n");
        return -1;
    }
    if (cfg->batch_size == 0 || cfg->batch_size > MAX_BATCH) {
        fprintf(stderr, "batch must be between 1 and %u\n", MAX_BATCH);
        return -1;
    }
    if (cfg->op_mode == OP_MODE_ADD && !cfg->dry_run && !cfg->has_nexthop && cfg->oif == 0) {
        fprintf(stderr, "add mode requires --nexthop or --oif\n");
        return -1;
    }
    if (cfg->prefix_mode == PREFIX_MODE_HOST && cfg->prefix_len != 128) {
        fprintf(stderr, "host prefix mode requires a /128 base-prefix\n");
        return -1;
    }
    if (cfg->latency && !cfg->ack) {
        fprintf(stderr, "latency tracking requires --ack on\n");
        return -1;
    }
    if (cfg->latency && cfg->op_mode != OP_MODE_ADD) {
        fprintf(stderr, "latency tracking currently supports only --mode add\n");
        return -1;
    }
    if (cfg->latency && cfg->dry_run) {
        fprintf(stderr, "latency tracking is unavailable with --dry-run\n");
        return -1;
    }
    if (cfg->latency_hist_file != NULL && !cfg->latency) {
        fprintf(stderr, "latency histogram export requires --latency on\n");
        return -1;
    }
    if (cfg->table_mode == TABLE_MODE_PER_THREAD && cfg->threads > UINT32_MAX - cfg->table) {
        fprintf(stderr, "table range overflows uint32 for per-thread mode\n");
        return -1;
    }
    return 0;
}

int main(int argc, char **argv)
{
    struct config cfg;
    struct worker_ctx *workers = NULL;
    pthread_t *threads = NULL;
    uint64_t started_ns = 0;
    uint64_t elapsed_ns = 0;
    uint64_t total_routes_sent = 0;
    uint64_t total_batches = 0;
    uint64_t total_bytes = 0;
    uint64_t total_send_errors = 0;
    uint64_t total_recv_errors = 0;
    uint64_t total_ack_ok = 0;
    uint64_t total_ack_err = 0;
    uint64_t total_ack_ignored = 0;
    uint64_t total_recv_calls = 0;
    int rc = 0;
    unsigned int i = 0;

    static const struct option long_options[] = {
        {"mode", required_argument, NULL, 'M'},
        {"count", required_argument, NULL, 'c'},
        {"threads", required_argument, NULL, 't'},
        {"batch", required_argument, NULL, 'b'},
        {"table", required_argument, NULL, 'T'},
        {"table-mode", required_argument, NULL, 'x'},
        {"base-prefix", required_argument, NULL, 'p'},
        {"prefix-mode", required_argument, NULL, 'm'},
        {"stride", required_argument, NULL, 's'},
        {"nexthop", required_argument, NULL, 'n'},
        {"oif", required_argument, NULL, 'o'},
        {"ack", required_argument, NULL, 'a'},
        {"latency", required_argument, NULL, 1002},
        {"latency-hist-file", required_argument, NULL, 1003},
        {"affinity", required_argument, NULL, 'A'},
        {"sndbuf", required_argument, NULL, 1000},
        {"rcvbuf", required_argument, NULL, 1001},
        {"dry-run", no_argument, NULL, 'd'},
        {"help", no_argument, NULL, 'h'},
        {0, 0, 0, 0},
    };

    memset(&cfg, 0, sizeof(cfg));
    cfg.count = DEFAULT_COUNT;
    cfg.threads = DEFAULT_THREADS;
    cfg.batch_size = DEFAULT_BATCH;
    cfg.table = DEFAULT_TABLE;
    cfg.table_mode = TABLE_MODE_SHARED;
    cfg.op_mode = OP_MODE_ADD;
    cfg.prefix_mode = PREFIX_MODE_NETWORK;
    cfg.stride = 1;
    cfg.sndbuf = DEFAULT_SOCK_BUF;
    cfg.rcvbuf = DEFAULT_SOCK_BUF;
    cfg.ack = false;
    cfg.latency = false;
    cfg.latency_hist_file = NULL;
    cfg.dry_run = false;
    if (parse_base_prefix(DEFAULT_PREFIX, &cfg.base_addr, &cfg.prefix_len) != 0) {
        fprintf(stderr, "failed to parse built-in default prefix\n");
        return 1;
    }

    while (1) {
        int option_index = 0;
        int opt = getopt_long(argc, argv, "M:c:t:b:T:x:p:m:s:n:o:a:A:dh", long_options, &option_index);

        if (opt == -1) {
            break;
        }

        switch (opt) {
        case 'M':
            if (parse_op_mode(optarg, &cfg.op_mode) != 0) {
                fprintf(stderr, "invalid --mode: %s\n", optarg);
                return 1;
            }
            break;
        case 'c':
            if (parse_u64(optarg, &cfg.count) != 0) {
                fprintf(stderr, "invalid --count: %s\n", optarg);
                return 1;
            }
            break;
        case 't': {
            uint32_t value = 0;
            if (parse_u32(optarg, &value) != 0) {
                fprintf(stderr, "invalid --threads: %s\n", optarg);
                return 1;
            }
            cfg.threads = value;
            break;
        }
        case 'b': {
            uint32_t value = 0;
            if (parse_u32(optarg, &value) != 0) {
                fprintf(stderr, "invalid --batch: %s\n", optarg);
                return 1;
            }
            cfg.batch_size = value;
            break;
        }
        case 'T':
            if (parse_u32(optarg, &cfg.table) != 0) {
                fprintf(stderr, "invalid --table: %s\n", optarg);
                return 1;
            }
            break;
        case 'x':
            if (parse_table_mode(optarg, &cfg.table_mode) != 0) {
                fprintf(stderr, "invalid --table-mode: %s\n", optarg);
                return 1;
            }
            break;
        case 'p':
            if (parse_base_prefix(optarg, &cfg.base_addr, &cfg.prefix_len) != 0) {
                fprintf(stderr, "invalid --base-prefix: %s\n", optarg);
                return 1;
            }
            break;
        case 'm':
            if (parse_prefix_mode(optarg, &cfg.prefix_mode) != 0) {
                fprintf(stderr, "invalid --prefix-mode: %s\n", optarg);
                return 1;
            }
            break;
        case 's':
            if (parse_u64(optarg, &cfg.stride) != 0) {
                fprintf(stderr, "invalid --stride: %s\n", optarg);
                return 1;
            }
            break;
        case 'n':
            if (parse_ipv6_host(optarg, &cfg.nexthop) != 0) {
                fprintf(stderr, "invalid --nexthop: %s\n", optarg);
                return 1;
            }
            cfg.has_nexthop = true;
            break;
        case 'o':
            if (parse_u32(optarg, &cfg.oif) != 0) {
                fprintf(stderr, "invalid --oif: %s\n", optarg);
                return 1;
            }
            break;
        case 'a':
            if (parse_bool_switch(optarg, &cfg.ack) != 0) {
                fprintf(stderr, "invalid --ack: %s\n", optarg);
                return 1;
            }
            break;
        case 1002:
            if (parse_bool_switch(optarg, &cfg.latency) != 0) {
                fprintf(stderr, "invalid --latency: %s\n", optarg);
                return 1;
            }
            break;
        case 1003:
            free(cfg.latency_hist_file);
            cfg.latency_hist_file = strdup(optarg);
            if (cfg.latency_hist_file == NULL) {
                fprintf(stderr, "allocation failure\n");
                return 1;
            }
            break;
        case 'A':
            cpu_list_free(&cfg.affinity);
            if (parse_affinity(optarg, &cfg.affinity) != 0) {
                fprintf(stderr, "invalid --affinity: %s\n", optarg);
                return 1;
            }
            break;
        case 1000: {
            uint32_t value = 0;
            if (parse_u32(optarg, &value) != 0) {
                fprintf(stderr, "invalid --sndbuf: %s\n", optarg);
                return 1;
            }
            cfg.sndbuf = value;
            break;
        }
        case 1001: {
            uint32_t value = 0;
            if (parse_u32(optarg, &value) != 0) {
                fprintf(stderr, "invalid --rcvbuf: %s\n", optarg);
                return 1;
            }
            cfg.rcvbuf = value;
            break;
        }
        case 'd':
            cfg.dry_run = true;
            break;
        case 'h':
            usage(stdout, argv[0]);
            cpu_list_free(&cfg.affinity);
            return 0;
        default:
            usage(stderr, argv[0]);
            cpu_list_free(&cfg.affinity);
            return 1;
        }
    }

    if (validate_config(&cfg) != 0) {
        cpu_list_free(&cfg.affinity);
        return 1;
    }

    workers = calloc(cfg.threads, sizeof(*workers));
    threads = calloc(cfg.threads, sizeof(*threads));
    if (workers == NULL || threads == NULL) {
        fprintf(stderr, "allocation failure\n");
        free(workers);
        free(threads);
        cpu_list_free(&cfg.affinity);
        return 1;
    }

    printf("netlink_injector_ipv6 configuration\n");
    printf("  mode:         %s\n", op_mode_name(cfg.op_mode));
    printf("  count:        %" PRIu64 "\n", cfg.count);
    printf("  threads:      %u\n", cfg.threads);
    printf("  batch:        %u\n", cfg.batch_size);
    printf("  table:        %" PRIu32 "\n", cfg.table);
    printf("  table mode:   %s\n", table_mode_name(cfg.table_mode));
    printf("  prefix mode:  %s\n", prefix_mode_name(cfg.prefix_mode));
    printf("  base prefix:  ");
    print_ipv6_with_prefix(&cfg.base_addr, cfg.prefix_len);
    printf("\n");
    printf("  nexthop:      ");
    if (cfg.has_nexthop) {
        print_ipv6_with_prefix(&cfg.nexthop, 128);
    } else {
        printf("(none)");
    }
    printf("\n");
    printf("  oif:          %" PRIu32 "\n", cfg.oif);
    printf("  ack:          %s\n", cfg.ack ? "on" : "off");
    printf("  latency:      %s\n", cfg.latency ? "on" : "off");
    if (cfg.latency_hist_file != NULL) {
        printf("  latency hist: %s\n", cfg.latency_hist_file);
    }
    printf("  dry-run:      %s\n", cfg.dry_run ? "yes" : "no");
    if (cfg.affinity.count > 0) {
        size_t idx = 0;
        printf("  affinity:     ");
        for (idx = 0; idx < cfg.affinity.count; idx++) {
            printf("%s%d", idx == 0 ? "" : ",", cfg.affinity.items[idx]);
        }
        printf("\n");
    }

    started_ns = monotonic_ns();
    for (i = 0; i < cfg.threads; i++) {
        workers[i].thread_id = i;
        workers[i].begin = (cfg.count * i) / cfg.threads;
        workers[i].end = (cfg.count * (i + 1)) / cfg.threads;
        workers[i].seq_base = 1 + (uint32_t) workers[i].begin;
        workers[i].seq = 1 + (uint32_t) workers[i].begin;
        workers[i].table = cfg.table_mode == TABLE_MODE_SHARED ? cfg.table : (cfg.table + i);
        workers[i].cfg = &cfg;

        if (pthread_create(&threads[i], NULL, worker_main, &workers[i]) != 0) {
            fprintf(stderr, "failed to create thread %u\n", i);
            cfg.threads = i;
            rc = 1;
            break;
        }
    }

    for (i = 0; i < cfg.threads; i++) {
        pthread_join(threads[i], NULL);
    }
    elapsed_ns = monotonic_ns() - started_ns;

    printf("\nsummary\n");
    for (i = 0; i < cfg.threads; i++) {
        const struct worker_stats *st = &workers[i].stats;
        total_routes_sent += st->routes_sent;
        total_batches += st->batches_sent;
        total_bytes += st->bytes_sent;
        total_send_errors += st->send_errors;
        total_recv_errors += st->recv_errors;
        total_ack_ok += st->ack_ok;
        total_ack_err += st->ack_err;
        total_ack_ignored += st->ack_ignored;
        total_recv_calls += st->recv_calls;

        printf("  thread %u: routes=%" PRIu64 ", batches=%" PRIu64 ", cpu=%d, table=%" PRIu32, i, st->routes_sent,
               st->batches_sent, st->assigned_cpu, workers[i].table);
        if (cfg.ack) {
            printf(", ack_ok=%" PRIu64 ", ack_err=%" PRIu64 ", ack_ignored=%" PRIu64, st->ack_ok, st->ack_err,
                   st->ack_ignored);
        }
        if (cfg.latency && st->latency_samples > 0) {
            printf(", latency_avg_ns=%" PRIu64 ", latency_min_ns=%" PRIu64 ", latency_max_ns=%" PRIu64,
                   st->latency_total_ns / st->latency_samples, st->latency_min_ns, st->latency_max_ns);
        }
        if (cfg.latency && st->latency_skipped > 0) {
            printf(", latency_skipped=%" PRIu64, st->latency_skipped);
        }
        if (st->first_errno != 0) {
            printf(", first_error=%s(seq=%" PRIu32 ")", strerror(st->first_errno), st->first_seq);
        }
        printf("\n");
    }

    printf("  elapsed_s:    %.6f\n", (double) elapsed_ns / 1000000000.0);
    printf("  routes_sent:  %" PRIu64 "\n", total_routes_sent);
    printf("  batches_sent: %" PRIu64 "\n", total_batches);
    printf("  bytes_sent:   %" PRIu64 "\n", total_bytes);
    printf("  send_errors:  %" PRIu64 "\n", total_send_errors);
    printf("  recv_errors:  %" PRIu64 "\n", total_recv_errors);
    printf("  recv_calls:   %" PRIu64 "\n", total_recv_calls);
    if (cfg.ack) {
        printf("  ack_ok:       %" PRIu64 "\n", total_ack_ok);
        printf("  ack_err:      %" PRIu64 "\n", total_ack_err);
        printf("  ack_ignored:  %" PRIu64 "\n", total_ack_ignored);
    }
    if (cfg.latency) {
        uint64_t total_latency_samples = 0;
        uint64_t total_latency_skipped = 0;
        uint64_t total_latency_ns = 0;
        uint64_t total_latency_min_ns = UINT64_MAX;
        uint64_t total_latency_max_ns = 0;

        for (i = 0; i < cfg.threads; i++) {
            const struct worker_stats *st = &workers[i].stats;
            total_latency_samples += st->latency_samples;
            total_latency_skipped += st->latency_skipped;
            total_latency_ns += st->latency_total_ns;
            if (st->latency_samples > 0 && st->latency_min_ns < total_latency_min_ns) {
                total_latency_min_ns = st->latency_min_ns;
            }
            if (st->latency_samples > 0 && st->latency_max_ns > total_latency_max_ns) {
                total_latency_max_ns = st->latency_max_ns;
            }
        }
        printf("  latency_samples: %" PRIu64 "\n", total_latency_samples);
        printf("  latency_skipped: %" PRIu64 "\n", total_latency_skipped);
        if (total_latency_samples > 0) {
            printf("  latency_avg_ns: %" PRIu64 "\n", total_latency_ns / total_latency_samples);
            printf("  latency_min_ns: %" PRIu64 "\n", total_latency_min_ns);
            printf("  latency_max_ns: %" PRIu64 "\n", total_latency_max_ns);
        }
    }
    if (cfg.latency_hist_file != NULL) {
        if (write_latency_histogram(cfg.latency_hist_file, workers, cfg.threads) != 0) {
            fprintf(stderr, "failed to write latency histogram: %s\n", strerror(errno));
            if (rc == 0) {
                rc = 1;
            }
        } else {
            printf("  latency_hist_file: %s\n", cfg.latency_hist_file);
        }
    }
    if (elapsed_ns > 0) {
        printf("  routes_per_s: %.2f\n", (double) total_routes_sent / ((double) elapsed_ns / 1000000000.0));
        printf("  batches_per_s: %.2f\n", (double) total_batches / ((double) elapsed_ns / 1000000000.0));
    }

    if (rc == 0 && (total_send_errors > 0 || total_recv_errors > 0 || total_ack_err > 0)) {
        rc = 2;
    }

    cpu_list_free(&cfg.affinity);
    for (i = 0; i < cfg.threads; i++) {
        free(workers[i].latency_hist);
    }
    free(cfg.latency_hist_file);
    free(workers);
    free(threads);
    return rc;
}
