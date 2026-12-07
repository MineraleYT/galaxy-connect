// udprelay runs on the Galaxy Tab (pushed with adb) and turns length-framed
// datagrams received over TCP into UDP packets for the local Second screen
// player. It lets the Mac send Miracast video over the USB cable
// (adb forward) instead of Wi-Fi. Development transport only.
//
// Frame: [length:2, big-endian][datagram].
package main

import (
	"encoding/binary"
	"flag"
	"io"
	"log"
	"net"
)

func main() {
	listen := flag.String("listen", "127.0.0.1:19002", "TCP address to accept the Mac on")
	target := flag.String("target", "127.0.0.1:19000", "UDP address of the player")
	flag.Parse()

	ln, err := net.Listen("tcp", *listen)
	if err != nil {
		log.Fatal(err)
	}
	for {
		conn, err := ln.Accept()
		if err != nil {
			log.Fatal(err)
		}
		go relay(conn, *target)
	}
}

func relay(conn net.Conn, target string) {
	defer conn.Close()
	if tcp, ok := conn.(*net.TCPConn); ok {
		tcp.SetNoDelay(true)
	}
	udp, err := net.Dial("udp", target)
	if err != nil {
		log.Print(err)
		return
	}
	defer udp.Close()
	header := make([]byte, 2)
	buffer := make([]byte, 65535)
	for {
		if _, err := io.ReadFull(conn, header); err != nil {
			return
		}
		size := int(binary.BigEndian.Uint16(header))
		if _, err := io.ReadFull(conn, buffer[:size]); err != nil {
			return
		}
		udp.Write(buffer[:size])
	}
}
