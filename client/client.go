// Test client that sends requests via HTTP/1.1 and HTTP/2 (h2c),
// then prints per-pod request distribution for each protocol.
package main

import (
	"context"
	"crypto/tls"
	"fmt"
	"io"
	"net"
	"net/http"
	"os"
	"sort"
	"strconv"
	"strings"
	"sync"
	"time"

	"golang.org/x/net/http2"
)

func main() {
	target := os.Getenv("TARGET_URL")
	if target == "" {
		target = "http://backend-svc:8080/"
	}

	numRequests := 100
	if n, err := strconv.Atoi(os.Getenv("NUM_REQUESTS")); err == nil && n > 0 {
		numRequests = n
	}

	h1MaxIdleConnsPerHost := 20
	if v := os.Getenv("H1_MAX_IDLE_CONNS_PER_HOST"); v != "" {
		if n, err := strconv.Atoi(v); err == nil && n > 0 {
			h1MaxIdleConnsPerHost = n
		}
	}

	h1KeepAlive := false
	if v := os.Getenv("H1_KEEPALIVE"); v != "" {
		if b, err := strconv.ParseBool(v); err == nil {
			h1KeepAlive = b
		}
	}

	concurrency := 1
	if c, err := strconv.Atoi(os.Getenv("CONCURRENCY")); err == nil && c > 0 {
		concurrency = c
	}

	fmt.Println("============================================================")
	fmt.Println("  HTTP/2 vs HTTP/1.1 Load Balancing Test")
	fmt.Println("============================================================")
	fmt.Printf("  Target:   %s\n", target)
	fmt.Printf("  Requests: %d per protocol\n", numRequests)
	fmt.Printf("  Workers:  %d\n", concurrency)
	fmt.Printf("  H1 Keep-Alive: %t\n", h1KeepAlive)
	fmt.Printf("  H1 MaxIdleConnsPerHost: %d\n", h1MaxIdleConnsPerHost)
	fmt.Println("============================================================")
	fmt.Println()

	// ── Test 1: HTTP/1.1 with configurable connection reuse ──
	if h1KeepAlive {
		fmt.Println("▶ Test 1: HTTP/1.1 (keep-alive enabled)")
		fmt.Println("  → Connections may be reused, so backend stickiness can appear")
	} else {
		fmt.Println("▶ Test 1: HTTP/1.1 (keep-alive disabled)")
		fmt.Println("  → New TCP connections increase L4 backend reselection chances")
	}
	fmt.Println()
	h1Results := runTest(target, numRequests, concurrency, func() *http.Client {
		return newHTTP11Client(h1KeepAlive, h1MaxIdleConnsPerHost)
	})
	printResults(h1Results, numRequests)
	fmt.Println()

	// ── Test 2: HTTP/2 with single persistent connection ──
	fmt.Println("▶ Test 2: HTTP/2 (single TCP connection, multiplexed streams)")
	fmt.Println("  → L4 LB selects a backend once; all streams go to same pod")
	fmt.Println()
	h2Results := runTest(target, numRequests, concurrency, newHTTP2Client)
	printResults(h2Results, numRequests)

	fmt.Println("============================================================")
}

// newHTTP11Client returns a client that forces HTTP/1.1 semantics.
func newHTTP11Client(keepAlive bool, maxIdleConnsPerHost int) *http.Client {
	return &http.Client{
		Transport: &http.Transport{
			ForceAttemptHTTP2:   false,
			DisableKeepAlives:   !keepAlive,
			MaxIdleConnsPerHost: maxIdleConnsPerHost,
			DialContext: (&net.Dialer{
				Timeout: 5 * time.Second,
			}).DialContext,
		},
		Timeout: 10 * time.Second,
	}
}

// newHTTP2Client returns a single client that reuses one HTTP/2 connection (h2c).
func newHTTP2Client() *http.Client {
	return &http.Client{
		Transport: &http2.Transport{
			AllowHTTP: true,
			DialTLSContext: func(ctx context.Context, network, addr string, _ *tls.Config) (net.Conn, error) {
				// h2c: plain TCP connection (no TLS)
				return (&net.Dialer{Timeout: 5 * time.Second}).DialContext(ctx, network, addr)
			},
		},
		Timeout: 10 * time.Second,
	}
}

func runTest(url string, n int, concurrency int, clientFactory func() *http.Client) map[string]int {
	results := make(map[string]int)
	if concurrency < 1 {
		concurrency = 1
	}

	client := clientFactory()
	jobs := make(chan int)
	var mu sync.Mutex
	var wg sync.WaitGroup

	worker := func() {
		defer wg.Done()
		for i := range jobs {
			// For HTTP/1.1, connections may be reused via keep-alive.
			// For HTTP/2, a single conn is reused with multiplexed streams.
			resp, err := client.Get(url)
			if err != nil {
				fmt.Printf("    request %d error: %v\n", i+1, err)
				mu.Lock()
				results["REQUEST_ERROR"]++
				mu.Unlock()
				continue
			}

			if resp.StatusCode != http.StatusOK {
				_ = resp.Body.Close()
				mu.Lock()
				results[fmt.Sprintf("HTTP_%d", resp.StatusCode)]++
				mu.Unlock()
				continue
			}

			body, readErr := io.ReadAll(resp.Body)
			_ = resp.Body.Close()
			if readErr != nil {
				fmt.Printf("    request %d read error: %v\n", i+1, readErr)
				mu.Lock()
				results["READ_ERROR"]++
				mu.Unlock()
				continue
			}

			pod := extractPod(string(body))
			mu.Lock()
			results[pod]++
			mu.Unlock()
		}
	}

	for w := 0; w < concurrency; w++ {
		wg.Add(1)
		go worker()
	}

	for i := 0; i < n; i++ {
		jobs <- i
	}
	close(jobs)
	wg.Wait()

	return results
}

func extractPod(body string) string {
	// response format: "pod=<name> proto=... request=..."
	for _, part := range strings.Fields(body) {
		if strings.HasPrefix(part, "pod=") {
			return strings.TrimPrefix(part, "pod=")
		}
	}
	return "unknown"
}

func printResults(results map[string]int, total int) {
	// Sort pods by name for consistent output
	pods := make([]string, 0, len(results))
	for pod := range results {
		pods = append(pods, pod)
	}
	sort.Strings(pods)

	maxCount := 0
	for _, count := range results {
		if count > maxCount {
			maxCount = count
		}
	}

	barWidth := 50
	for _, pod := range pods {
		count := results[pod]
		barLen := 0
		if maxCount > 0 {
			barLen = (count * barWidth) / maxCount
		}
		bar := strings.Repeat("█", barLen)
		pct := float64(count) / float64(total) * 100
		fmt.Printf("    %-40s %s %d (%.0f%%)\n", pod, bar, count, pct)
	}
}
