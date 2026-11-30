package main

import (
	"encoding/binary"
	"flag"
	"fmt"
	"os"
	"path/filepath"
	"runtime"
	"sort"
	"sync"
	"sync/atomic"
	"time"

	"golang.org/x/sys/unix"
)

type fibRuleHdr struct {
	Family uint8
	DstLen uint8
	SrcLen uint8
	Tos    uint8
	Table  uint8
	Res1   uint8
	Res2   uint8
	Action uint8
}

func nlAlign(n int) int { return (n + 3) &^ 3 }

func nlAttr(typ uint16, payload []byte) []byte {
	l := 4 + len(payload)
	padded := nlAlign(l)
	b := make([]byte, padded)
	binary.LittleEndian.PutUint16(b[0:2], uint16(l))
	binary.LittleEndian.PutUint16(b[2:4], typ)
	copy(b[4:4+len(payload)], payload)
	return b
}

func u32Attr(typ uint16, v uint32) []byte {
	var p [4]byte
	binary.LittleEndian.PutUint32(p[:], v)
	return nlAttr(typ, p[:])
}

func ruleReplaceNetlink(pref uint32, table uint32) error {
	fd, err := unix.Socket(unix.AF_NETLINK, unix.SOCK_RAW|unix.SOCK_CLOEXEC, unix.NETLINK_ROUTE)
	if err != nil {
		return err
	}
	defer unix.Close(fd)

	if err := unix.Bind(fd, &unix.SockaddrNetlink{Family: unix.AF_NETLINK}); err != nil {
		return err
	}

	hdr := fibRuleHdr{
		Family: uint8(unix.AF_INET),
		Action: uint8(unix.FR_ACT_TO_TBL),
	}
	data := make([]byte, 0, 64)
	data = append(data, []byte{
		hdr.Family, hdr.DstLen, hdr.SrcLen, hdr.Tos,
		hdr.Table, hdr.Res1, hdr.Res2, hdr.Action,
	}...)
	data = append(data, u32Attr(unix.FRA_PRIORITY, pref)...)
	data = append(data, u32Attr(unix.FRA_TABLE, table)...)

	seq := atomic.AddUint32(&globalSeq, 1)
	req := unix.NlMsghdr{
		Len:   uint32(unix.NLMSG_HDRLEN + len(data)),
		Type:  unix.RTM_NEWRULE,
		Flags: unix.NLM_F_REQUEST | unix.NLM_F_ACK | unix.NLM_F_CREATE | unix.NLM_F_REPLACE,
		Seq:   seq,
		Pid:   uint32(os.Getpid()),
	}

	msg := make([]byte, req.Len)
	binary.LittleEndian.PutUint32(msg[0:4], req.Len)
	binary.LittleEndian.PutUint16(msg[4:6], req.Type)
	binary.LittleEndian.PutUint16(msg[6:8], req.Flags)
	binary.LittleEndian.PutUint32(msg[8:12], req.Seq)
	binary.LittleEndian.PutUint32(msg[12:16], req.Pid)
	copy(msg[unix.NLMSG_HDRLEN:], data)

	if err := unix.Sendto(fd, msg, 0, &unix.SockaddrNetlink{Family: unix.AF_NETLINK}); err != nil {
		return err
	}

	buf := make([]byte, 1<<16)
	for {
		n, _, err := unix.Recvfrom(fd, buf, 0)
		if err != nil {
			return err
		}
		done, parseErr := parseAck(buf[:n], seq)
		if parseErr != nil {
			return parseErr
		}
		if done {
			return nil
		}
	}
}

var globalSeq uint32

