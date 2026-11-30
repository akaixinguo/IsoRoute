#define _GNU_SOURCE
#include <arpa/inet.h>
#include <errno.h>
#include <getopt.h>
#include <inttypes.h>
#include <linux/bpf.h>
#include <pthread.h>
#include <sched.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/resource.h>
#include <sys/syscall.h>
#include <time.h>
#include <unistd.h>

#define DEFAULT_COUNT 1000ULL
#define DEFAULT_THREADS 1U
#define DEFAULT_BATCH 64U
#define DEFAULT_TABLE 0U
#define DEFAULT_TABLE_MODE "shared"
#define DEFAULT_PREFIX "10.0.0.0/24"
#define DEFAULT_MODE "network"
#define DEFAULT_OP "add"
#define DEFAULT_ACK "off"
#define MAX_BATCH 65535U
#define TRIE_SLACK 4096U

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

struct trie_key {
    uint32_t prefixlen;
    uint32_t addr;
};

struct trie_value {
    uint32_t ifindex;
    uint32_t nexthop;
    uint64_t pad;
};

struct config {
    uint64_t count;
    unsigned int threads;
    unsigned int batch_size;
    uint32_t table;
    enum table_mode table_mode;
    enum op_mode op_mode;
    enum prefix_mode prefix_mode;
    uint32_t base_addr;
    uint8_t prefix_len;
    uint32_t stride;
    bool has_nexthop;
    uint32_t nexthop;
    uint32_t oif;
    bool ack;
    bool dry_run;
    struct cpu_list affinity;
};

struct worker_stats {
    uint64_t routes_target;
    uint64_t routes_done;
    uint64_t batches_done;
    uint64_t bytes_processed;
    uint64_t update_errors;
    uint64_t lookup_errors;
    uint64_t ack_ok;
    uint64_t ack_err;
    uint64_t ack_ignored;
    int first_errno;
    uint32_t first_index;
    int assigned_cpu;
};

struct worker_ctx {
    unsigned int thread_id;
    uint64_t begin;
    uint64_t end;
    uint32_t table;
    int map_fd;
    const struct config *cfg;
    struct worker_stats stats;
};

static uint64_t monotonic_ns(void)
{
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (uint64_t) ts.tv_sec * 1000000000ULL + (uint64_t) ts.tv_nsec;
}

