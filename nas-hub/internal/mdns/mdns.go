// Package mdns publishes the FamilyPocket NAS hub as a minimal multicast DNS
// responder (`_familyai._tcp.local.`), so phones can discover the LAN endpoint
// without a hard-coded IP. It implements just the PTR/SRV/TXT/A records needed
// for DNS-SD service discovery and uses only the standard library.
package mdns

import (
	"context"
	"encoding/binary"
	"errors"
	"fmt"
	"net"
	"strings"
	"sync"
	"syscall"
)

const (
	multicastIPv4 = "224.0.0.251"
	multicastPort = 5353

	typeA      = 1
	typePTR    = 12
	typeTXT    = 16
	typeSRV    = 33
	typeANY    = 255
	classIN    = 1
	classFlush = 0x8000
	ttlDefault = 120
)

// Config describes the DNS-SD service instance to advertise.
type Config struct {
	Instance    string
	ServiceType string // e.g. "_familyai._tcp"; domain "local" is appended
	Domain      string // defaults to "local"
	Port        int
	TXT         []string
	IPs         []net.IP // defaults to non-loopback local IPv4 addresses
}

type record struct {
	name    string
	typ     uint16
	class   uint16
	ttl     uint32
	ptr     string
	srvPort uint16
	target  string
	txt     []string
	ip      net.IP
}

// Responder answers mDNS queries for one service instance.
type Responder struct {
	cfg          Config
	serviceFQDN  string
	instanceFQDN string
	hostFQDN     string
	records      []record
	mu           sync.Mutex
	conn         *net.UDPConn
}

// New validates cfg and builds the DNS-SD records. It does not open a socket.
func New(cfg Config) (*Responder, error) {
	instance := strings.ToLower(sanitizeLabel(cfg.Instance))
	if instance == "" {
		instance = "family-hub"
	}
	serviceType := strings.ToLower(strings.Trim(strings.TrimSpace(cfg.ServiceType), "."))
	if serviceType == "" {
		serviceType = "_familyai._tcp"
	}
	domain := strings.ToLower(strings.Trim(strings.TrimSpace(cfg.Domain), "."))
	if domain == "" {
		domain = "local"
	}
	if cfg.Port <= 0 || cfg.Port > 65535 {
		return nil, fmt.Errorf("mdns: invalid port %d", cfg.Port)
	}
	ips := cfg.IPs
	if len(ips) == 0 {
		ips = localIPv4s()
	}
	if len(ips) == 0 {
		ips = []net.IP{net.IPv4(127, 0, 0, 1)}
	}
	txt := cfg.TXT
	if len(txt) == 0 {
		txt = []string{"path=/healthz"}
	}

	r := &Responder{
		cfg:          cfg,
		serviceFQDN:  serviceType + "." + domain + ".",
		instanceFQDN: instance + "." + serviceType + "." + domain + ".",
		hostFQDN:     instance + "." + domain + ".",
	}
	r.records = append(r.records, record{
		name: r.serviceFQDN, typ: typePTR, class: classIN, ttl: ttlDefault,
		ptr: r.instanceFQDN,
	})
	r.records = append(r.records, record{
		name: r.instanceFQDN, typ: typeSRV, class: classIN | classFlush, ttl: ttlDefault,
		srvPort: uint16(cfg.Port), target: r.hostFQDN,
	})
	r.records = append(r.records, record{
		name: r.instanceFQDN, typ: typeTXT, class: classIN | classFlush, ttl: ttlDefault,
		txt: append([]string(nil), txt...),
	})
	for _, ip := range ips {
		v4 := ip.To4()
		if v4 == nil {
			continue
		}
		r.records = append(r.records, record{
			name: r.hostFQDN, typ: typeA, class: classIN | classFlush, ttl: ttlDefault,
			ip: v4,
		})
	}
	return r, nil
}

// ServiceFQDN returns the fully qualified service type queried by DNS-SD clients.
func (r *Responder) ServiceFQDN() string { return r.serviceFQDN }

// InstanceFQDN returns the advertised service instance name.
func (r *Responder) InstanceFQDN() string { return r.instanceFQDN }

