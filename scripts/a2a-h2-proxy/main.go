// a2a-h2-proxy fronts an a2a gateway (romar's, or A2AFullPathTests' fake) with TLS and HTTP/2 on loopback, the shape
// of the live path (#1729: the gateway sits behind TLS that negotiates h2). Test-only, standard library only.
//
//	a2a-h2-proxy -upstream http://127.0.0.1:PORT -listen 127.0.0.1:0 -cert-out FILE -ready-out FILE -control 127.0.0.1:0
//
// It writes its self-signed certificate (PEM) to -cert-out, so the test can trust exactly that certificate, and
// "<tls port> <control port>" to -ready-out once it listens. The control port takes:
//
//	POST /stall-inbox    every inbox stream open now stops moving bytes, ending nothing: a dead STREAM on a live h2
//	                     connection, while the heartbeats and any later inbox stream flow on the same connection
//	POST /release-inbox  bytes move again
package main

import (
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/tls"
	"crypto/x509"
	"crypto/x509/pkix"
	"encoding/pem"
	"flag"
	"fmt"
	"io"
	"log"
	"math/big"
	"net"
	"net/http"
	"net/http/httputil"
	"net/url"
	"os"
	"strings"
	"sync"
	"time"
)

// stall holds inbox streams' bytes. A stall applies to the streams open when it was set, never to later ones, so a
// client that gives up on a dead stream and opens another on the same connection gets a live one.
type stall struct {
	mu          sync.Mutex
	lastID      int64
	stallBefore int64 // streams with an id at or below this are stalled; 0 is none
}

func (s *stall) open() int64 { s.mu.Lock(); defer s.mu.Unlock(); s.lastID++; return s.lastID }
func (s *stall) stallOpen()  { s.mu.Lock(); s.stallBefore = s.lastID; s.mu.Unlock() }
func (s *stall) release()    { s.mu.Lock(); s.stallBefore = 0; s.mu.Unlock() }
func (s *stall) stalled(id int64) bool {
	s.mu.Lock()
	defer s.mu.Unlock()
	return id <= s.stallBefore
}

// wait blocks while stream id is stalled, and returns false if the request ended meanwhile.
func (s *stall) wait(id int64, done <-chan struct{}) bool {
	for s.stalled(id) {
		select {
		case <-done:
			return false
		case <-time.After(20 * time.Millisecond):
		}
	}
	return true
}

// stallingBody holds an inbox response's bytes while its stream is stalled.
type stallingBody struct {
	io.ReadCloser
	s    *stall
	id   int64
	done <-chan struct{}
}

func (b stallingBody) Read(p []byte) (int, error) {
	if !b.s.wait(b.id, b.done) {
		return 0, io.EOF
	}
	n, err := b.ReadCloser.Read(p)
	// Bytes read while the stall came on are held too.
	if n > 0 && !b.s.wait(b.id, b.done) {
		return 0, io.EOF
	}
	return n, err
}

func main() {
	upstream := flag.String("upstream", "", "the gateway's http base URL")
	listen := flag.String("listen", "127.0.0.1:0", "TLS listen address")
	control := flag.String("control", "127.0.0.1:0", "control listen address (plain http)")
	certOut := flag.String("cert-out", "", "where to write the certificate (PEM)")
	readyOut := flag.String("ready-out", "", "where to write \"<tls port> <control port>\" once listening")
	flag.Parse()

	target, err := url.Parse(*upstream)
	if err != nil || target.Host == "" {
		log.Fatalf("bad -upstream %q", *upstream)
	}
	cert, pemBytes := selfSigned()
	if err := os.WriteFile(*certOut, pemBytes, 0o600); err != nil {
		log.Fatalf("write cert: %v", err)
	}

	inbox := &stall{}
	proxy := httputil.NewSingleHostReverseProxy(target)
	proxy.FlushInterval = -1 // an event stream goes through as it arrives
	proxy.ModifyResponse = func(r *http.Response) error {
		if strings.HasSuffix(r.Request.URL.Path, "/v1/agents/iris/inbox") && r.Request.Method == http.MethodGet {
			r.Body = stallingBody{ReadCloser: r.Body, s: inbox, id: inbox.open(), done: r.Request.Context().Done()}
		}
		return nil
	}

	ln, err := net.Listen("tcp", *listen)
	if err != nil {
		log.Fatalf("listen: %v", err)
	}
	srv := &http.Server{Handler: proxy, TLSConfig: &tls.Config{Certificates: []tls.Certificate{cert}, NextProtos: []string{"h2", "http/1.1"}}}
	go func() { log.Fatal(srv.ServeTLS(ln, "", "")) }()

	cl, err := net.Listen("tcp", *control)
	if err != nil {
		log.Fatalf("control listen: %v", err)
	}
	mux := http.NewServeMux()
	mux.HandleFunc("/stall-inbox", func(w http.ResponseWriter, _ *http.Request) { inbox.stallOpen() })
	mux.HandleFunc("/release-inbox", func(w http.ResponseWriter, _ *http.Request) { inbox.release() })
	go func() { log.Fatal(http.Serve(cl, mux)) }()

	ready := fmt.Sprintf("%d %d\n", ln.Addr().(*net.TCPAddr).Port, cl.Addr().(*net.TCPAddr).Port)
	if err := os.WriteFile(*readyOut, []byte(ready), 0o600); err != nil {
		log.Fatalf("write ready: %v", err)
	}
	select {}
}

// selfSigned makes a short-lived certificate for 127.0.0.1 only.
func selfSigned() (tls.Certificate, []byte) {
	key, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		log.Fatal(err)
	}
	tmpl := &x509.Certificate{
		SerialNumber: big.NewInt(time.Now().UnixNano()),
		Subject:      pkix.Name{CommonName: "127.0.0.1"},
		NotBefore:    time.Now().Add(-time.Hour),
		NotAfter:     time.Now().Add(24 * time.Hour),
		IPAddresses:  []net.IP{net.ParseIP("127.0.0.1")},
		KeyUsage:     x509.KeyUsageDigitalSignature,
		ExtKeyUsage:  []x509.ExtKeyUsage{x509.ExtKeyUsageServerAuth},
	}
	der, err := x509.CreateCertificate(rand.Reader, tmpl, tmpl, &key.PublicKey, key)
	if err != nil {
		log.Fatal(err)
	}
	keyDER, _ := x509.MarshalECPrivateKey(key)
	certPEM := pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: der})
	keyPEM := pem.EncodeToMemory(&pem.Block{Type: "EC PRIVATE KEY", Bytes: keyDER})
	cert, err := tls.X509KeyPair(certPEM, keyPEM)
	if err != nil {
		log.Fatal(err)
	}
	return cert, certPEM
}
