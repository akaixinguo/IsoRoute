package fpm

import (
	"encoding/binary"
	"fmt"
	"net"

	"github.com/akaixinguo/fpm-ebpf-agent/internal/route"
)

// Netlink message constants
const (
	// Netlink message header size
	NlMsgHdrSize = 16

	// Route message header size
	RtMsgSize = 12

	// Netlink attribute header size
	NlAttrHdrSize = 4
)

// Netlink message types (from linux/rtnetlink.h)
const (
	RTM_NEWROUTE = 24
	RTM_DELROUTE = 25
)

// Route attribute types (from linux/rtnetlink.h)
const (
	RTA_UNSPEC    = 0
	RTA_DST       = 1
	RTA_SRC       = 2
	RTA_IIF       = 3
	RTA_OIF       = 4
	RTA_GATEWAY   = 5
	RTA_PRIORITY  = 6
	RTA_PREFSRC   = 7
	RTA_METRICS   = 8
	RTA_MULTIPATH = 9
	RTA_TABLE     = 15
)

// Address families
const (
	AF_INET  = 2
	AF_INET6 = 10
)

// NlMsgHdr represents a Netlink message header.
//
//	struct nlmsghdr {
//	    __u32 nlmsg_len;
//	    __u16 nlmsg_type;
//	    __u16 nlmsg_flags;
//	    __u32 nlmsg_seq;
//	    __u32 nlmsg_pid;
//	};
type NlMsgHdr struct {
	Len   uint32
	Type  uint16
	Flags uint16
	Seq   uint32
	Pid   uint32
}

// RtMsg represents a route message.
//
//	struct rtmsg {
//	    unsigned char rtm_family;
//	    unsigned char rtm_dst_len;
//	    unsigned char rtm_src_len;
//	    unsigned char rtm_tos;
//	    unsigned char rtm_table;
//	    unsigned char rtm_protocol;
//	    unsigned char rtm_scope;
//	    unsigned char rtm_type;
//	    unsigned rtm_flags;
//	};
type RtMsg struct {
	Family   uint8
	DstLen   uint8
	SrcLen   uint8
	Tos      uint8
	Table    uint8
	Protocol uint8
	Scope    uint8
	Type     uint8
	Flags    uint32
}

// NlAttr represents a Netlink attribute header.
//
//	struct nlattr {
//	    __u16 nla_len;
//	    __u16 nla_type;
//	};
type NlAttr struct {
	Len  uint16
	Type uint16
}

// NetlinkParser parses Netlink route messages.
type NetlinkParser struct{}

// NewNetlinkParser creates a new Netlink parser.
func NewNetlinkParser() *NetlinkParser {
	return &NetlinkParser{}
}

// Parse parses a Netlink message and returns a route update.
func (p *NetlinkParser) Parse(data []byte) (route.Update, error) {
	if len(data) < NlMsgHdrSize {
		return route.Update{}, fmt.Errorf("message too short for nlmsghdr: %d", len(data))
	}

	// 解析 Netlink 消息头
	nlHdr := p.parseNlMsgHdr(data[:NlMsgHdrSize])

	// 确定操作类型
	var op route.Op
	switch nlHdr.Type {
	case RTM_NEWROUTE:
		op = route.OpAdd
	case RTM_DELROUTE:
		op = route.OpDelete
	default:
		return route.Update{}, fmt.Errorf("unsupported netlink message type: %d", nlHdr.Type)
	}

	// 检查消息长度
	if len(data) < NlMsgHdrSize+RtMsgSize {
		return route.Update{}, fmt.Errorf("message too short for rtmsg: %d", len(data))
	}

	// 解析路由消息头
	rtMsg := p.parseRtMsg(data[NlMsgHdrSize : NlMsgHdrSize+RtMsgSize])

	// 初始化路由更新
	update := route.Update{
		Op:        op,
		Family:    int(rtMsg.Family),
		TableID:   uint32(rtMsg.Table),
		Protocol:  int(rtMsg.Protocol),
		Scope:     int(rtMsg.Scope),
		PrefixLen: rtMsg.DstLen,
	}

	// 解析属性
	attrData := data[NlMsgHdrSize+RtMsgSize:]
	if err := p.parseAttrs(attrData, &update); err != nil {
		return route.Update{}, fmt.Errorf("parse attributes: %w", err)
	}

	// 如果没有 prefix，根据 family 设置默认值
	if update.Prefix == nil {
		if update.Family == AF_INET {
			update.Prefix = net.IPv4zero
		} else {
			update.Prefix = net.IPv6zero
		}
	}

	return update, nil
}

// parseNlMsgHdr parses a Netlink message header.
func (p *NetlinkParser) parseNlMsgHdr(data []byte) NlMsgHdr {
	return NlMsgHdr{
		Len:   binary.LittleEndian.Uint32(data[0:4]),
		Type:  binary.LittleEndian.Uint16(data[4:6]),
		Flags: binary.LittleEndian.Uint16(data[6:8]),
		Seq:   binary.LittleEndian.Uint32(data[8:12]),
		Pid:   binary.LittleEndian.Uint32(data[12:16]),
	}
}