// Serve joins the IPv4 mDNS group on the system default multicast interface and
// responds until ctx is cancelled. Startup failures are returned immediately.
func (r *Responder) Serve(ctx context.Context) error {
	group := &net.UDPAddr{IP: net.ParseIP(multicastIPv4), Port: multicastPort}
	conn, err := net.ListenMulticastUDP("udp4", nil, group)
	if err != nil {
		return fmt.Errorf("mdns listen %s:%d: %w", multicastIPv4, multicastPort, err)
	}
	_ = conn.SetReadBuffer(64 * 1024)
	// RFC 6762 requires mDNS packets to carry IP TTL 255.
	_ = setMulticastTTL(conn, 255)
	r.mu.Lock()
	r.conn = conn
	r.mu.Unlock()
	defer func() {
		r.mu.Lock()
		r.conn = nil
		r.mu.Unlock()
		_ = conn.Close()
	}()

	done := make(chan struct{})
	go func() {
		select {
		case <-ctx.Done():
			_ = conn.Close()
		case <-done:
		}
	}()
	defer close(done)

	// Unsolicited announcement so clients browsing right now see us promptly.
	_, _ = conn.WriteToUDP(r.HandleQuery(nil, true), group)

	buf := make([]byte, 9000)
	for {
		n, src, err := conn.ReadFromUDP(buf)
		if err != nil {
			if ctx.Err() != nil {
				return nil
			}
			continue
		}
		resp := r.HandleQuery(buf[:n], false)
		if len(resp) == 0 {
			continue
		}
		dst := group
		if src != nil && src.Port != multicastPort {
			// Simple/unicast queriers with an ephemeral source port receive a direct reply.
			dst = src
		}
		// A transient send failure (e.g. interface change) should not stop the responder.
		_, _ = conn.WriteToUDP(resp, dst)
	}
}

// HandleQuery parses one DNS query and returns a response packet (nil when the
// query is not for this service or is malformed). Pass announcement=true to
// build an unsolicited announcement containing all records.
func (r *Responder) HandleQuery(packet []byte, announcement bool) []byte {
	if announcement {
		return encodeResponse(0, r.records)
	}
	id, questions, ok := parseQuery(packet)
	if !ok {
		return nil
	}
	var answers []record
	var additional []record
	type recordKey struct {
		name string
		typ  uint16
		ptr  string
		ip   string
	}
	seen := map[recordKey]bool{}
	add := func(list *[]record, recs []record) {
		for _, rec := range recs {
			key := recordKey{name: rec.name, typ: rec.typ, ptr: rec.ptr, ip: rec.ip.String()}
			if seen[key] {
				continue
			}
			seen[key] = true
			*list = append(*list, rec)
		}
	}
	for _, q := range questions {
		name := strings.ToLower(q.name)
		switch {
		case name == r.serviceFQDN && (q.typ == typePTR || q.typ == typeANY):
			add(&answers, r.records[:1])
			add(&additional, r.records[1:])
		case name == "_services._dns-sd._udp.local." && (q.typ == typePTR || q.typ == typeANY):
			answers = append(answers, record{
				name: "_services._dns-sd._udp.local.", typ: typePTR, class: classIN, ttl: ttlDefault,
				ptr: r.serviceFQDN,
			})
		case name == r.instanceFQDN && (q.typ == typeSRV || q.typ == typeTXT || q.typ == typeANY):
			add(&answers, r.records[1:3])
			add(&additional, r.records[3:])
		case name == r.hostFQDN && (q.typ == typeA || q.typ == typeANY):
			add(&answers, r.records[3:])
		case q.typ == typeANY && (name == r.serviceFQDN || name == r.instanceFQDN || name == r.hostFQDN):
			add(&answers, r.records)
		}
	}
	if len(answers) == 0 {
		return nil
	}
	return encodeResponse(id, answers, additional...)
}

