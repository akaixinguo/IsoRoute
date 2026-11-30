#include "vmlinux.h"

#include <bpf/bpf_endian.h>
#include <bpf/bpf_helpers.h>

#ifndef ETH_P_IP
#define ETH_P_IP 0x0800
#endif

#ifndef IPPROTO_UDP
#define IPPROTO_UDP 17
#endif

#ifndef TC_ACT_OK
#define TC_ACT_OK 0
#endif

#define CANARY_MAGIC 0x43414e52 /* "CANR" */
#define PATH_OLD 0
#define PATH_RECOVERED 1

struct canary_config {
	__u32 enabled;
	__u32 family;
	__u32 src_ip;
	__u32 dst_ip;
	__u16 src_port;
	__u16 dst_port;
	__u32 old_ifindex;
	__u32 recovery_ifindex;
	__u32 stable_required;
	__u32 magic;
	__u32 stats_enabled;
	__u32 trace_enabled;
};

struct canary_path_stats {
	__u64 packets;
	__u64 first_ns;
	__u64 last_ns;
	__u32 first_seq;
	__u32 last_seq;
	__u32 pad;
};

struct canary_runtime {
	__u32 last_path;
	__u32 streak;
	__u32 stable_reached;
	__u32 pad;
	__u64 stable_ns;
};

struct canary_trace_key {
	__u32 seq;
	__u32 ifindex;
	__u8 src_mac[6];
	__u16 pad;
};

struct canary_trace_value {
	__u64 packets;
	__u64 first_ns;
	__u64 last_ns;
};

struct canary_msg {
	__be32 magic;
	__be32 seq;
	__be64 send_ns;
};

struct {
	__uint(type, BPF_MAP_TYPE_ARRAY);
	__uint(max_entries, 1);
	__type(key, __u32);
	__type(value, struct canary_config);
} canary_config_map SEC(".maps");

struct {
	__uint(type, BPF_MAP_TYPE_ARRAY);
	__uint(max_entries, 2);
	__type(key, __u32);
	__type(value, struct canary_path_stats);
} canary_stats_map SEC(".maps");

struct {
	__uint(type, BPF_MAP_TYPE_ARRAY);
	__uint(max_entries, 1);
	__type(key, __u32);
	__type(value, struct canary_runtime);
} canary_runtime_map SEC(".maps");

struct {
	__uint(type, BPF_MAP_TYPE_HASH);
	__uint(max_entries, 262144);
	__type(key, struct canary_trace_key);
	__type(value, struct canary_trace_value);
} canary_trace_map SEC(".maps");

static __always_inline int parse_udp(struct __sk_buff *skb,
				     struct iphdr **iph_out,
				     struct udphdr **udph_out,
				     struct canary_msg **msg_out)
{
	void *data = (void *)(long)skb->data;
	void *data_end = (void *)(long)skb->data_end;
	struct ethhdr *eth = data;
	struct iphdr *iph;
	struct udphdr *udph;
	struct canary_msg *msg;

	if ((void *)(eth + 1) > data_end)
		return -1;
	if (eth->h_proto != bpf_htons(ETH_P_IP))
		return -1;

	iph = (void *)(eth + 1);
	if ((void *)(iph + 1) > data_end)
		return -1;
	if (iph->version != 4 || iph->protocol != IPPROTO_UDP)
		return -1;

	udph = (void *)iph + (iph->ihl * 4);
	if ((void *)(udph + 1) > data_end)
		return -1;

	msg = (void *)(udph + 1);
	if ((void *)(msg + 1) > data_end)
		return -1;

	*iph_out = iph;
	*udph_out = udph;
	*msg_out = msg;
	return 0;
}

SEC("classifier")
int canary_switch_classifier(struct __sk_buff *skb)
{
	__u32 zero = 0;
	struct canary_config *cfg;
	struct iphdr *iph = 0;
	struct udphdr *udph = 0;
	struct canary_msg *msg = 0;
	struct canary_path_stats *stats;
	struct canary_runtime *rt;
	__u64 now;
	__u32 path;
	__u32 seq;

	cfg = bpf_map_lookup_elem(&canary_config_map, &zero);
	if (!cfg || !cfg->enabled)
		return TC_ACT_OK;

	if (parse_udp(skb, &iph, &udph, &msg) < 0)
		return TC_ACT_OK;

	if (cfg->family != 2)
		return TC_ACT_OK;
	if (iph->saddr != cfg->src_ip || iph->daddr != cfg->dst_ip)
		return TC_ACT_OK;
	if (udph->source != bpf_htons(cfg->src_port) ||
	    udph->dest != bpf_htons(cfg->dst_port))
		return TC_ACT_OK;
	if (bpf_ntohl(msg->magic) != (cfg->magic ? cfg->magic : CANARY_MAGIC))
		return TC_ACT_OK;

	now = bpf_ktime_get_ns();
	seq = bpf_ntohl(msg->seq);

	if (cfg->stats_enabled) {
		if (skb->ifindex == cfg->old_ifindex) {
			path = PATH_OLD;
		} else if (cfg->recovery_ifindex == 0 || skb->ifindex == cfg->recovery_ifindex) {
			path = PATH_RECOVERED;
		} else {
			goto trace_only;
		}

		stats = bpf_map_lookup_elem(&canary_stats_map, &path);
		rt = bpf_map_lookup_elem(&canary_runtime_map, &zero);
		if (!stats || !rt)
			return TC_ACT_OK;

		stats->packets += 1;
		if (stats->first_ns == 0) {
			stats->first_ns = now;
			stats->first_seq = seq;
		}
		stats->last_ns = now;
		stats->last_seq = seq;

		if (rt->last_path == path) {
			rt->streak += 1;
		} else {
			rt->last_path = path;
			rt->streak = 1;
		}

		if (path == PATH_RECOVERED && !rt->stable_reached) {
			__u32 needed = cfg->stable_required ? cfg->stable_required : 1;
			if (rt->streak >= needed) {
				rt->stable_reached = 1;
				rt->stable_ns = now;
			}
		}
	}

trace_only:
	if (cfg->trace_enabled) {
		struct canary_trace_key trace_key = {};
		struct canary_trace_value *trace_val;
		struct canary_trace_value init_val = {};

		trace_key.seq = seq;
		trace_key.ifindex = skb->ifindex;
		if (bpf_skb_load_bytes(skb, 6,
				       trace_key.src_mac, sizeof(trace_key.src_mac)) < 0)
			return TC_ACT_OK;

		trace_val = bpf_map_lookup_elem(&canary_trace_map, &trace_key);
		if (!trace_val) {
			init_val.packets = 1;
			init_val.first_ns = now;
			init_val.last_ns = now;
			bpf_map_update_elem(&canary_trace_map, &trace_key, &init_val, BPF_ANY);
		} else {
			trace_val->packets += 1;
			if (trace_val->first_ns == 0)
				trace_val->first_ns = now;
			trace_val->last_ns = now;
		}
	}

	return TC_ACT_OK;
}

char _license[] SEC("license") = "GPL";
