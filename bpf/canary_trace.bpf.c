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

struct canary_trace_flow_key {
	__u32 src_ip;
	__u32 dst_ip;
	__u16 src_port;
	__u16 dst_port;
};

struct canary_trace_ip_key {
	__u32 src_ip;
	__u32 dst_ip;
};

struct canary_trace_config {
	__u32 enabled;
	__u32 family;
	__u32 magic;
};

struct canary_msg {
	__be32 magic;
	__be32 seq;
	__be64 send_ns;
};

struct canary_trace_key {
	struct canary_trace_flow_key flow;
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

struct canary_trace_debug_value {
	__u64 parsed_packets;
	__u64 cfg_hits;
	__u64 magic_hits;
	__u64 trace_map_lookup_hits;
	__u64 trace_map_lookup_misses;
	__u64 trace_map_update_calls;
	__u64 trace_map_update_errors;
	__u64 trace_map_value_updates;
	__u64 last_seq;
	__u64 last_magic;
	__u64 last_ifindex;
};

struct canary_trace_if_debug_value {
	__u64 classifier_hits;
	__u64 eth_hits;
	__u64 ipv4_hits;
	__u64 udp_hits;
	__u64 parse_ok_hits;
	__u64 last_protocol;
	__u64 last_len;
};

struct canary_trace_recovery_config {
	__u64 enabled;
	__u64 baseline_ifindex;
	__u64 stable_required;
	__u64 trigger_start_ns;
};

struct canary_trace_recovery_value {
	__u64 first_recovered_ns;
	__u64 stable_recovered_ns;
	__u64 matched_seq_count;
	__u64 consecutive_seq_count;
	__u64 last_seq;
	__u64 last_recovered_ns;
	__u64 baseline_ifindex;
};

struct {
	__uint(type, BPF_MAP_TYPE_HASH);
	__uint(max_entries, 64);
	__type(key, struct canary_trace_flow_key);
	__type(value, struct canary_trace_config);
} canary_trace_config_map SEC(".maps");

struct {
	__uint(type, BPF_MAP_TYPE_HASH);
	__uint(max_entries, 64);
	__type(key, struct canary_trace_ip_key);
	__type(value, struct canary_trace_debug_value);
} canary_trace_ip_debug_map SEC(".maps");

struct {
	__uint(type, BPF_MAP_TYPE_HASH);
	__uint(max_entries, 64);
	__type(key, struct canary_trace_flow_key);
	__type(value, struct canary_trace_debug_value);
} canary_trace_flow_debug_map SEC(".maps");

struct {
	__uint(type, BPF_MAP_TYPE_HASH);
	__uint(max_entries, 256);
	__type(key, __u32);
	__type(value, struct canary_trace_if_debug_value);
} canary_trace_if_debug_map SEC(".maps");

struct {
	__uint(type, BPF_MAP_TYPE_HASH);
	__uint(max_entries, 64);
	__type(key, struct canary_trace_flow_key);
	__type(value, struct canary_trace_recovery_config);
} canary_trace_recovery_config_map SEC(".maps");

struct {
	__uint(type, BPF_MAP_TYPE_HASH);
	__uint(max_entries, 64);
	__type(key, struct canary_trace_flow_key);
	__type(value, struct canary_trace_recovery_value);
} canary_trace_recovery_summary_map SEC(".maps");

struct {
	__uint(type, BPF_MAP_TYPE_HASH);
	__uint(max_entries, 262144);
	__type(key, struct canary_trace_key);
	__type(value, struct canary_trace_value);
} canary_trace_map SEC(".maps");

static __always_inline void note_debug(struct canary_trace_debug_value *dbg,
				       struct canary_msg *msg,
				       struct __sk_buff *skb)
{
	if (!dbg)
		return;
	dbg->last_seq = bpf_ntohl(msg->seq);
	dbg->last_magic = bpf_ntohl(msg->magic);
	dbg->last_ifindex = skb->ifindex;
}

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
int canary_trace_classifier(struct __sk_buff *skb)
{
	struct canary_trace_config *cfg;
	struct canary_trace_recovery_config *recovery_cfg;
	struct canary_trace_flow_key flow = {};
	struct canary_trace_ip_key ip_flow = {};
	struct canary_trace_if_debug_value *if_dbg;
	void *data = (void *)(long)skb->data;
	void *data_end = (void *)(long)skb->data_end;
	struct ethhdr *eth = data;
	struct iphdr *iph_probe;
	__u32 ifindex = skb->ifindex;
	struct iphdr *iph = 0;
	struct udphdr *udph = 0;
	struct canary_msg *msg = 0;
	struct canary_trace_key key = {};
	struct canary_trace_value *value;
	struct canary_trace_value init_value = {};
	struct canary_trace_debug_value *ip_dbg;
	struct canary_trace_debug_value *flow_dbg;
	struct canary_trace_recovery_value *recovery_value;
	struct canary_trace_recovery_value recovery_init = {};
	__u64 now;
	int update_rc;

	if_dbg = bpf_map_lookup_elem(&canary_trace_if_debug_map, &ifindex);
	if (if_dbg) {
		if_dbg->classifier_hits += 1;
		if_dbg->last_len = skb->len;
	}
	if ((void *)(eth + 1) <= data_end) {
		if (if_dbg) {
			if_dbg->eth_hits += 1;
			if_dbg->last_protocol = bpf_ntohs(eth->h_proto);
		}
		if (eth->h_proto == bpf_htons(ETH_P_IP)) {
			if (if_dbg)
				if_dbg->ipv4_hits += 1;
			iph_probe = (void *)(eth + 1);
			if ((void *)(iph_probe + 1) <= data_end &&
			    iph_probe->version == 4 &&
			    iph_probe->protocol == IPPROTO_UDP &&
			    if_dbg)
				if_dbg->udp_hits += 1;
		}
	}

	if (parse_udp(skb, &iph, &udph, &msg) < 0)
		return TC_ACT_OK;
	if (if_dbg)
		if_dbg->parse_ok_hits += 1;

	flow.src_ip = iph->saddr;
	flow.dst_ip = iph->daddr;
	flow.src_port = bpf_ntohs(udph->source);
	flow.dst_port = bpf_ntohs(udph->dest);
	ip_flow.src_ip = flow.src_ip;
	ip_flow.dst_ip = flow.dst_ip;

	ip_dbg = bpf_map_lookup_elem(&canary_trace_ip_debug_map, &ip_flow);
	if (ip_dbg) {
		ip_dbg->parsed_packets += 1;
		note_debug(ip_dbg, msg, skb);
	}

	flow_dbg = bpf_map_lookup_elem(&canary_trace_flow_debug_map, &flow);
	if (flow_dbg) {
		flow_dbg->parsed_packets += 1;
		note_debug(flow_dbg, msg, skb);
	}

	cfg = bpf_map_lookup_elem(&canary_trace_config_map, &flow);
	if (!cfg || !cfg->enabled)
		return TC_ACT_OK;
	if (ip_dbg)
		ip_dbg->cfg_hits += 1;
	if (flow_dbg)
		flow_dbg->cfg_hits += 1;

	if (cfg->family != 2)
		return TC_ACT_OK;
	if (bpf_ntohl(msg->magic) != (cfg->magic ? cfg->magic : CANARY_MAGIC))
		return TC_ACT_OK;
	if (ip_dbg)
		ip_dbg->magic_hits += 1;
	if (flow_dbg)
		flow_dbg->magic_hits += 1;

	key.flow = flow;
	key.seq = bpf_ntohl(msg->seq);
	key.ifindex = skb->ifindex;
	if (bpf_skb_load_bytes(skb, 6, key.src_mac, sizeof(key.src_mac)) < 0)
		return TC_ACT_OK;

	now = bpf_ktime_get_ns();
	recovery_cfg = bpf_map_lookup_elem(&canary_trace_recovery_config_map, &flow);
	if (recovery_cfg &&
	    recovery_cfg->enabled &&
	    recovery_cfg->trigger_start_ns &&
	    now >= recovery_cfg->trigger_start_ns &&
	    recovery_cfg->baseline_ifindex == skb->ifindex) {
		recovery_value = bpf_map_lookup_elem(&canary_trace_recovery_summary_map, &flow);
		if (!recovery_value) {
			recovery_init.first_recovered_ns = now;
			recovery_init.stable_recovered_ns = 0;
			recovery_init.matched_seq_count = 1;
			recovery_init.consecutive_seq_count = 1;
			recovery_init.last_seq = key.seq;
			recovery_init.last_recovered_ns = now;
			recovery_init.baseline_ifindex = recovery_cfg->baseline_ifindex;
			if (recovery_cfg->stable_required <= 1)
				recovery_init.stable_recovered_ns = now;
			bpf_map_update_elem(&canary_trace_recovery_summary_map, &flow, &recovery_init, BPF_ANY);
			recovery_value = bpf_map_lookup_elem(&canary_trace_recovery_summary_map, &flow);
		}
		if (recovery_value) {
			if (!recovery_value->first_recovered_ns)
				recovery_value->first_recovered_ns = now;
			if (!recovery_value->baseline_ifindex)
				recovery_value->baseline_ifindex = recovery_cfg->baseline_ifindex;
			if (recovery_value->last_seq != key.seq) {
				if (!recovery_value->last_seq || recovery_value->last_seq + 1 == key.seq)
					recovery_value->consecutive_seq_count += 1;
				else
					recovery_value->consecutive_seq_count = 1;
				recovery_value->matched_seq_count += 1;
				recovery_value->last_seq = key.seq;
			}
			recovery_value->last_recovered_ns = now;
			if (!recovery_value->stable_recovered_ns &&
			    recovery_value->consecutive_seq_count >= recovery_cfg->stable_required)
				recovery_value->stable_recovered_ns = now;
		}
	}
	value = bpf_map_lookup_elem(&canary_trace_map, &key);
	if (!value) {
		if (ip_dbg) {
			ip_dbg->trace_map_lookup_misses += 1;
			ip_dbg->trace_map_update_calls += 1;
		}
		if (flow_dbg) {
			flow_dbg->trace_map_lookup_misses += 1;
			flow_dbg->trace_map_update_calls += 1;
		}
		init_value.packets = 1;
		init_value.first_ns = now;
		init_value.last_ns = now;
		update_rc = bpf_map_update_elem(&canary_trace_map, &key, &init_value, BPF_ANY);
		if (update_rc < 0) {
			if (ip_dbg)
				ip_dbg->trace_map_update_errors += 1;
			if (flow_dbg)
				flow_dbg->trace_map_update_errors += 1;
		}
	} else {
		if (ip_dbg)
			ip_dbg->trace_map_lookup_hits += 1;
		if (flow_dbg)
			flow_dbg->trace_map_lookup_hits += 1;
		value->packets += 1;
		if (value->first_ns == 0)
			value->first_ns = now;
		value->last_ns = now;
		if (ip_dbg)
			ip_dbg->trace_map_value_updates += 1;
		if (flow_dbg)
			flow_dbg->trace_map_value_updates += 1;
	}

	return TC_ACT_OK;
}

char _license[] SEC("license") = "GPL";
