package main

import (
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"net/url"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"sync"
	"testing"
)

type client struct {
	t   *testing.T
	url string
	dir string
}

func newClient(t *testing.T) *client {
	t.Helper()
	dir := t.TempDir()
	return serve(t, dir, map[string]string{"wiki": "http://wiki.r"})
}

func open(t *testing.T, dir string, fixed map[string]string) *server {
	t.Helper()
	root, err := os.OpenRoot(dir)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { root.Close() })
	return &server{root: root, fixed: fixed, max: 100}
}

func serve(t *testing.T, dir string, fixed map[string]string) *client {
	t.Helper()
	srv := httptest.NewServer(handler(open(t, dir, fixed)))
	t.Cleanup(srv.Close)
	return &client{t, srv.URL, dir}
}

// do returns the status, the Location and the body, without following
// redirects.
func (c *client) do(method, path, body string, headers ...string) (int, string, string) {
	c.t.Helper()
	req, err := http.NewRequest(method, c.url+path, strings.NewReader(body))
	if err != nil {
		c.t.Fatal(err)
	}
	for i := 0; i < len(headers); i += 2 {
		req.Header.Set(headers[i], headers[i+1])
	}
	if body != "" {
		req.Header.Set("Content-Type", "application/x-www-form-urlencoded")
	}
	resp, err := http.DefaultTransport.RoundTrip(req)
	if err != nil {
		c.t.Fatal(err)
	}
	defer resp.Body.Close()
	data, err := io.ReadAll(resp.Body)
	if err != nil {
		c.t.Fatal(err)
	}
	return resp.StatusCode, resp.Header.Get("Location"), string(data)
}

func (c *client) wantRedirect(path, want string) {
	c.t.Helper()
	if status, location, _ := c.do("GET", path, ""); status != http.StatusFound || location != want {
		c.t.Errorf("GET %s = %d %q, want 302 %q", path, status, location, want)
	}
}

func (c *client) wantStatus(method, path, body string, want int) string {
	c.t.Helper()
	status, _, text := c.do(method, path, body)
	if status != want {
		c.t.Errorf("%s %s %q = %d %q, want %d", method, path, body, status, text, want)
	}
	return text
}

func TestRedirect(t *testing.T) {
	c := newClient(t)
	c.wantRedirect("/wiki", "http://wiki.r")
	c.wantRedirect("/wiki/", "http://wiki.r/")
	c.wantRedirect("/wiki/Foo/Bar?x=1", "http://wiki.r/Foo/Bar?x=1")
	c.wantRedirect("/wiki?x=1", "http://wiki.r?x=1")
	// still encoded
	c.wantRedirect("/wiki/a%20b%0d%0aX:y", "http://wiki.r/a%20b%0d%0aX:y")

	for _, path := range []string{"/nope", "/wikipedia", "/..%2f..%2fetc%2fpasswd", "/.tmp123", "/WIKI"} {
		c.wantStatus("GET", path, "", http.StatusNotFound)
	}
	c.wantStatus("DELETE", "/wiki", "", http.StatusMethodNotAllowed)
}

func TestCreate(t *testing.T) {
	c := newClient(t)

	// like curl -d url=... go.r/nix
	body := c.wantStatus("POST", "/nix", "url=https://nixos.org/manual", http.StatusCreated)
	if want := strings.TrimPrefix(c.url, "http://"); !strings.Contains(body, want+"/nix") {
		t.Errorf("created body %q does not name the link", body)
	}
	c.wantRedirect("/nix", "https://nixos.org/manual")
	c.wantRedirect("/nix/x?y=1", "https://nixos.org/manual/x?y=1")

	// like the form of the page
	form := url.Values{"name": {"docs"}, "url": {" http://docs.r/?a=b "}}.Encode()
	c.wantStatus("POST", "/", form, http.StatusCreated)
	c.wantRedirect("/docs", "http://docs.r/?a=b")

	// a new server on the same directory still has them
	serve(t, c.dir, nil).wantRedirect("/nix", "https://nixos.org/manual")
}

