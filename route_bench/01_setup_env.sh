#!/bin/bash
# 01_setup_env.sh - 高规模环境准备
set -euo pipefail

WORK_DIR="${1:-/tmp/route_bench}"
MAX_CONTAINERS="${2:-100}"
mkdir -p "$WORK_DIR/data"

echo "============================================================"
echo " Route Benchmark Environment Setup"
echo " Work dir:       $WORK_DIR"
echo " Max containers: $MAX_CONTAINERS"
echo "============================================================"

# ---------- 系统参数调优 ----------
echo "[1/5] Tuning system parameters..."
# 增大 ARP/neighbor 表
sysctl -w net.ipv4.neigh.default.gc_thresh1=8192  2>/dev/null || true
sysctl -w net.ipv4.neigh.default.gc_thresh2=32768 2>/dev/null || true
sysctl -w net.ipv4.neigh.default.gc_thresh3=65536 2>/dev/null || true
# 增大 netlink buffer
sysctl -w net.core.rmem_max=16777216  2>/dev/null || true
sysctl -w net.core.wmem_max=16777216  2>/dev/null || true
# 增大 BPF map 限制
ulimit -l unlimited 2>/dev/null || true
sysctl -w kernel.unprivileged_bpf_disabled=0 2>/dev/null || true

# ---------- 依赖检查 ----------
echo "[2/5] Checking dependencies..."
MISSING=()
for cmd in ip gcc bpftrace perf python3 awk; do
    command -v "$cmd" &>/dev/null || MISSING+=("$cmd")
