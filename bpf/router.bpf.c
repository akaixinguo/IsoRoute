// router.bpf.c - map-in-map eBPF router with netns cookie + bpf_redirect_neigh

#include "vmlinux.h"

#include <bpf/bpf_helpers.h>
#include <bpf/bpf_core_read.h>
#include <bpf/bpf_endian.h>
#define DEBUG
// ===================== 1. 补充缺失的宏定义 =====================
// vmlinux.h 不包含 #define 宏，必须手动补充
#ifndef ETH_P_IP
#define ETH_P_IP 0x0800
#endif

#ifndef TC_ACT_OK
#define TC_ACT_OK       0
#define TC_ACT_SHOT     2
#define TC_ACT_REDIRECT 7
#endif

#ifndef AF_INET
#define AF_INET 2
#endif

// ===================== 2. 声明 kfunc =====================
// bpf_cast_to_kern_ctx 是 kfunc，需要显式声明才能使用
extern void *bpf_cast_to_kern_ctx(void *obj) __ksym;

// ===================== Debug 宏定义 =====================
#ifdef DEBUG
#define bpf_debug(fmt, ...)                                    \
    ({                                                         \
        char ____fmt[] = fmt;                                  \
        bpf_trace_printk(____fmt, sizeof(____fmt), ##__VA_ARGS__); \
    })
#else
#define bpf_debug(fmt, ...)
#endif

// ===================== 数据结构定义 =====================

typedef __u32 rid_t;

struct router_fib_key {
    __u32 prefixlen;
    __u32 addr;
};

struct fib_dir_key {
    rid_t rid;
};

// 【修复1】改名 fib_info -> router_fib_info，避免与 vmlinux.h 冲突
struct router_fib_info {
    __u32 ifindex;
    __u32 gw_ip;
    __u64 packets;
};

struct cookie_key {
    __u64 cookie;
};

// Maps 定义
struct {
    __uint(type, BPF_MAP_TYPE_HASH);
    __uint(key_size, sizeof(struct cookie_key));
    __uint(value_size, sizeof(rid_t));
    __uint(max_entries, 131072);
} cookie2rid SEC(".maps");

struct {
    __uint(type, BPF_MAP_TYPE_LPM_TRIE);
    __uint(key_size, sizeof(struct router_fib_key));
    __uint(value_size, sizeof(struct router_fib_info));
    __uint(max_entries, 200000);
#ifndef FIB_PREALLOC
    __uint(map_flags, BPF_F_NO_PREALLOC);
#endif
} inner_fib_map SEC(".maps");

struct {
    __uint(type, BPF_MAP_TYPE_HASH_OF_MAPS);
    __uint(key_size, sizeof(rid_t));
    __uint(value_size, sizeof(__u32));
    __uint(max_entries, 131072);
    __array(values, typeof(inner_fib_map));
} fib_dir SEC(".maps");

struct {
    __uint(type, BPF_MAP_TYPE_PERCPU_HASH);
    __uint(key_size, sizeof(__u32));
    __uint(value_size, sizeof(__u64));
    __uint(max_entries, 65536);
} gw_pkts SEC(".maps");

// ===================== 工具函数 =====================

static __always_inline struct iphdr *parse_ipv4(struct __sk_buff *skb,
                                                __u32 *saddr_out,
                                                __u32 *daddr_out)
{
    void *data     = (void *)(long)skb->data;
    void *data_end = (void *)(long)skb->data_end;
    
    // 1. 尝试解析 Ethernet 头
    if (data + sizeof(struct ethhdr) <= data_end) {
        struct ethhdr *eth = data;
        
        // 过滤 IPv6 (0x86dd) 和 ARP (0x806)
        if (bpf_ntohs(eth->h_proto) == 0x86dd || bpf_ntohs(eth->h_proto) == 0x806) {
            return NULL; 
        }

        if (eth->h_proto != bpf_htons(ETH_P_IP)) {
            bpf_debug("FAIL: Not IPv4 eth frame (proto=0x%x)", bpf_ntohs(eth->h_proto));
        } else {
             struct iphdr *iph = (void *)(eth + 1);
             if ((void *)(iph + 1) <= data_end && iph->version == 4) {
                 *saddr_out = iph->saddr;
                 *daddr_out = iph->daddr;
                 return iph;
             }
             bpf_debug("FAIL: IPv4 version check failed after Eth");
             return NULL;
        }
    }

    // 2. L3 (Raw IP) 解析尝试
    struct iphdr *iph = data;
    if ((void *)(iph + 1) <= data_end) {
        // bpf_debug("L3 check: version=%d", iph->version);
        if (iph->version == 4) {
            *saddr_out = iph->saddr;
            *daddr_out = iph->daddr;
            // bpf_debug("SUCCESS: Parsed as Raw IP");
            return iph;
        }
    }

    return NULL;
}

static __always_inline void dec_ttl(struct iphdr *iph)
{
    if (iph->ttl <= 1)
        return;

    __u16 old = iph->check;
    __u32 sum = (__u32)old + (__u32)bpf_htons(0x0100);
    sum = (sum & 0xffff) + (sum >> 16);
    sum = (sum & 0xffff) + (sum >> 16);
    iph->check = (__u16)sum;
    iph->ttl--;
}

// 从 skb->dev 所在 netns 读出 net_cookie
static __always_inline __u64 get_dev_netns_cookie(struct __sk_buff *ctx)
{
    struct sk_buff *skb;
    struct net_device *dev;
    struct net *net;
    __u64 cookie = 0;

    // 1. 转换 ctx
    skb = (struct sk_buff *)bpf_cast_to_kern_ctx((void *)ctx);
    if (!skb)
        return 0;

    // 2. CO-RE 读取
    dev = BPF_CORE_READ(skb, dev);
    if (!dev)
        return 0;

    // 可能需要多级读取，vmlinux.h 里的结构
    net = BPF_CORE_READ(dev, nd_net.net);
    if (!net)
        return 0;

    // 【修复2】直接读取 net_cookie
    // 在较新的内核 vmlinux.h 中，net_cookie 已经是 u64 类型，不再是 atomic64_t 结构体
    cookie = BPF_CORE_READ(net, net_cookie);

    return cookie;
}

// ===================== 主处理程序 =====================

SEC("classifier")
int router_tc(struct __sk_buff *skb)
{
    __u32 saddr = 0, daddr = 0;

    struct iphdr *iph = parse_ipv4(skb, &saddr, &daddr);
    if (!iph)
        return TC_ACT_OK;

    // 1. 获取环境信息
    __u64 cookie = get_dev_netns_cookie(skb);
    struct cookie_key ck = {
        .cookie = cookie,
    };

    if ((bpf_ntohl(daddr) & 0xF0000000) == 0xE0000000) {
        return TC_ACT_OK;
    }
    if (iph->protocol == 89) { // 89 = IPPROTO_OSPFIGP
        bpf_debug("PASS: OSPF packet detected proto=89");
        return TC_ACT_OK;
    }
    
    // __u64 sc  = bpf_get_socket_cookie(skb);

    // bpf_printk("if=%u ingress_if=%u netns_cookie=%llu sock_cookie=%llu",
    //    skb->ifindex, skb->ingress_ifindex, cookie, sc);

    // 2. 查找路由实例 ID (RID)
    rid_t *ridp = bpf_map_lookup_elem(&cookie2rid, &ck);
    if (!ridp) {
        bpf_debug("RID miss: cookie=%llu src=0x%x", cookie, bpf_ntohl(saddr));
        return TC_ACT_OK;
    }

    rid_t rid = *ridp;

    // 3. 查找该路由实例对应的路由表 (Inner Map)
    void *inner = bpf_map_lookup_elem(&fib_dir, &rid);
    if (!inner) {
        bpf_debug("ERR: Inner map missing for RID %u", rid);
        return TC_ACT_SHOT;
    }

    struct router_fib_key key = {
        .prefixlen = 32,
        .addr      = daddr,
    };

    // 4. 路由查找 - 使用重名后的结构体
    struct router_fib_info *fib = bpf_map_lookup_elem(inner, &key);
    if (!fib) {
        bpf_debug("Route miss: RID=%u dst=0x%x", rid, bpf_ntohl(daddr));
        return TC_ACT_OK;
    }

    // 5. TTL 检查
    if (iph->ttl <= 1) {
        bpf_debug("TTL expired: %d, dst 0x%x", iph->ttl, bpf_ntohl(daddr));
        return TC_ACT_OK;
    }

    // 6. 执行转发
    dec_ttl(iph);
    fib->packets++; 
    __u64 *gw_cnt = bpf_map_lookup_elem(&gw_pkts, &fib->gw_ip);
    if (gw_cnt) {
        (*gw_cnt)++;
    } else {
        __u64 one = 1;
        bpf_map_update_elem(&gw_pkts, &fib->gw_ip, &one, BPF_ANY);
    }

    struct bpf_redir_neigh nh = {};
    nh.nh_family = AF_INET;
    nh.ipv4_nh   = fib->gw_ip;

    bpf_debug("Redirect: RID=%u dst=0x%x", rid, bpf_ntohl(daddr));
    bpf_debug(" -> ifindex=%d gw=0x%x", fib->ifindex, bpf_ntohl(fib->gw_ip));

    return bpf_redirect_neigh(fib->ifindex, &nh, sizeof(nh), 0);
}

char _license[] SEC("license") = "GPL";