// encodeResponse builds a DNS response packet. Names in RDATA are uncompressed,
// which is valid mDNS and keeps the encoder small.
func encodeResponse(id uint16, answers []record, additional ...record) []byte {
	out := make([]byte, 12, 512)
	binary.BigEndian.PutUint16(out[0:2], id)
	binary.BigEndian.PutUint16(out[2:4], 0x8400) // QR=1, AA=1
	binary.BigEndian.PutUint16(out[4:6], 0)      // QDCOUNT
	binary.BigEndian.PutUint16(out[6:8], uint16(len(answers)))
	binary.BigEndian.PutUint16(out[8:10], 0) // NSCOUNT
	binary.BigEndian.PutUint16(out[10:12], uint16(len(additional)))
	for _, rec := range answers {
		out = encodeRecord(out, rec)
	}
	for _, rec := range additional {
		out = encodeRecord(out, rec)
	}
	return out
}

func encodeRecord(out []byte, rec record) []byte {
	out = appendName(out, rec.name)
	var fixed [10]byte
	binary.BigEndian.PutUint16(fixed[0:2], rec.typ)
	binary.BigEndian.PutUint16(fixed[2:4], rec.class)
	binary.BigEndian.PutUint32(fixed[4:8], rec.ttl)
	rdata := make([]byte, 0, 256)
	switch rec.typ {
	case typePTR:
		rdata = appendName(rdata, rec.ptr)
	case typeSRV:
		var srv [6]byte
		binary.BigEndian.PutUint16(srv[0:2], 0) // priority
		binary.BigEndian.PutUint16(srv[2:4], 0) // weight
		binary.BigEndian.PutUint16(srv[4:6], rec.srvPort)
		rdata = append(rdata, srv[:]...)
		rdata = appendName(rdata, rec.target)
	case typeTXT:
		for _, entry := range rec.txt {
			b := []byte(entry)
			if len(b) > 255 {
				b = b[:255]
			}
			rdata = append(rdata, byte(len(b)))
			rdata = append(rdata, b...)
		}
		if len(rec.txt) == 0 {
			rdata = append(rdata, 0)
		}
	case typeA:
		if v4 := rec.ip.To4(); v4 != nil {
			rdata = append(rdata, v4...)
		} else {
			rdata = append(rdata, 0, 0, 0, 0)
		}
	}
	binary.BigEndian.PutUint16(fixed[8:10], uint16(len(rdata)))
	out = append(out, fixed[:]...)
	out = append(out, rdata...)
	return out
}

func appendName(out []byte, name string) []byte {
	trimmed := strings.TrimSuffix(strings.TrimSpace(name), ".")
	if trimmed != "" {
		for _, label := range strings.Split(trimmed, ".") {
			if len(label) > 63 {
				label = label[:63]
			}
			out = append(out, byte(len(label)))
			out = append(out, label...)
		}
	}
	return append(out, 0)
}

type question struct {
	name string
	typ  uint16
}

func parseQuery(msg []byte) (uint16, []question, bool) {
	if len(msg) < 12 {
		return 0, nil, false
	}
	id := binary.BigEndian.Uint16(msg[0:2])
	flags := binary.BigEndian.Uint16(msg[2:4])
	if flags&0x8000 != 0 { // response, ignore
		return 0, nil, false
	}
	qd := int(binary.BigEndian.Uint16(msg[4:6]))
	if qd <= 0 {
		return 0, nil, false
	}
	off := 12
	qs := make([]question, 0, qd)
	for i := 0; i < qd; i++ {
		name, next, err := readName(msg, off)
		if err != nil || next+4 > len(msg) {
			return 0, nil, false
		}
		typ := binary.BigEndian.Uint16(msg[next : next+2])
		off = next + 4
		qs = append(qs, question{name: name, typ: typ})
	}
	return id, qs, true
}