done
if [ ${#MISSING[@]} -gt 0 ]; then
    echo "  WARNING: missing: ${MISSING[*]}"
    echo "  apt-get install -y iproute2 build-essential bpftrace linux-tools-common python3 python3-pip"
    echo "  pip3 install pandas matplotlib numpy"
fi

# ---------- 编译C工具 ----------
echo "[3/5] Compiling benchmark binary..."
cat > "$WORK_DIR/route_bench.c" << 'CEOF'
/*
 * route_bench.c - 高性能路由安装基准测试
 *
 * 用法:
 *   ./route_bench netlink  <num_routes> <output.csv> [batch_size]
 *   ./route_bench ebpf     <num_routes> <output.csv>
 *   ./route_bench netlink_batch <num_routes> <output.csv> <batch_size>
 */
#define _GNU_SOURCE
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>
#include <fcntl.h>
#include <errno.h>
#include <sys/socket.h>
#include <sys/syscall.h>
#include <linux/netlink.h>
#include <linux/rtnetlink.h>
#include <linux/bpf.h>
#include <arpa/inet.h>

/* ---------------------------------------------------------------- */
/* helpers                                                           */
/* ---------------------------------------------------------------- */
static inline long sys_bpf(int cmd, union bpf_attr *a, unsigned sz)
{ return syscall(__NR_bpf, cmd, a, sz); }

static inline __u64 now_ns(void)
{
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC_RAW, &ts);
    return (__u64)ts.tv_sec * 1000000000ULL + ts.tv_nsec;
}

/* ---------------------------------------------------------------- */
/* Netlink: single route add                                         */
/* ---------------------------------------------------------------- */
static int nl_add_route(int fd, __u32 dst_be, int plen, __u32 gw_be,
                        __u32 oif, int seq)
{
    struct {
        struct nlmsghdr  n;
        struct rtmsg     r;
        char             buf[256];
    } req;
    memset(&req, 0, sizeof(req));

    req.n.nlmsg_len   = NLMSG_LENGTH(sizeof(struct rtmsg));
    req.n.nlmsg_type  = RTM_NEWROUTE;
    req.n.nlmsg_flags = NLM_F_REQUEST | NLM_F_CREATE | NLM_F_REPLACE | NLM_F_ACK;
    req.n.nlmsg_seq   = seq;

    req.r.rtm_family   = AF_INET;
    req.r.rtm_dst_len  = plen;
    req.r.rtm_table    = RT_TABLE_MAIN;
    req.r.rtm_protocol = RTPROT_STATIC;
    req.r.rtm_scope    = RT_SCOPE_UNIVERSE;
    req.r.rtm_type     = RTN_UNICAST;

    struct rtattr *rta;

    /* RTA_DST */
    rta = (struct rtattr *)((char*)&req + NLMSG_ALIGN(req.n.nlmsg_len));
    rta->rta_type = RTA_DST;
    rta->rta_len  = RTA_LENGTH(4);
    memcpy(RTA_DATA(rta), &dst_be, 4);
    req.n.nlmsg_len = NLMSG_ALIGN(req.n.nlmsg_len) + RTA_ALIGN(rta->rta_len);

    /* RTA_GATEWAY */
    rta = (struct rtattr *)((char*)&req + NLMSG_ALIGN(req.n.nlmsg_len));
    rta->rta_type = RTA_GATEWAY;
    rta->rta_len  = RTA_LENGTH(4);
    memcpy(RTA_DATA(rta), &gw_be, 4);
    req.n.nlmsg_len = NLMSG_ALIGN(req.n.nlmsg_len) + RTA_ALIGN(rta->rta_len);

    /* RTA_OIF */
    rta = (struct rtattr *)((char*)&req + NLMSG_ALIGN(req.n.nlmsg_len));
    rta->rta_type = RTA_OIF;
    rta->rta_len  = RTA_LENGTH(4);
    memcpy(RTA_DATA(rta), &oif, 4);
    req.n.nlmsg_len = NLMSG_ALIGN(req.n.nlmsg_len) + RTA_ALIGN(rta->rta_len);

    struct sockaddr_nl sa = { .nl_family = AF_NETLINK };
    return sendto(fd, &req, req.n.nlmsg_len, 0,
                  (struct sockaddr*)&sa, sizeof(sa));
}

static void nl_drain(int fd)
{
    char buf[65536];
    while (recv(fd, buf, sizeof(buf), MSG_DONTWAIT) > 0);
}

/* ---------------------------------------------------------------- */
/* eBPF LPM Trie                                                     */
/* ---------------------------------------------------------------- */
struct lpm_key { __u32 prefixlen; __u32 data; };
struct lpm_val { __u32 nexthop; __u32 ifindex; __u64 pad; };

static int bpf_map_create_lpm(int max_entries)
{
    union bpf_attr a;
    memset(&a, 0, sizeof(a));
    a.map_type    = 11; /* BPF_MAP_TYPE_LPM_TRIE */
    a.key_size    = sizeof(struct lpm_key);
    a.value_size  = sizeof(struct lpm_val);
    a.max_entries = max_entries;
    a.map_flags   = 1; /* BPF_F_NO_PREALLOC */
    return sys_bpf(BPF_MAP_CREATE, &a, sizeof(a));
}

static int bpf_map_update(int fd, struct lpm_key *k, struct lpm_val *v)
{
    union bpf_attr a;
    memset(&a, 0, sizeof(a));
    a.map_fd = fd;
    a.key    = (__u64)(unsigned long)k;
    a.value  = (__u64)(unsigned long)v;
    a.flags  = 0;
    return sys_bpf(BPF_MAP_UPDATE_ELEM, &a, sizeof(a));
}

/* ---------------------------------------------------------------- */
/* 生成唯一路由前缀: 10.{a}.{b}.0/24                                  */
/* 支持最多 65536 条 /24 路由                                         */
/* 对于更大规模, 使用 /32: 10.{a}.{b}.{c}                             */
/* ---------------------------------------------------------------- */
static __u32 make_prefix(int index, int *plen)
{
    if (index < 65536) {
        *plen = 24;
        return htonl(0x0A000000 | ((index & 0xFFFF) << 8));
    } else {
        /* 超过64K条, 用 /32 */
        *plen = 32;
        int shifted = index - 65536;
        return htonl(0x0B000000 | (shifted & 0x00FFFFFF));
    }
}

/* 用于eBPF避免地址冲突 */
static __u32 make_prefix_ebpf(int index, int *plen)
{
    if (index < 65536) {
        *plen = 24;
        return htonl(0x14000000 | ((index & 0xFFFF) << 8)); /* 20.x.x.0/24 */
    } else {
        *plen = 32;
        int shifted = index - 65536;
        return htonl(0x15000000 | (shifted & 0x00FFFFFF));
    }
}

/* ---------------------------------------------------------------- */
/* main                                                              */
/* ---------------------------------------------------------------- */
int main(int argc, char **argv)
{
    if (argc < 4) {
        fprintf(stderr,
            "Usage:\n"
            "  %s netlink <num_routes> <output.csv>\n"
            "  %s ebpf   <num_routes> <output.csv>\n",
            argv[0], argv[0]);
        return 1;
    }

    const char *mode = argv[1];
    int N            = atoi(argv[2]);
    const char *csv  = argv[3];

    if (N <= 0 || N > 500000) {
        fprintf(stderr, "num_routes must be 1..500000\n");
        return 1;
    }

    FILE *fp = fopen(csv, "w");
    if (!fp) { perror("fopen"); return 1; }
    fprintf(fp, "index,mode,latency_ns\n");

    __u32 gw  = htonl(0xC0A80101); /* 192.168.1.1 */
    __u32 oif = 1;                 /* lo or first interface */

    __u64 total_start = now_ns();

    if (strcmp(mode, "netlink") == 0) {
        int fd = socket(AF_NETLINK, SOCK_RAW | SOCK_CLOEXEC, NETLINK_ROUTE);
        if (fd < 0) { perror("socket"); return 1; }
        struct sockaddr_nl sa = { .nl_family = AF_NETLINK };
        bind(fd, (struct sockaddr*)&sa, sizeof(sa));
        fcntl(fd, F_SETFL, fcntl(fd, F_GETFL, 0) | O_NONBLOCK);

        /* 增大socket缓冲区 */
        int bufsz = 16 * 1024 * 1024;
        setsockopt(fd, SOL_SOCKET, SO_SNDBUF, &bufsz, sizeof(bufsz));
        setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &bufsz, sizeof(bufsz));

        for (int i = 0; i < N; i++) {
            int plen;
            __u32 dst = make_prefix(i, &plen);
            __u64 t0 = now_ns();
            nl_add_route(fd, dst, plen, gw, oif, i);
            __u64 t1 = now_ns();
            fprintf(fp, "%d,netlink,%llu\n", i, (unsigned long long)(t1 - t0));

            /* 每200条drain一次, 防止buffer满 */
            if ((i & 0xFF) == 0) nl_drain(fd);
        }
        nl_drain(fd);
        close(fd);

    } else if (strcmp(mode, "ebpf") == 0) {
        int map_fd = bpf_map_create_lpm(N + 4096);
        if (map_fd < 0) {
            perror("bpf_map_create");
            fprintf(stderr, "Need CAP_BPF/root. errno=%d\n", errno);
            fclose(fp);
            return 1;
        }

        for (int i = 0; i < N; i++) {
            int plen;
            __u32 dst = make_prefix_ebpf(i, &plen);
            struct lpm_key k = { .prefixlen = plen, .data = dst };
            struct lpm_val v = { .nexthop = gw, .ifindex = 1 };

            __u64 t0 = now_ns();
            bpf_map_update(map_fd, &k, &v);
            __u64 t1 = now_ns();
            fprintf(fp, "%d,ebpf,%llu\n", i, (unsigned long long)(t1 - t0));
        }
        close(map_fd);

    } else {
        fprintf(stderr, "Unknown mode: %s\n", mode);
        fclose(fp);
        return 1;
    }

    __u64 total_end = now_ns();
    fclose(fp);

    double total_ms = (total_end - total_start) / 1e6;
    double rate = N / (total_ms / 1000.0);
    printf("mode=%s routes=%d total=%.1fms rate=%.0f routes/sec output=%s\n",
           mode, N, total_ms, rate, csv);
    return 0;
}
CEOF