static long sys_bpf(int cmd, union bpf_attr *attr, unsigned int size)
{
    return syscall(__NR_bpf, cmd, attr, size);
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

static int parse_ipv4_host(const char *text, uint32_t *addr)
{
    struct in_addr in;

    if (inet_pton(AF_INET, text, &in) != 1) {
        return -1;
    }
    *addr = ntohl(in.s_addr);
    return 0;
}

static uint32_t prefix_mask(uint8_t prefix_len)
{
    if (prefix_len == 0) {
        return 0;
    }
    if (prefix_len >= 32) {
        return UINT32_MAX;
    }
    return UINT32_MAX << (32 - prefix_len);
}

static int parse_base_prefix(const char *text, uint32_t *addr, uint8_t *prefix_len)
{
    char copy[64];
    char *slash = NULL;
    unsigned long parsed_len;
    char *end = NULL;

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
    if (parse_ipv4_host(copy, addr) != 0) {
        return -1;
    }
    errno = 0;
    parsed_len = strtoul(slash, &end, 10);
    if (errno != 0 || end == slash || *end != '\0' || parsed_len > 32) {
        return -1;
    }
    *prefix_len = (uint8_t) parsed_len;
    *addr &= prefix_mask(*prefix_len);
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

static void record_first_error(struct worker_stats *stats, int err, uint32_t index)
{
    if (stats->first_errno == 0) {
        stats->first_errno = err;
        stats->first_index = index;
    }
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

static int set_memlock_rlimit(void)
{
    struct rlimit limit;

    limit.rlim_cur = RLIM_INFINITY;
    limit.rlim_max = RLIM_INFINITY;
    if (setrlimit(RLIMIT_MEMLOCK, &limit) == 0) {
        return 0;
    }
    return errno;
}

static int prefix_for_index(const struct config *cfg, uint64_t index, uint32_t *addr)
{
    uint64_t step = 0;
    uint64_t value = 0;

    switch (cfg->prefix_mode) {
    case PREFIX_MODE_NETWORK:
        step = cfg->prefix_len == 32 ? 1ULL : (1ULL << (32 - cfg->prefix_len));
        value = (uint64_t) cfg->base_addr + index * step;
        if (value > UINT32_MAX) {
            errno = ERANGE;
            return -1;
        }
        *addr = (uint32_t) value;
        return 0;
    case PREFIX_MODE_HOST:
        if (cfg->prefix_len != 32) {
            errno = EINVAL;
            return -1;
        }
        value = (uint64_t) cfg->base_addr + index;
        if (value > UINT32_MAX) {
            errno = ERANGE;
            return -1;
        }
        *addr = (uint32_t) value;
        return 0;
    case PREFIX_MODE_STRIDE:
        step = cfg->stride == 0 ? 1ULL : (uint64_t) cfg->stride;
        value = (uint64_t) cfg->base_addr + index * step;
        if (value > UINT32_MAX) {
            errno = ERANGE;
            return -1;
        }
        *addr = ((uint32_t) value) & prefix_mask(cfg->prefix_len);
        return 0;
    default:
        errno = EINVAL;
        return -1;
    }
}

static int make_key_value(const struct config *cfg, uint64_t index, struct trie_key *key, struct trie_value *value)
{
    uint32_t addr = 0;

    if (prefix_for_index(cfg, index, &addr) != 0) {
        return -1;
    }
    key->prefixlen = cfg->prefix_len;
    key->addr = htonl(addr);
    value->ifindex = cfg->oif;
    value->nexthop = htonl(cfg->nexthop);
    value->pad = 0;
    return 0;
}

static int bpf_map_create_lpm(uint32_t max_entries)
{
    union bpf_attr attr;

    memset(&attr, 0, sizeof(attr));
    attr.map_type = BPF_MAP_TYPE_LPM_TRIE;
    attr.key_size = sizeof(struct trie_key);
    attr.value_size = sizeof(struct trie_value);
    attr.max_entries = max_entries;
    attr.map_flags = BPF_F_NO_PREALLOC;
    return (int) sys_bpf(BPF_MAP_CREATE, &attr, sizeof(attr));
}

static int bpf_map_update(int fd, const struct trie_key *key, const struct trie_value *value)
{
    union bpf_attr attr;

    memset(&attr, 0, sizeof(attr));
    attr.map_fd = (uint32_t) fd;
    attr.key = (uint64_t) (uintptr_t) key;
    attr.value = (uint64_t) (uintptr_t) value;
    attr.flags = BPF_ANY;
    return (int) sys_bpf(BPF_MAP_UPDATE_ELEM, &attr, sizeof(attr));
}

static int bpf_map_delete(int fd, const struct trie_key *key)
{
    union bpf_attr attr;

    memset(&attr, 0, sizeof(attr));
    attr.map_fd = (uint32_t) fd;
    attr.key = (uint64_t) (uintptr_t) key;
    return (int) sys_bpf(BPF_MAP_DELETE_ELEM, &attr, sizeof(attr));
}

static int bpf_map_lookup(int fd, const struct trie_key *key, struct trie_value *value)
{
    union bpf_attr attr;

    memset(&attr, 0, sizeof(attr));
    attr.map_fd = (uint32_t) fd;
    attr.key = (uint64_t) (uintptr_t) key;
    attr.value = (uint64_t) (uintptr_t) value;
    return (int) sys_bpf(BPF_MAP_LOOKUP_ELEM, &attr, sizeof(attr));
}

static bool trie_value_equals(const struct trie_value *left, const struct trie_value *right)
{
    return left->ifindex == right->ifindex && left->nexthop == right->nexthop;
}

static int verify_operation(const struct worker_ctx *ctx, const struct trie_key *key, const struct trie_value *expected,
                            bool expect_present)
{
    struct trie_value actual;
    int ret = 0;

    memset(&actual, 0, sizeof(actual));
    ret = bpf_map_lookup(ctx->map_fd, key, &actual);
    if (expect_present) {
        if (ret == 0 && trie_value_equals(&actual, expected)) {
            return 0;
        }
        if (ret != 0) {
            return errno;
        }
        return EBADE;
    }
    if (ret != 0 && errno == ENOENT) {
        return 0;
    }
    if (ret == 0) {
        return EEXIST;
    }
    return errno;
}

static int prefill_worker(const struct worker_ctx *ctx)
{
    uint64_t index = 0;

    for (index = ctx->begin; index < ctx->end; index++) {
        struct trie_key key;
        struct trie_value value;

        if (make_key_value(ctx->cfg, index, &key, &value) != 0) {
            return errno;
        }
        if (bpf_map_update(ctx->map_fd, &key, &value) != 0) {
            return errno;
        }
    }
    return 0;
}

static int assigned_cpu_for_thread(const struct config *cfg, unsigned int thread_id)
{
    if (cfg->affinity.count == 0) {
        return -1;
    }
    return cfg->affinity.items[thread_id % cfg->affinity.count];
}

static void *worker_main(void *arg)
{
    struct worker_ctx *ctx = arg;
    const struct config *cfg = ctx->cfg;
    uint64_t cursor = ctx->begin;
    int cpu = assigned_cpu_for_thread(cfg, ctx->thread_id);

    ctx->stats.routes_target = ctx->end - ctx->begin;
    ctx->stats.assigned_cpu = cpu;
    if (cpu >= 0 && set_thread_affinity(cpu) != 0) {
        ctx->stats.update_errors++;
        record_first_error(&ctx->stats, errno, 0);
        return NULL;
    }

    while (cursor < ctx->end) {
        uint64_t remaining = ctx->end - cursor;
        unsigned int batch = remaining > cfg->batch_size ? cfg->batch_size : (unsigned int) remaining;
        unsigned int i = 0;

        for (i = 0; i < batch; i++) {
            uint64_t index = cursor + i;
            struct trie_key key;
            struct trie_value value;
            int op_ret = 0;

            if (make_key_value(cfg, index, &key, &value) != 0) {
                ctx->stats.update_errors++;
                record_first_error(&ctx->stats, errno, (uint32_t) index);
                batch = i;
                break;
            }

            if (!cfg->dry_run) {
                if (cfg->op_mode == OP_MODE_ADD) {
                    op_ret = bpf_map_update(ctx->map_fd, &key, &value);
                } else {
                    op_ret = bpf_map_delete(ctx->map_fd, &key);
                }
                if (op_ret != 0) {
                    ctx->stats.update_errors++;
                    record_first_error(&ctx->stats, errno, (uint32_t) index);
                    batch = i;
                    break;
                }
                if (cfg->ack) {
                    int verify_err = verify_operation(ctx, &key, &value, cfg->op_mode == OP_MODE_ADD);
                    if (verify_err == 0) {
                        ctx->stats.ack_ok++;
                    } else {
                        ctx->stats.ack_err++;
                        ctx->stats.lookup_errors++;
                        record_first_error(&ctx->stats, verify_err, (uint32_t) index);
                    }
                }
            } else if (cfg->ack) {
                ctx->stats.ack_ignored++;
            }

            ctx->stats.routes_done++;
            ctx->stats.bytes_processed += sizeof(key) + sizeof(value);
        }

        if (batch == 0) {
            break;
        }

        ctx->stats.batches_done++;
        cursor += batch;
    }

    return NULL;
}

static void print_ipv4_with_prefix(uint32_t addr, uint8_t prefix_len)
{
    struct in_addr in;
    char text[INET_ADDRSTRLEN];

    in.s_addr = htonl(addr);
    if (inet_ntop(AF_INET, &in, text, sizeof(text)) == NULL) {
        strcpy(text, "invalid");
    }
    printf("%s/%u", text, prefix_len);
}

static void usage(FILE *out, const char *prog)
{
    fprintf(out,
            "Usage: %s [options]\n"
            "  --mode MODE           add|delete|flush, default %s\n"
            "  --count N             Route count, default %" PRIu64 "\n"
            "  --threads N           Worker threads, default %u\n"
            "  --batch N             Operations per batch counter, default %u\n"
            "  --table ID            Logical trie id base, default %u\n"
            "  --table-mode MODE     shared|per-thread, default %s\n"
            "  --base-prefix CIDR    Base prefix, default %s\n"
            "  --prefix-mode MODE    network|host|stride, default %s\n"
            "  --stride N            Address stride for stride mode\n"
            "  --nexthop IPv4        Nexthop stored in trie value\n"
            "  --oif INDEX           Ifindex stored in trie value\n"
            "  --ack on|off          Verify each operation by lookup, default %s\n"
            "  --affinity LIST       CPU list like 0-3,8,10\n"
            "  --dry-run             Build keys and values without BPF syscalls\n"
            "  -h, --help            Show help\n"
            "\n"
            "Examples:\n"
            "  %s --mode add --count 100000 --threads 8 --batch 1 --table 60000 \\\n"
            "     --table-mode per-thread --base-prefix 10.0.0.0/32 --prefix-mode host --oif 2 --ack off\n"
            "  %s --mode delete --count 50000 --threads 4 --table 70000 --table-mode shared \\\n"
            "     --base-prefix 10.10.0.0/32 --prefix-mode host --nexthop 172.16.0.1 --oif 3 --ack on\n",
            prog, DEFAULT_OP, (uint64_t) DEFAULT_COUNT, DEFAULT_THREADS, DEFAULT_BATCH, DEFAULT_TABLE,
            DEFAULT_TABLE_MODE, DEFAULT_PREFIX, DEFAULT_MODE, DEFAULT_ACK, prog, prog);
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
    if (cfg->prefix_mode == PREFIX_MODE_HOST && cfg->prefix_len != 32) {
        fprintf(stderr, "host prefix mode requires a /32 base-prefix\n");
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
    int *owned_map_fds = NULL;
    size_t owned_map_count = 0;
    uint64_t started_ns = 0;
    uint64_t elapsed_ns = 0;
    uint64_t total_routes_done = 0;
    uint64_t total_batches = 0;
    uint64_t total_bytes_processed = 0;
    uint64_t total_update_errors = 0;
    uint64_t total_lookup_errors = 0;
    uint64_t total_ack_ok = 0;
    uint64_t total_ack_err = 0;
    uint64_t total_ack_ignored = 0;
    int rc = 0;
    unsigned int i = 0;
    int memlock_err = 0;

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
        {"affinity", required_argument, NULL, 'A'},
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
    cfg.ack = false;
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
            if (parse_u32(optarg, &cfg.stride) != 0) {
                fprintf(stderr, "invalid --stride: %s\n", optarg);
                return 1;
            }
            break;
        case 'n':
            if (parse_ipv4_host(optarg, &cfg.nexthop) != 0) {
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
        case 'A':
            cpu_list_free(&cfg.affinity);
            if (parse_affinity(optarg, &cfg.affinity) != 0) {
                fprintf(stderr, "invalid --affinity: %s\n", optarg);
                return 1;
            }
            break;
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

    for (i = 0; i < cfg.threads; i++) {
        workers[i].thread_id = i;
        workers[i].begin = (cfg.count * i) / cfg.threads;
        workers[i].end = (cfg.count * (i + 1)) / cfg.threads;
        workers[i].table = cfg.table_mode == TABLE_MODE_SHARED ? cfg.table : (cfg.table + i);
        workers[i].cfg = &cfg;
        workers[i].map_fd = -1;
    }

    if (!cfg.dry_run) {
        memlock_err = set_memlock_rlimit();
        owned_map_count = cfg.table_mode == TABLE_MODE_SHARED ? 1 : cfg.threads;
        owned_map_fds = calloc(owned_map_count, sizeof(*owned_map_fds));
        if (owned_map_fds == NULL) {
            fprintf(stderr, "map fd allocation failure\n");
            rc = 1;
            goto cleanup;
        }
        for (i = 0; i < owned_map_count; i++) {
            owned_map_fds[i] = -1;
        }
        if (cfg.table_mode == TABLE_MODE_SHARED) {
            uint32_t max_entries = (uint32_t) (cfg.count > UINT32_MAX - TRIE_SLACK ? UINT32_MAX : cfg.count + TRIE_SLACK);
            int map_fd = bpf_map_create_lpm(max_entries);
            if (map_fd < 0) {
                fprintf(stderr, "bpf_map_create_lpm failed: %s", strerror(errno));
                if (memlock_err != 0) {
                    fprintf(stderr, " (setrlimit memlock also failed: %s)", strerror(memlock_err));
                }
                fprintf(stderr, "\n");
                rc = 1;
                goto cleanup;
            }
            owned_map_fds[0] = map_fd;
            for (i = 0; i < cfg.threads; i++) {
                workers[i].map_fd = map_fd;
            }
        } else {
            for (i = 0; i < cfg.threads; i++) {
                uint64_t routes_target = workers[i].end - workers[i].begin;
                uint32_t max_entries = (uint32_t) (routes_target > UINT32_MAX - TRIE_SLACK ? UINT32_MAX
                                                                                           : routes_target + TRIE_SLACK);
                int map_fd = bpf_map_create_lpm(max_entries);
                if (map_fd < 0) {
                    fprintf(stderr, "bpf_map_create_lpm(thread %u) failed: %s", i, strerror(errno));
                    if (memlock_err != 0) {
                        fprintf(stderr, " (setrlimit memlock also failed: %s)", strerror(memlock_err));
                    }
                    fprintf(stderr, "\n");
                    rc = 1;
                    goto cleanup;
                }
                owned_map_fds[i] = map_fd;
                workers[i].map_fd = map_fd;
            }
        }
    }

    if (!cfg.dry_run && cfg.op_mode != OP_MODE_ADD) {
        for (i = 0; i < cfg.threads; i++) {
            int prefill_err = prefill_worker(&workers[i]);
            if (prefill_err != 0) {
                fprintf(stderr, "prefill failed for thread %u: %s\n", i, strerror(prefill_err));
                rc = 1;
                goto cleanup;
            }
        }
    }

    printf("ebpf_trie_injector configuration\n");
    printf("  mode:         %s\n", op_mode_name(cfg.op_mode));
    printf("  count:        %" PRIu64 "\n", cfg.count);
    printf("  threads:      %u\n", cfg.threads);
    printf("  batch:        %u\n", cfg.batch_size);
    printf("  table:        %" PRIu32 "\n", cfg.table);
    printf("  table mode:   %s\n", table_mode_name(cfg.table_mode));
    printf("  prefix mode:  %s\n", prefix_mode_name(cfg.prefix_mode));
    printf("  base prefix:  ");
    print_ipv4_with_prefix(cfg.base_addr, cfg.prefix_len);
    printf("\n");
    printf("  nexthop:      ");
    if (cfg.has_nexthop) {
        print_ipv4_with_prefix(cfg.nexthop, 32);
    } else {
        printf("(none)");
    }
    printf("\n");
    printf("  oif:          %" PRIu32 "\n", cfg.oif);
    printf("  ack:          %s\n", cfg.ack ? "on" : "off");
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

        total_routes_done += st->routes_done;
        total_batches += st->batches_done;
        total_bytes_processed += st->bytes_processed;
        total_update_errors += st->update_errors;
        total_lookup_errors += st->lookup_errors;
        total_ack_ok += st->ack_ok;
        total_ack_err += st->ack_err;
        total_ack_ignored += st->ack_ignored;

        printf("  thread %u: routes=%" PRIu64 ", batches=%" PRIu64 ", cpu=%d, table=%" PRIu32, i, st->routes_done,
               st->batches_done, st->assigned_cpu, workers[i].table);
        if (cfg.ack) {
            printf(", ack_ok=%" PRIu64 ", ack_err=%" PRIu64 ", ack_ignored=%" PRIu64, st->ack_ok, st->ack_err,
                   st->ack_ignored);
        }
        if (st->first_errno != 0) {
            printf(", first_error=%s(index=%" PRIu32 ")", strerror(st->first_errno), st->first_index);
        }
        printf("\n");
    }

    printf("  elapsed_s:    %.6f\n", (double) elapsed_ns / 1000000000.0);
    printf("  routes_done:  %" PRIu64 "\n", total_routes_done);
    printf("  batches_done: %" PRIu64 "\n", total_batches);
    printf("  bytes_processed: %" PRIu64 "\n", total_bytes_processed);
    printf("  update_errors: %" PRIu64 "\n", total_update_errors);
    printf("  lookup_errors: %" PRIu64 "\n", total_lookup_errors);
    if (cfg.ack) {
        printf("  ack_ok:       %" PRIu64 "\n", total_ack_ok);
        printf("  ack_err:      %" PRIu64 "\n", total_ack_err);
        printf("  ack_ignored:  %" PRIu64 "\n", total_ack_ignored);
    }
    if (elapsed_ns > 0) {
        printf("  routes_per_s: %.2f\n", (double) total_routes_done / ((double) elapsed_ns / 1000000000.0));
        printf("  batches_per_s: %.2f\n", (double) total_batches / ((double) elapsed_ns / 1000000000.0));
    }

    if (rc == 0 && (total_update_errors > 0 || total_lookup_errors > 0 || total_ack_err > 0)) {
        rc = 2;
    }

cleanup:
    if (owned_map_fds != NULL) {
        size_t idx = 0;
        for (idx = 0; idx < owned_map_count; idx++) {
            if (owned_map_fds[idx] >= 0) {
                close(owned_map_fds[idx]);
            }
        }
    }
    free(owned_map_fds);
    cpu_list_free(&cfg.affinity);
    free(workers);
    free(threads);
    return rc;
}
