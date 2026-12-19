package main

import "testing"

func TestCandidateKinds(t *testing.T) {
	sdp := "v=0\r\n" +
		"a=candidate:1 1 udp 2122260223 abcd.local 54321 typ host generation 0\r\n" +
		"a=candidate:2 1 udp 2122260223 192.168.1.10 54322 typ host\r\n" +
		"a=candidate:3 1 udp 1686052607 1.2.3.4 6000 typ srflx raddr 0.0.0.0 rport 0\r\n" +
		"a=candidate:4 1 udp 41885439 5.6.7.8 50000 typ relay raddr 1.2.3.4 rport 6000\r\n"
	if got := candidateKinds(sdp); got != "host 2, srflx 1, relay 1" {
		t.Fatalf("candidateKinds = %q", got)
	}
	if got := candidateKinds("v=0\r\n"); got != "none" {
		t.Fatalf("no candidates = %q", got)
	}
}
