package main

// S23: the relay listens on the tablet's 127.0.0.1, where every app with the
// INTERNET permission can reach it, and the Mac end (adb forward) is open to
// every local process. These tests run the real binary on 127.0.0.1 only and
// state how it should behave.
//
// Run: cd tools/udprelay && go test -v .

import (
	"fmt"
	"io"
	"net"
	"os"
	"os/exec"
	"path/filepath"
	"testing"
	"time"
)

// startRelay builds the relay and runs it with at most `fds` open files,
// listening on a free loopback port and relaying to a UDP socket it returns.
func startRelay(t *testing.T, fds int) (addr string, sink *net.UDPConn, proc *exec.Cmd) {
	t.Helper()
	bin := filepath.Join(t.TempDir(), "udprelay")
	if out, err := exec.Command("go", "build", "-o", bin, ".").CombinedOutput(); err != nil {
		t.Fatalf("build: %v\n%s", err, out)
	}
	sink, err := net.ListenUDP("udp", &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1)})
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { sink.Close() })
	probe, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	addr = probe.Addr().String()
	probe.Close()
	// `ulimit -n` lowers soft and hard limits, so the Go runtime cannot raise it back.
	script := fmt.Sprintf(`ulimit -n %d; exec "$0" -listen %s -target %s`, fds, addr, sink.LocalAddr())
	proc = exec.Command("/bin/sh", "-c", script, bin)
	proc.Stderr = os.Stderr
	if err := proc.Start(); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { proc.Process.Kill(); proc.Wait() })
	for i := 0; i < 100; i++ {
		if c, err := net.Dial("tcp", addr); err == nil {
			c.Close()
			return addr, sink, proc
		}
		time.Sleep(20 * time.Millisecond)
	}
	t.Fatal("relay did not start")
	return
}

func send(t *testing.T, c net.Conn, payload string) {
	t.Helper()
	frame := append([]byte{byte(len(payload) >> 8), byte(len(payload))}, payload...)
	if _, err := c.Write(frame); err != nil {
		t.Fatal(err)
	}
}

func receive(sink *net.UDPConn, wait time.Duration) (string, bool) {
	sink.SetReadDeadline(time.Now().Add(wait))
	buf := make([]byte, 65535)
	n, _, err := sink.ReadFrom(buf)
	return string(buf[:n]), err == nil
}

// Any local client can open connections until the relay runs out of file
// descriptors; Accept then fails and log.Fatal ends the relay for good, so
// the Mac's video stream dies with it.
func TestS23RelaySurvivesTooManyConnections(t *testing.T) {
	addr, sink, proc := startRelay(t, 64)
	exited := make(chan error, 1)
	go func() { exited <- proc.Wait() }()

	var flood []net.Conn
	for i := 0; i < 100; i++ {
		c, err := net.DialTimeout("tcp", addr, time.Second)
		if err != nil {
			break
		}
		flood = append(flood, c)
	}
	select {
	case err := <-exited:
		for _, c := range flood {
			c.Close()
		}
		t.Fatalf("relay exited after %d idle connections from an unauthenticated client: %v", len(flood), err)
	case <-time.After(2 * time.Second):
	}
	for _, c := range flood {
		c.Close()
	}
	mac, err := net.Dial("tcp", addr)
	if err != nil {
		t.Fatalf("relay no longer accepts the Mac: %v", err)
	}
	defer mac.Close()
	send(t, mac, "video")
	if got, ok := receive(sink, 2*time.Second); !ok || got != "video" {
		t.Fatalf("relay no longer forwards after the flood (got %q)", got)
	}
}

// A connection that never sends a byte is kept (with its goroutine, UDP
// socket and 64 KB buffer) forever: there is no read deadline.
func TestS23RelayDropsIdleConnections(t *testing.T) {
	addr, _, _ := startRelay(t, 256)
	c, err := net.Dial("tcp", addr)
	if err != nil {
		t.Fatal(err)
	}
	defer c.Close()
	c.SetReadDeadline(time.Now().Add(15 * time.Second))
	if _, err := c.Read(make([]byte, 1)); err != io.EOF {
		t.Fatalf("idle connection still open after 15 s (read: %v)", err)
	}
}

// While the Mac streams, a second, unauthenticated client is accepted too and
// its datagrams reach the player interleaved with the real video.
func TestS23RelayServesOnlyOneClient(t *testing.T) {
	addr, sink, _ := startRelay(t, 256)
	mac, err := net.Dial("tcp", addr)
	if err != nil {
		t.Fatal(err)
	}
	defer mac.Close()
	send(t, mac, "mac")
	if got, ok := receive(sink, 2*time.Second); !ok || got != "mac" {
		t.Fatalf("relay does not forward the first client (got %q)", got)
	}
	intruder, err := net.Dial("tcp", addr)
	if err != nil {
		return
	}
	defer intruder.Close()
	send(t, intruder, "injected")
	if got, ok := receive(sink, time.Second); ok {
		t.Fatalf("second client's datagram reached the player: %q", got)
	}
}
