package mdns

import (
	"encoding/binary"
	"net"
	"strings"
	"testing"
)

func queryPacket(id uint16, name string, qtype uint16) []byte {
	out := make([]byte, 12)
	binary.BigEndian.PutUint16(out[0:2], id)
	binary.BigEndian.PutUint16(out[4:6], 1)
	out = appendName(out, name)
	var tail [4]byte
	binary.BigEndian.PutUint16(tail[0:2], qtype)
	binary.BigEndian.PutUint16(tail[2:4], classIN)
	return append(out, tail[:]...)
}

func TestPTRQueryReturnsServiceRecords(t *testing.T) {
	r, err := New(Config{
		Instance:    "family-hub",
		ServiceType: "_familyai._tcp",
		Port:        8090,
		IPs:         []net.IP{net.IPv4(192, 168, 1, 20)},
		TXT:         []string{"path=/healthz"},
	})
	if err != nil {
		t.Fatal(err)
	}
	if got, want := r.ServiceFQDN(), "_familyai._tcp.local."; got != want {
		t.Fatalf("service fqdn = %q, want %q", got, want)
	}
	resp := r.HandleQuery(queryPacket(0x1234, "_familyai._tcp.local.", typePTR), false)
	if len(resp) == 0 {
		t.Fatal("expected a response packet")
	}
	if id := binary.BigEndian.Uint16(resp[0:2]); id != 0x1234 {
		t.Fatalf("response id = %#x, want 0x1234", id)
	}
	if flags := binary.BigEndian.Uint16(resp[2:4]); flags != 0x8400 {
		t.Fatalf("response flags = %#x, want 0x8400", flags)
	}
	if an := binary.BigEndian.Uint16(resp[6:8]); an != 1 {
		t.Fatalf("answers = %d, want 1 PTR", an)
	}
	if ar := binary.BigEndian.Uint16(resp[10:12]); ar != 3 {
		t.Fatalf("additional = %d, want 3 (SRV, TXT, A)", ar)
	}
	// SRV port 8090 little-endian: 0x1f9a.
	if !strings.Contains(string(resp), string([]byte{0x1f, 0x9a})) {
		t.Fatalf("response is missing SRV port 8090")
	}
	// A record 192.168.1.20.
	if !strings.Contains(string(resp), string([]byte{192, 168, 1, 20})) {
		t.Fatalf("response is missing A record 192.168.1.20")
	}
}

func TestSRVQueryAndUnrelatedQuery(t *testing.T) {
	r, err := New(Config{Instance: "family-hub", ServiceType: "_familyai._tcp", Port: 8090, IPs: []net.IP{net.IPv4(10, 0, 0, 5)}})
	if err != nil {
		t.Fatal(err)
	}
	resp := r.HandleQuery(queryPacket(7, r.InstanceFQDN(), typeSRV), false)
	if len(resp) == 0 {
		t.Fatal("expected SRV response")
	}
	if an := binary.BigEndian.Uint16(resp[6:8]); an != 2 {
		t.Fatalf("answers = %d, want 2 (SRV, TXT)", an)
	}
	if ar := binary.BigEndian.Uint16(resp[10:12]); ar != 1 {
		t.Fatalf("additional = %d, want 1 (A)", ar)
	}
	if resp := r.HandleQuery(queryPacket(8, "_other._tcp.local.", typePTR), false); len(resp) != 0 {
		t.Fatalf("unrelated query should be ignored, got %d bytes", len(resp))
	}
	// Responses (QR bit set) are never answered.
	ann := r.HandleQuery(nil, true)
	if len(ann) == 0 {
		t.Fatal("announcement should not be empty")
	}
	if resp := r.HandleQuery(ann, false); len(resp) != 0 {
		t.Fatal("mDNS response packet must not trigger another response")
	}
}

func TestServiceEnumerationAndValidation(t *testing.T) {
	r, err := New(Config{Instance: "family-hub", ServiceType: "_familyai._tcp", Port: 8090})
	if err != nil {
		t.Fatal(err)
	}
	resp := r.HandleQuery(queryPacket(9, "_services._dns-sd._udp.local.", typePTR), false)
	if len(resp) == 0 || binary.BigEndian.Uint16(resp[6:8]) != 1 {
		t.Fatalf("expected one service enumeration PTR")
	}
	if _, err := New(Config{Instance: "family-hub", ServiceType: "_familyai._tcp", Port: 0}); err == nil {
		t.Fatal("port 0 must be rejected")
	}
}

func TestLANAdvertisableIPFiltersVPNAndCGNAT(t *testing.T) {
	cases := []struct {
		iface string
		ip    string
		ok    bool
	}{
		{"eth0", "192.168.1.20", true},
		{"eth0", "100.128.0.1", true},
		{"eth0", "100.64.0.1", false},
		{"eth0", "100.127.255.254", false},
		{"tailscale0", "100.100.1.2", false},
		{"wg0", "10.0.0.2", false},
		{"tun0", "10.8.0.2", false},
		{"docker0", "172.17.0.1", false},
		{"eth0", "127.0.0.1", false},
		{"eth0", "169.254.1.2", false},
		{"eth0", "fd00::1", false},
	}
	for _, tc := range cases {
		ip := net.ParseIP(tc.ip)
		if got := isLANAdvertisableIP(tc.iface, ip); got != tc.ok {
			t.Errorf("isLANAdvertisableIP(%q, %s) = %v, want %v", tc.iface, tc.ip, got, tc.ok)
		}
	}
}