func TestTaken(t *testing.T) {
	c := newClient(t)
	c.wantStatus("POST", "/nix", "url=https://nixos.org", http.StatusCreated)

	body := c.wantStatus("POST", "/nix", "url=http://evil.example", http.StatusConflict)
	if !strings.Contains(body, "https://nixos.org") {
		t.Errorf("conflict body %q does not name the current URL", body)
	}
	c.wantRedirect("/nix", "https://nixos.org")
	// the same link again is fine
	c.wantStatus("POST", "/nix", "url=https://nixos.org", http.StatusCreated)

	// fixed links cannot be taken, also not by a file of that name
	c.wantStatus("POST", "/wiki", "url=http://evil.example", http.StatusConflict)
	if err := os.WriteFile(filepath.Join(c.dir, "wiki"), []byte("http://evil.example\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	c.wantRedirect("/wiki", "http://wiki.r")
}

func TestCreateRace(t *testing.T) {
	c := newClient(t)
	const n = 20
	created := make(chan bool, n)
	var wg sync.WaitGroup
	for i := range n {
		wg.Add(1)
		go func() {
			defer wg.Done()
			status, _, _ := c.do("POST", "/race", "url=http://"+string(rune('a'+i))+".r")
			created <- status == http.StatusCreated
		}()
	}
	wg.Wait()
	close(created)
	won := 0
	for ok := range created {
		if ok {
			won++
		}
	}
	if won != 1 {
		t.Errorf("%d of %d different URLs got the name, want 1", won, n)
	}
}

// A page on another site must not add links through the browser of someone
// who reaches go.r.
func TestCrossSite(t *testing.T) {
	c := newClient(t)
	for _, headers := range [][]string{
		{"Sec-Fetch-Site", "cross-site"},
		{"Sec-Fetch-Site", "same-site"},
		{"Origin", "http://evil.example"},
	} {
		if status, _, body := c.do("POST", "/x", "url=http://evil.example", headers...); status != http.StatusForbidden {
			t.Errorf("POST with %v = %d %q, want 403", headers, status, body)
		}
	}
	c.wantStatus("GET", "/x", "", http.StatusNotFound)

	// the page's own form
	for _, headers := range [][]string{{"Sec-Fetch-Site", "same-origin"}, {"Origin", c.url}} {
		if status, _, body := c.do("POST", "/x", "url=http://x.r", headers...); status != http.StatusCreated {
			t.Errorf("POST with %v = %d %q, want 201", headers, status, body)
		}
	}
	// redirects stay usable from links on other sites
	if status, _, _ := c.do("GET", "/x", "", "Sec-Fetch-Site", "cross-site"); status != http.StatusFound {
		t.Errorf("cross-site GET = %d, want 302", status)
	}
}

func TestFull(t *testing.T) {
	c := newClient(t)
	for i := range 100 {
		c.wantStatus("POST", fmt.Sprintf("/n%d", i), "url=http://x.r", http.StatusCreated)
	}
	c.wantStatus("POST", "/more", "url=http://x.r", http.StatusInsufficientStorage)
	c.wantStatus("GET", "/more", "", http.StatusNotFound)
	// what is there still answers, also to adding it again
	c.wantStatus("POST", "/n1", "url=http://x.r", http.StatusCreated)
	c.wantRedirect("/n1", "http://x.r")
}

// Nothing outside the links directory is read or written, whatever name
// gets past the checks of the handler or lies in the directory.
func TestConfined(t *testing.T) {
	parent := t.TempDir()
	dir := filepath.Join(parent, "links")
	if err := os.Mkdir(dir, 0o700); err != nil {
		t.Fatal(err)
	}
	secret := filepath.Join(parent, "secret")
	if err := os.WriteFile(secret, []byte("http://secret.example\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink(secret, filepath.Join(dir, "leak")); err != nil {
		t.Fatal(err)
	}
	c := serve(t, dir, nil)

	c.wantStatus("GET", "/leak", "", http.StatusNotFound)
	if page := c.wantStatus("GET", "/", "", http.StatusOK); strings.Contains(page, "secret.example") {
		t.Errorf("page shows what a symlink points to:\n%s", page)
	}
	for _, path := range []string{"/..", "/../secret", "/%2e%2e%2fsecret", "/..%2fsecret", "/links/../secret", "//secret", "/."} {
		if status, location, _ := c.do("GET", path, ""); status == http.StatusFound {
			t.Errorf("GET %s redirects to %q", path, location)
		}
	}

	s := open(t, dir, nil)
	for _, name := range []string{"../escape", "..", "a/b", "/etc/escape", ".hidden", ""} {
		if _, ok := s.lookup(name); ok {
			t.Errorf("lookup(%q) found something", name)
		}
		if _, err := s.create(name, "http://x.r"); err == nil {
			t.Errorf("create(%q) succeeded", name)
		}
	}
	if entries, _ := os.ReadDir(parent); len(entries) != 2 {
		t.Errorf("parent has %d entries, want links and secret", len(entries))
	}
	if entries, _ := os.ReadDir(dir); len(entries) != 1 {
		t.Errorf("links has %d entries, want only the symlink", len(entries))
	}
}

func TestRefused(t *testing.T) {
	c := newClient(t)
	for _, tc := range []struct{ path, body string }{
		{"/Bad.Name", "url=http://x.r"},
		{"/", "url=http://x.r"},
		{"/", "name=..%2Fx&url=http://x.r"},
		{"/" + strings.Repeat("a", 65), "url=http://x.r"},
		{"/x", ""},
		{"/x", "url=javascript:alert(1)"},
		{"/x", "url=/relative"},
		{"/x", "url=http://"},
		{"/x", "url=http://x.r/%0d%0aSet-Cookie:%20a=b"},
		{"/x", "url=http://x.r/a%20b"},
		{"/x", "url=http://x.r/" + strings.Repeat("a", maxBody)},
	} {
		c.wantStatus("POST", tc.path, tc.body, http.StatusBadRequest)
	}
	c.wantStatus("POST", "/wiki/sub", "url=http://x.r", http.StatusNotFound)
	c.wantStatus("GET", "/x", "", http.StatusNotFound)
	if entries, _ := os.ReadDir(c.dir); len(entries) != 0 {
		t.Errorf("refused requests left %d files", len(entries))
	}
}

func TestIndex(t *testing.T) {
	c := newClient(t)
	c.wantStatus("POST", "/nix", "url=https://nixos.org/manual", http.StatusCreated)
	c.wantStatus("POST", "/amp", "url=http://x.r/?a=1%26b=<i>", http.StatusCreated)

	page := c.wantStatus("GET", "/", "", http.StatusOK)
	for _, want := range []string{
		`<a href="/wiki">wiki</a>`,
		`<a href="/nix">nix</a>`,
		`http://x.r/?a=1&amp;b=&lt;i&gt;`,
		`<form method="post"`,
		`name="q"`,
	} {
		if !strings.Contains(page, want) {
			t.Errorf("page lacks %q:\n%s", want, page)
		}
	}

	// search in names and URLs
	for query, want := range map[string][]string{
		"wik":    {"wiki"},
		"NixOS":  {"nix"},
		".r":     {"amp", "wiki"},
		"absent": {},
	} {
		page := c.wantStatus("GET", "/?q="+url.QueryEscape(query), "", http.StatusOK)
		for _, name := range []string{"amp", "nix", "wiki"} {
			if got := strings.Contains(page, `<a href="/`+name+`">`); got != slices.Contains(want, name) {
				t.Errorf("search %q: %s listed = %v", query, name, got)
			}
		}
	}

	page = c.wantStatus("GET", `/?q=%22%3E%3Cscript%3E`, "", http.StatusOK)
	if strings.Contains(page, `"><script>`) {
		t.Errorf("query is not escaped:\n%s", page)
	}
}

func TestLoadFixed(t *testing.T) {
	write := func(content string) string {
		path := filepath.Join(t.TempDir(), "fixed.json")
		if err := os.WriteFile(path, []byte(content), 0o644); err != nil {
			t.Fatal(err)
		}
		return path
	}
	if fixed, err := loadFixed(write(`{"wiki": "http://wiki.r"}`)); err != nil || fixed["wiki"] != "http://wiki.r" {
		t.Errorf("loadFixed = %v, %v", fixed, err)
	}
	for _, bad := range []string{`{"Wiki": "http://wiki.r"}`, `{"wiki": "wiki.r"}`, `[]`} {
		if _, err := loadFixed(write(bad)); err == nil {
			t.Errorf("loadFixed(%s) succeeded", bad)
		}
	}
}