func parseAck(buf []byte, seq uint32) (bool, error) {
	for len(buf) >= unix.NLMSG_HDRLEN {
		l := int(binary.LittleEndian.Uint32(buf[0:4]))
		if l < unix.NLMSG_HDRLEN || l > len(buf) {
			return false, fmt.Errorf("invalid netlink message length %d", l)
		}
		typ := binary.LittleEndian.Uint16(buf[4:6])
		msgSeq := binary.LittleEndian.Uint32(buf[8:12])

		if msgSeq == seq && typ == unix.NLMSG_ERROR {
			if l < unix.NLMSG_HDRLEN+4 {
				return false, fmt.Errorf("short NLMSG_ERROR")
			}
			errno := int32(binary.LittleEndian.Uint32(buf[unix.NLMSG_HDRLEN : unix.NLMSG_HDRLEN+4]))
			if errno == 0 {
				return true, nil
			}
			return false, unix.Errno(-errno)
		}

		buf = buf[nlAlign(l):]
	}
	return false, nil
}

func percentileNs(sorted []int64, p float64) int64 {
	if len(sorted) == 0 {
		return 0
	}
	pos := int(float64(len(sorted)-1)*p + 0.5)
	if pos < 0 {
		pos = 0
	}
	if pos >= len(sorted) {
		pos = len(sorted) - 1
	}
	return sorted[pos]
}

func meanNs(xs []int64) float64 {
	if len(xs) == 0 {
		return 0
	}
	var s int64
	for _, v := range xs {
		s += v
	}
	return float64(s) / float64(len(xs))
}

func withNetns(path string, fn func() error) error {
	runtime.LockOSThread()
	defer runtime.UnlockOSThread()

	origFD, err := unix.Open("/proc/self/ns/net", unix.O_RDONLY|unix.O_CLOEXEC, 0)
	if err != nil {
		return err
	}
	defer unix.Close(origFD)

	targetFD, err := unix.Open(path, unix.O_RDONLY|unix.O_CLOEXEC, 0)
	if err != nil {
		return err
	}
	defer unix.Close(targetFD)

	if err := unix.Setns(targetFD, unix.CLONE_NEWNET); err != nil {
		return err
	}
	runErr := fn()
	restoreErr := unix.Setns(origFD, unix.CLONE_NEWNET)
	if restoreErr != nil {
		if runErr != nil {
			return fmt.Errorf("run err: %v; restore err: %v", runErr, restoreErr)
		}
		return restoreErr
	}
	return runErr
}

