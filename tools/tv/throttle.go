package main

import (
	"io"
	"net"
	"net/http"
	"os"
	"strings"
	"sync"
	"time"
)

// throttle serves input, a URL fetched with ffmpeg's headers argument
// ("-headers", "Name: value\r\n...") or a local file, on a local URL at
// most rate bytes/s in total, with range requests, and returns that URL and
// a func that stops serving it.
func throttle(input string, headers []string, rate int64) (string, func(), error) {
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		return "", nil, err
	}
	l := &limiter{rate: rate}
	srv := &http.Server{Handler: http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if !strings.HasPrefix(input, "http://") && !strings.HasPrefix(input, "https://") {
			f, err := os.Open(input)
			if err != nil {
				http.Error(w, err.Error(), http.StatusInternalServerError)
				return
			}
			defer f.Close()
			http.ServeContent(w, r, "", time.Time{}, limitedFile{f, l})
			return
		}
		req, err := http.NewRequestWithContext(r.Context(), r.Method, input, nil)
		if err != nil {
			http.Error(w, err.Error(), http.StatusInternalServerError)
			return
		}
		for i := 1; i < len(headers); i += 2 {
			for _, line := range strings.Split(headers[i], "\r\n") {
				if name, value, ok := strings.Cut(line, ": "); ok {
					req.Header.Add(name, value)
				}
			}
		}
		for _, h := range []string{"Range", "If-Range"} {
			if v := r.Header.Get(h); v != "" {
				req.Header.Set(h, v)
			}
		}
		resp, err := http.DefaultClient.Do(req)
		if err != nil {
			http.Error(w, err.Error(), http.StatusBadGateway)
			return
		}
		defer resp.Body.Close()
		for _, h := range []string{"Content-Type", "Content-Length", "Content-Range", "Accept-Ranges"} {
			if v := resp.Header.Get(h); v != "" {
				w.Header().Set(h, v)
			}
		}
		w.WriteHeader(resp.StatusCode)
		io.Copy(w, limitedReader{resp.Body, l})
	})}
	go srv.Serve(ln)
	return "http://" + ln.Addr().String() + "/", func() { srv.Close() }, nil
}

// limiter paces reads to rate bytes/s, with at most a second of burst.
type limiter struct {
	mu   sync.Mutex
	rate int64
	next time.Time
}

func (l *limiter) wait(n int) {
	l.mu.Lock()
	now := time.Now()
	if l.next.Before(now.Add(-time.Second)) {
		l.next = now.Add(-time.Second)
	}
	l.next = l.next.Add(time.Duration(int64(n) * int64(time.Second) / l.rate))
	due := l.next
	l.mu.Unlock()
	time.Sleep(time.Until(due))
}

type limitedReader struct {
	r io.Reader
	l *limiter
}

func (r limitedReader) Read(p []byte) (int, error) {
	n, err := r.r.Read(p)
	r.l.wait(n)
	return n, err
}

// limitedFile is no *os.File on purpose: net/http would send that with
// sendfile and skip Read
type limitedFile struct {
	f *os.File
	l *limiter
}

func (f limitedFile) Read(p []byte) (int, error) {
	n, err := f.f.Read(p)
	f.l.wait(n)
	return n, err
}

func (f limitedFile) Seek(offset int64, whence int) (int64, error) {
	return f.f.Seek(offset, whence)
}
