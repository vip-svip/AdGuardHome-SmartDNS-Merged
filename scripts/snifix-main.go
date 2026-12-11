// snifix MITM 版
// 客户端 ClientHello（SNI=raw.githubusercontent.com）由本进程做 TLS server 终结，
// 用本地 CA 签发的 leaf 证书回应；随后本进程再用 SNI=objects.githubusercontent.com
// 去和真实服务器握手，HTTP 层原样透传（Host 头仍是 raw）。
//
// 为什么不能再改 SNI：TLS1.3 的 handshake secret 由整条 ClientHello 的 transcript hash
// 派生，中间人改动 ClientHello 字节，客户端与服务器算出的密钥必然不同，落地就是
// TLS alert bad_record_mac / BAD_DECRYPT（v18/v19 实测）。
package main

import (
	"crypto/tls"
	"fmt"
	"io"
	"log"
	"net"
	"os"
	"syscall"
	"time"
	"unsafe"
)

var logger *log.Logger

func logf(f string, a ...any) { logger.Printf(f, a...) }

const listenAddr = "0.0.0.0:8443"

var (
	leafCert  tls.Certificate
	serverSNI = "objects.githubusercontent.com"
	caDir     = "/data/adb/agh/ca"
)

func originalDst(c *net.TCPConn) (string, error) {
	raw, err := c.SyscallConn()
	if err != nil {
		return "", err
	}
	var sa syscall.RawSockaddrInet4
	outLen := uint32(unsafe.Sizeof(sa))
	var errno syscall.Errno
	err = raw.Control(func(fd uintptr) {
		_, _, errno = syscall.Syscall6(
			syscall.SYS_GETSOCKOPT, fd,
			syscall.SOL_IP, 80, // SO_ORIGINAL_DST
			uintptr(unsafe.Pointer(&sa)),
			uintptr(unsafe.Pointer(&outLen)), 0,
		)
	})
	if err != nil {
		return "", err
	}
	if errno != 0 {
		return "", errno
	}
	port := int(sa.Port>>8) | int(sa.Port&0xff)<<8
	ip := net.IPv4(sa.Addr[0], sa.Addr[1], sa.Addr[2], sa.Addr[3])
	return fmt.Sprintf("%s:%d", ip.String(), port), nil
}

func handle(c *net.TCPConn) {
	defer c.Close()
	peer := c.RemoteAddr().String()
	dst, err := originalDst(c)
	if err != nil {
		logf("[%s] originalDst FAIL: %v", peer, err)
		return
	}
	if h, p, e := net.SplitHostPort(dst); e == nil {
		if ip := net.ParseIP(h); ip != nil && ip.IsLoopback() {
			logf("[%s] REFUSE loopback dst=%s", peer, dst)
			return
		}
		if p == "8443" {
			logf("[%s] REFUSE self-port dst=%s", peer, dst)
			return
		}
	}
	logf("[%s] -> %s", peer, dst)

	srv := tls.Server(c, &tls.Config{
		Certificates: []tls.Certificate{leafCert},
		NextProtos:   []string{"http/1.1"},
		MinVersion:   tls.VersionTLS12,
	})
	_ = c.SetDeadline(time.Now().Add(15 * time.Second))
	if err := srv.Handshake(); err != nil {
		logf("[%s] srv handshake: %v", peer, err)
		return
	}
	_ = c.SetDeadline(time.Time{})
	logf("[%s] srv handshake ok sni=%q", peer, srv.ConnectionState().ServerName)

	cli, err := tls.Dial("tcp", dst, &tls.Config{
		ServerName: serverSNI,
		NextProtos: []string{"http/1.1"},
		MinVersion: tls.VersionTLS12,
		// Go 静态编译在 Android 上拿不到系统 CA（SystemCertPool 返回 nil），
		// 对端是 GitHub 官方 CDN，跳过证书校验只影响本机到 CDN 这一段。
		InsecureSkipVerify: true,
	})
	if err != nil {
		logf("[%s] cli dial %s: %v", peer, dst, err)
		return
	}
	defer cli.Close()
	logf("[%s] cli handshake ok sni=%s alpn=%q", peer, serverSNI, cli.ConnectionState().NegotiatedProtocol)

	done := make(chan struct{}, 2)
	go func() { io.Copy(cli, srv); done <- struct{}{} }()
	go func() { io.Copy(srv, cli); done <- struct{}{} }()
	<-done
	logf("[%s] closed", peer)
}

func main() {
	logger = log.New(os.Stdout, "", log.LstdFlags|log.Lmicroseconds)

	if len(os.Args) > 1 {
		caDir = os.Args[1]
	}
	crt, err := tls.LoadX509KeyPair(caDir+"/leaf.crt", caDir+"/leaf.key")
	if err != nil {
		fmt.Fprintf(os.Stderr, "load leaf: %v\n", err)
		os.Exit(1)
	}
	leafCert = crt
	logf("=== snifix MITM up on %s (leaf from %s) ===", listenAddr, caDir)

	ln, err := net.Listen("tcp", listenAddr)
	if err != nil {
		logf("listen %s FAIL: %v", listenAddr, err)
		os.Exit(1)
	}
	for {
		conn, err := ln.Accept()
		if err != nil {
			logf("accept: %v", err)
			continue
		}
		go handle(conn.(*net.TCPConn))
	}
}