func readName(msg []byte, off int) (string, int, error) {
	var labels []string
	next := off
	jumped := false
	for hops := 0; hops < 128; hops++ {
		if off < 0 || off >= len(msg) {
			return "", 0, errors.New("mdns: name out of range")
		}
		l := int(msg[off])
		switch {
		case l == 0:
			off++
			if !jumped {
				next = off
			}
			return strings.Join(labels, ".") + ".", next, nil
		case l&0xC0 == 0xC0:
			if off+1 >= len(msg) {
				return "", 0, errors.New("mdns: truncated pointer")
			}
			ptr := int(binary.BigEndian.Uint16(msg[off:off+2]) & 0x3FFF)
			if !jumped {
				next = off + 2
				jumped = true
			}
			off = ptr
		case l&0xC0 != 0:
			return "", 0, errors.New("mdns: unsupported label type")
		default:
			if off+1+l > len(msg) {
				return "", 0, errors.New("mdns: truncated label")
			}
			labels = append(labels, string(msg[off+1:off+1+l]))
			off += 1 + l
			if !jumped {
				next = off
			}
		}
	}
	return "", 0, errors.New("mdns: too many compression pointers")
}

func setMulticastTTL(conn *net.UDPConn, ttl int) error {
	raw, err := conn.SyscallConn()
	if err != nil {
		return err
	}
	var setErr error
	if err := raw.Control(func(fd uintptr) {
		setErr = syscall.SetsockoptInt(int(fd), syscall.IPPROTO_IP, syscall.IP_MULTICAST_TTL, ttl)
	}); err != nil {
		return err
	}
	return setErr
}

func sanitizeLabel(raw string) string {
	var b strings.Builder
	for _, r := range strings.TrimSpace(raw) {
		switch {
		case r >= 'a' && r <= 'z', r >= 'A' && r <= 'Z', r >= '0' && r <= '9', r == '-', r == '_':
			b.WriteRune(r)
		case r == ' ' || r == '.':
			b.WriteRune('-')
		}
	}
	out := strings.Trim(b.String(), "-")
	if len(out) > 63 {
		out = out[:63]
	}
	return out
}

func localIPv4s() []net.IP {
	ifaces, err := net.Interfaces()
	if err != nil {
		return nil
	}
	var out []net.IP
	for _, ifi := range ifaces {
		if ifi.Flags&net.FlagUp == 0 || ifi.Flags&net.FlagLoopback != 0 {
			continue
		}
		name := strings.ToLower(ifi.Name)
		if strings.HasPrefix(name, "docker") || strings.HasPrefix(name, "br-") ||
			strings.HasPrefix(name, "veth") || strings.HasPrefix(name, "virbr") ||
			strings.HasPrefix(name, "cni") || strings.HasPrefix(name, "podman") ||
			strings.HasPrefix(name, "tailscale") || strings.HasPrefix(name, "wg") ||
			strings.HasPrefix(name, "tun") {
			// Container bridges and VPN overlays are not LAN addresses for phones.
			continue
		}
		addrs, err := ifi.Addrs()
		if err != nil {
			continue
		}
		for _, addr := range addrs {
			var ip net.IP
			switch v := addr.(type) {
			case *net.IPNet:
				ip = v.IP
			case *net.IPAddr:
				ip = v.IP
			}
			if !isLANAdvertisableIP(ifi.Name, ip) {
				continue
			}
			out = append(out, ip.To4())
		}
	}
	return out
}

// isLANAdvertisableIP excludes loopback, link-local, CGNAT/Tailscale
// (100.64.0.0/10) and VPN/container interface addresses from _familyai._tcp.
func isLANAdvertisableIP(ifaceName string, ip net.IP) bool {
	name := strings.ToLower(ifaceName)
	if strings.HasPrefix(name, "docker") || strings.HasPrefix(name, "br-") ||
		strings.HasPrefix(name, "veth") || strings.HasPrefix(name, "virbr") ||
		strings.HasPrefix(name, "cni") || strings.HasPrefix(name, "podman") ||
		strings.HasPrefix(name, "tailscale") || strings.HasPrefix(name, "wg") ||
		strings.HasPrefix(name, "tun") {
		return false
	}
	v4 := ip.To4()
	if v4 == nil || v4.IsLoopback() || v4.IsLinkLocalUnicast() {
		return false
	}
	// 100.64.0.0/10 carrier-grade NAT (also Tailscale's 100.64.0.0/10 range).
	if v4[0] == 100 && v4[1] >= 64 && v4[1] <= 127 {
		return false
	}
	return true
}