// parseRtMsg parses a route message header.
func (p *NetlinkParser) parseRtMsg(data []byte) RtMsg {
	return RtMsg{
		Family:   data[0],
		DstLen:   data[1],
		SrcLen:   data[2],
		Tos:      data[3],
		Table:    data[4],
		Protocol: data[5],
		Scope:    data[6],
		Type:     data[7],
		Flags:    binary.LittleEndian.Uint32(data[8:12]),
	}
}

// parseAttrs parses Netlink attributes.
func (p *NetlinkParser) parseAttrs(data []byte, update *route.Update) error {
	offset := 0

	for offset+NlAttrHdrSize <= len(data) {
		// 解析属性头
		attrLen := binary.LittleEndian.Uint16(data[offset : offset+2])
		attrType := binary.LittleEndian.Uint16(data[offset+2 : offset+4])

		if attrLen < NlAttrHdrSize {
			break // 无效属性长度
		}

		if offset+int(attrLen) > len(data) {
			break // 属性超出数据边界
		}

		// 属性数据（去掉头部）
		attrData := data[offset+NlAttrHdrSize : offset+int(attrLen)]

		// 处理各种属性类型
		switch attrType {
		case RTA_DST:
			update.Prefix = p.parseIP(update.Family, attrData)

		case RTA_GATEWAY:
			update.MutableFirstNextHop().IP = p.parseIP(update.Family, attrData)

		case RTA_OIF:
			if len(attrData) >= 4 {
				ifindex := binary.LittleEndian.Uint32(attrData)
				update.MutableFirstNextHop().IfIndex = ifindex
			}

		case RTA_PRIORITY:
			if len(attrData) >= 4 {
				update.Priority = binary.LittleEndian.Uint32(attrData)
			}

		case RTA_TABLE:
			if len(attrData) >= 4 {
				// RTA_TABLE 覆盖 rtm_table（当 table > 255 时）
				update.TableID = binary.LittleEndian.Uint32(attrData)
			}

		case RTA_MULTIPATH:
			// 解析 ECMP 多路径
			p.parseMultipath(update.Family, attrData, update)
		}

		// 对齐到 4 字节边界
		offset += int(nlAlign(uint32(attrLen)))
	}

	return nil
}

// parseIP parses an IP address from attribute data.
func (p *NetlinkParser) parseIP(family int, data []byte) net.IP {
	switch family {
	case AF_INET:
		if len(data) >= 4 {
			ip := make(net.IP, 4)
			copy(ip, data[:4])
			return ip
		}
	case AF_INET6:
		if len(data) >= 16 {
			ip := make(net.IP, 16)
			copy(ip, data[:16])
			return ip
		}
	}
	return nil
}

// parseMultipath parses RTA_MULTIPATH attribute (ECMP).
func (p *NetlinkParser) parseMultipath(family int, data []byte, update *route.Update) {
	offset := 0

	for offset+8 <= len(data) { // rtnexthop 头至少 8 字节
		// struct rtnexthop {
		//     unsigned short rtnh_len;
		//     unsigned char  rtnh_flags;
		//     unsigned char  rtnh_hops;
		//     int            rtnh_ifindex;
		// };
		rtnhLen := binary.LittleEndian.Uint16(data[offset : offset+2])
		// rtnhFlags := data[offset+2]
		rtnhHops := data[offset+3]
		rtnhIfindex := binary.LittleEndian.Uint32(data[offset+4 : offset+8])

		if rtnhLen < 8 {
			break
		}

		nh := route.NextHop{
			IfIndex: rtnhIfindex,
			Weight:  uint32(rtnhHops) + 1, // hops 是 weight-1
		}

		// 解析嵌套属性（如 RTA_GATEWAY）
		nhAttrOffset := offset + 8
		for nhAttrOffset+NlAttrHdrSize <= offset+int(rtnhLen) {
			attrLen := binary.LittleEndian.Uint16(data[nhAttrOffset : nhAttrOffset+2])
			attrType := binary.LittleEndian.Uint16(data[nhAttrOffset+2 : nhAttrOffset+4])

			if attrLen < NlAttrHdrSize {
				break
			}

			attrData := data[nhAttrOffset+NlAttrHdrSize : nhAttrOffset+int(attrLen)]

			if attrType == RTA_GATEWAY {
				nh.IP = p.parseIP(family, attrData)
			}

			nhAttrOffset += int(nlAlign(uint32(attrLen)))
		}

		update.AppendNextHop(nh)
		offset += int(nlAlign(uint32(rtnhLen)))
	}
}

// nlAlign aligns a value to 4-byte boundary.
func nlAlign(len uint32) uint32 {
	return (len + 3) &^ 3
}
