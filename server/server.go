// h2c (HTTP/2 cleartext) backend server.
// Responds with pod name, protocol, and request count for each request.
package main

import (
	"fmt"
	"log"
	"net/http"
	"os"
	"sync/atomic"

	"golang.org/x/net/http2"
	"golang.org/x/net/http2/h2c"
)

var requestCount uint64

func main() {
	hostname, _ := os.Hostname()

	http.HandleFunc("/", func(w http.ResponseWriter, r *http.Request) {
		count := atomic.AddUint64(&requestCount, 1)
		proto := r.Proto
		w.Header().Set("X-Backend-Pod", hostname)
		w.Header().Set("Content-Type", "text/plain")
		fmt.Fprintf(w, "pod=%s proto=%s request=%d\n", hostname, proto, count)
		log.Printf("[%s] %s %s from %s (proto=%s, count=%d)",
			hostname, r.Method, r.URL.Path, r.RemoteAddr, proto, count)
	})

	http.HandleFunc("/health", func(w http.ResponseWriter, r *http.Request) {
		w.WriteHeader(http.StatusOK)
		fmt.Fprint(w, "ok")
	})

	h2s := &http2.Server{}

	server := &http.Server{
		Addr:    ":8080",
		Handler: h2c.NewHandler(http.DefaultServeMux, h2s),
	}

	log.Printf("Starting server on :8080 (hostname=%s)", hostname)
	if err := server.ListenAndServe(); err != nil {
		log.Fatalf("Failed to start server: %v", err)
	}
}