func main() {
	mode := flag.String("mode", "single", "single|scale")
	ns := flag.String("ns", "bench0", "netns name for single")
	prefix := flag.String("prefix", "benchns", "netns name prefix for scale")
	n := flag.Int("n", 0, "netns count for scale")
	concurrency := flag.Int("concurrency", 64, "worker count for scale")
	pref := flag.Uint("pref", 10000, "rule priority")
	table := flag.Uint("table", 101, "target routing table id")
	iters := flag.Int("iters", 1000, "iterations for single")
	netnsDir := flag.String("netns_dir", "/var/run/netns", "ip netns mount dir")
	flag.Parse()

	switch *mode {
	case "single":
		path := filepath.Join(*netnsDir, *ns)
		var durs []int64
		durs = make([]int64, 0, *iters)
		t0 := time.Now()
		err := withNetns(path, func() error {
			for i := 0; i < *iters; i++ {
				a0 := time.Now()
				if err := ruleReplaceNetlink(uint32(*pref), uint32(*table)); err != nil {
					return err
				}
				durs = append(durs, time.Since(a0).Nanoseconds())
			}
			return nil
		})
		t1 := time.Now()
		if err != nil {
			fmt.Fprintf(os.Stderr, "error: %v\n", err)
			os.Exit(1)
		}
		sort.Slice(durs, func(i, j int) bool { return durs[i] < durs[j] })
		fmt.Printf("{\n")
		fmt.Printf("  \"mode\": \"single\",\n")
		fmt.Printf("  \"ns\": %q,\n", *ns)
		fmt.Printf("  \"iters\": %d,\n", *iters)
		fmt.Printf("  \"pref\": %d,\n", *pref)
		fmt.Printf("  \"target_table\": %d,\n", *table)
		fmt.Printf("  \"total_ms\": %.3f,\n", float64(t1.Sub(t0).Nanoseconds())/1e6)
		fmt.Printf("  \"min_ns\": %d,\n", durs[0])
		fmt.Printf("  \"p50_ns\": %d,\n", percentileNs(durs, 0.50))
		fmt.Printf("  \"p90_ns\": %d,\n", percentileNs(durs, 0.90))
		fmt.Printf("  \"p99_ns\": %d,\n", percentileNs(durs, 0.99))
		fmt.Printf("  \"max_ns\": %d,\n", durs[len(durs)-1])
		fmt.Printf("  \"mean_ns\": %.3f\n", meanNs(durs))
		fmt.Printf("}\n")
	case "scale":
		if *n <= 0 {
			fmt.Fprintf(os.Stderr, "error: -n required for scale\n")
			os.Exit(1)
		}
		if *concurrency <= 0 {
			fmt.Fprintf(os.Stderr, "error: -concurrency must be >0\n")
			os.Exit(1)
		}

		type job struct {
			name string
		}
		jobs := make(chan job, *n)
		var wg sync.WaitGroup
		durs := make([]int64, *n)
		var idx atomic.Int64

		t0 := time.Now()
		for w := 0; w < *concurrency; w++ {
			wg.Add(1)
			go func() {
				defer wg.Done()
				runtime.LockOSThread()
				defer runtime.UnlockOSThread()

				origFD, err := unix.Open("/proc/self/ns/net", unix.O_RDONLY|unix.O_CLOEXEC, 0)
				if err != nil {
					return
				}
				defer unix.Close(origFD)

				for j := range jobs {
					pos := int(idx.Add(1) - 1)
					path := filepath.Join(*netnsDir, j.name)
					targetFD, err := unix.Open(path, unix.O_RDONLY|unix.O_CLOEXEC, 0)
					if err != nil {
						durs[pos] = -1
						continue
					}

					if err := unix.Setns(targetFD, unix.CLONE_NEWNET); err != nil {
						unix.Close(targetFD)
						durs[pos] = -1
						continue
					}
					unix.Close(targetFD)

					a0 := time.Now()
					err = ruleReplaceNetlink(uint32(*pref), uint32(*table))
					durs[pos] = time.Since(a0).Nanoseconds()

					_ = unix.Setns(origFD, unix.CLONE_NEWNET)
					_ = err
				}
			}()
		}

		for i := 0; i < *n; i++ {
			jobs <- job{name: fmt.Sprintf("%s%05d", *prefix, i)}
		}
		close(jobs)
		wg.Wait()
		t1 := time.Now()

		ok := make([]int64, 0, *n)
		for _, d := range durs {
			if d > 0 {
				ok = append(ok, d)
			}
		}
		sort.Slice(ok, func(i, j int) bool { return ok[i] < ok[j] })

		fmt.Printf("{\n")
		fmt.Printf("  \"mode\": \"scale\",\n")
		fmt.Printf("  \"n\": %d,\n", *n)
		fmt.Printf("  \"concurrency\": %d,\n", *concurrency)
		fmt.Printf("  \"pref\": %d,\n", *pref)
		fmt.Printf("  \"target_table\": %d,\n", *table)
		fmt.Printf("  \"total_ms\": %.3f,\n", float64(t1.Sub(t0).Nanoseconds())/1e6)
		if len(ok) == 0 {
			fmt.Printf("  \"ok\": 0\n")
			fmt.Printf("}\n")
			os.Exit(0)
		}
		fmt.Printf("  \"ok\": %d,\n", len(ok))
		fmt.Printf("  \"min_ns\": %d,\n", ok[0])
		fmt.Printf("  \"p50_ns\": %d,\n", percentileNs(ok, 0.50))
		fmt.Printf("  \"p90_ns\": %d,\n", percentileNs(ok, 0.90))
		fmt.Printf("  \"p99_ns\": %d,\n", percentileNs(ok, 0.99))
		fmt.Printf("  \"max_ns\": %d,\n", ok[len(ok)-1])
		fmt.Printf("  \"mean_ns\": %.3f\n", meanNs(ok))
		fmt.Printf("}\n")
	default:
		fmt.Fprintf(os.Stderr, "error: unknown -mode %q\n", *mode)
		os.Exit(1)
	}
}
