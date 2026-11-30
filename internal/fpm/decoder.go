package fpm

import (
	"bufio"
	"encoding/binary"
	"fmt"
	"io"

	"github.com/akaixinguo/fpm-ebpf-agent/internal/route"
)

// FPM protocol constants
const (
	FPMHeaderSize = 4

	FPMVersion1 = 1

	FPMTypeNone    = 0
	FPMTypeNetlink = 1

	// Maximum FPM message size (64KB)
	FPMMaxMsgSize = 64*1024 - 1
)

// FPMHeader represents an FPM message header.
//
//	0                   1                   2                   3
//	0 1 2 3 4 5 6 7 8 9 0 1 2 3 4 5 6 7 8 9 0 1 2 3 4 5 6 7 8 9 0 1
//	+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+
//	|   Version     |   Msg Type    |         Msg Length            |
//	+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+
type FPMHeader struct {
	Version uint8
	Type    uint8
	Length  uint16
}

// SkipError means: this FPM message should be skipped, but the connection
// must remain open.
type SkipError struct{ Err error }

func (e SkipError) Error() string { return "skip fpm message: " + e.Err.Error() }
func (e SkipError) Unwrap() error { return e.Err }

// Decoder decodes FPM messages from a stream.
type Decoder struct {
	r        *bufio.Reader
	nlParser *NetlinkParser
}

// NewDecoder creates a new FPM decoder.
func NewDecoder(r io.Reader) *Decoder {
	// 这里不做类型断言，统一包一层 bufio；重复包一层也没关系
	br := bufio.NewReaderSize(r, 1<<20) // 1MB buffer
	return &Decoder{
		r:        br,
		nlParser: NewNetlinkParser(),
	}
}

// discard consumes n bytes from the stream.
func (d *Decoder) discard(n int) error {
	for n > 0 {
		m, err := d.r.Discard(n)
		n -= m
		if err != nil {
			return err
		}
	}
	return nil
}

// Decode reads and decodes the next FPM message.
func (d *Decoder) Decode() (route.Update, error) {
	headerBuf, err := d.r.Peek(FPMHeaderSize)
	if err != nil {
		return route.Update{}, err
	}
	hdr := FPMHeader{
		Version: headerBuf[0],
		Type:    headerBuf[1],
		Length:  binary.BigEndian.Uint16(headerBuf[2:4]),
	}

	// 2) validate length
	if hdr.Length < FPMHeaderSize || hdr.Length > FPMMaxMsgSize {
		return route.Update{}, fmt.Errorf("invalid FPM length: %d", hdr.Length)
	}

	msgLen := int(hdr.Length)
	payloadLen := msgLen - FPMHeaderSize
	if payloadLen == 0 {
		if err := d.discard(msgLen); err != nil {
			return route.Update{}, fmt.Errorf("discard empty payload: %w", err)
		}
		return route.Update{}, SkipError{Err: fmt.Errorf("empty payload")}
	}

	// 3) unsupported header: discard whole message, then skip
	if hdr.Version != FPMVersion1 || hdr.Type != FPMTypeNetlink {
		if err := d.discard(msgLen); err != nil {
			return route.Update{}, fmt.Errorf("discard message: %w", err)
		}
		return route.Update{}, SkipError{
			Err: fmt.Errorf("unsupported header v=%d type=%d len=%d",
				hdr.Version, hdr.Type, hdr.Length),
		}
	}

	// 4) parse payload directly from the bufio buffer, then consume it.
	msgBuf, err := d.r.Peek(msgLen)
	if err != nil {
		return route.Update{}, fmt.Errorf("peek message: %w", err)
	}
	payload := msgBuf[FPMHeaderSize:msgLen]

	// 5) parse netlink
	upd, err := d.nlParser.Parse(payload)
	if discardErr := d.discard(msgLen); discardErr != nil {
		return route.Update{}, fmt.Errorf("consume message: %w", discardErr)
	}
	if err != nil {
		return route.Update{}, SkipError{Err: fmt.Errorf("netlink parse: %w", err)}
	}

	return upd, nil
}