gcc -O2 -Wall -o "$WORK_DIR/route_bench" "$WORK_DIR/route_bench.c" -lrt
echo "  Binary: $WORK_DIR/route_bench"

# ---------- 创建netns ----------
echo "[4/5] Creating $MAX_CONTAINERS namespaces..."
for i in $(seq 1 "$MAX_CONTAINERS"); do
    ns="rb_ns${i}"
    ip netns del "$ns" 2>/dev/null || true
    ip netns add "$ns"

    veth_h="vrb_h${i}"
    veth_c="vrb_c${i}"
    ip link del "$veth_h" 2>/dev/null || true
    ip link add "$veth_h" type veth peer name "$veth_c"
    ip link set "$veth_c" netns "$ns"

    # 用 /24 子网避免地址冲突
    a=$(( (i - 1) / 250 + 172 ))
    b=$(( (i - 1) % 250 + 1 ))
    ip addr add "${a}.${b}.0.1/24" dev "$veth_h" 2>/dev/null || true
    ip link set "$veth_h" up

    ip netns exec "$ns" ip addr add "${a}.${b}.0.2/24" dev "$veth_c"
    ip netns exec "$ns" ip link set "$veth_c" up
    ip netns exec "$ns" ip link set lo up

    # 每20个打印进度
    if (( i % 20 == 0 )); then echo "  created $i / $MAX_CONTAINERS"; fi
done

# ---------- 保存配置 ----------
echo "[5/5] Saving config..."
cat > "$WORK_DIR/config.env" << EOF
WORK_DIR=$WORK_DIR
MAX_CONTAINERS=$MAX_CONTAINERS
DATA_DIR=$WORK_DIR/data
BENCH_BIN=$WORK_DIR/route_bench
EOF

echo ""
echo "============================================================"
echo " Setup complete.  source $WORK_DIR/config.env"
echo "============================================================"