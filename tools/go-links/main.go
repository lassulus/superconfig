// go-links serves go.r: named redirects anyone who reaches it can add.
//
// GET /<name>[/rest][?query] redirects to the link's URL with the rest
// appended, POST creates a link, GET / is the page to search and add them.
// A link is a file named after it in the -links directory, holding the URL.
// The links of the -fixed JSON file win over the created ones.
package main

import (
	"crypto/rand"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"html/template"
	"io/fs"
	"log"
	"maps"
	"net/http"
	"net/url"
	"os"
	"regexp"
	"slices"
	"strings"
	"time"
)

const (
	maxBody = 4096
	maxURL  = 2000
)

var errFull = errors.New("too many links")

var (
	nameRe = regexp.MustCompile(`^[a-z0-9_-]{1,64}$`)
	// printable ASCII without space: nothing that could start a new header
	// line in the Location of a redirect
	printableRe = regexp.MustCompile(`^[\x21-\x7e]*$`)
	// /<name> and what follows it: /rest, ?query or nothing
	requestRe = regexp.MustCompile(`^/([^/?]*)(.*)$`)
)

type link struct{ Name, URL string }

type server struct {
	// the links directory; as a root also a symlink in it cannot lead
	// outside
	root  *os.Root
	fixed map[string]string
	// how many links can be created: without a login nothing else keeps
	// the directory from growing, and the page reads all of it
	max int
}

func (s *server) lookup(name string) (string, bool) {
	if u, ok := s.fixed[name]; ok {
		return u, true
	}
	if !nameRe.MatchString(name) {
		return "", false
	}
	data, err := s.root.ReadFile(name)
	if err != nil {
		if !errors.Is(err, fs.ErrNotExist) {
			log.Printf("lookup %s: %v", name, err)
		}
		return "", false
	}
	return strings.TrimSpace(string(data)), true
}

// links returns the links with query in their name or URL, sorted by name.
func (s *server) links(query string) ([]link, error) {
	entries, err := fs.ReadDir(s.root.FS(), ".")
	if err != nil {
		return nil, err
	}
	all := map[string]string{}
	for _, e := range entries {
		if u, ok := s.lookup(e.Name()); ok {
			all[e.Name()] = u
		}
	}
	maps.Copy(all, s.fixed)

	query = strings.ToLower(query)
	var links []link
	for _, name := range slices.Sorted(maps.Keys(all)) {
		if strings.Contains(name, query) || strings.Contains(strings.ToLower(all[name]), query) {
			links = append(links, link{name, all[name]})
		}
	}
	return links, nil
}

// create stores the link unless the name is taken and returns the URL the
// name has afterwards.
func (s *server) create(name, target string) (string, error) {
	if u, ok := s.fixed[name]; ok {
		return u, nil
	}
	if !nameRe.MatchString(name) {
		return "", fmt.Errorf("bad name %q", name)
	}
	if u, ok := s.lookup(name); ok {
		return u, nil
	}
	entries, err := fs.ReadDir(s.root.FS(), ".")
	if err != nil {
		return "", err
	}
	if len(entries) >= s.max {
		return "", errFull
	}
	// written first and then linked: the name appears with its content, and
	// only if nobody else has it yet
	tmp := ".tmp" + rand.Text()
	if err := s.root.WriteFile(tmp, []byte(target+"\n"), 0o600); err != nil {
		return "", err
	}
	defer s.root.Remove(tmp)
	err = s.root.Link(tmp, name)
	if errors.Is(err, fs.ErrExist) {
		if u, ok := s.lookup(name); ok {
			return u, nil
		}
	}
	return target, err
}

func validURL(target string) bool {
	if len(target) > maxURL || !printableRe.MatchString(target) {
		return false
	}
	u, err := url.Parse(target)
	return err == nil && (u.Scheme == "http" || u.Scheme == "https") && u.Host != ""
}

var page = template.Must(template.New("page").Parse(`<!doctype html>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>go.r</title>
<style>
  body { font-family: sans-serif; max-width: 50em; margin: 2em auto; padding: 0 1em; }
  input { font: inherit; }
  #q { width: 100%; box-sizing: border-box; padding: .4em; }
  li { margin: .3em 0; }
  li span { color: #666; overflow-wrap: anywhere; }
</style>
<h1>go.r</h1>
<form method="get" action="/">
  <input id="q" name="q" type="search" value="{{.Query}}" placeholder="search links" autofocus>
</form>
<ul id="links">
{{range .Links}}  <li><a href="/{{.Name}}">{{.Name}}</a> <span>&rarr; {{.URL}}</span></li>
{{else}}  <li>no links</li>
{{end}}</ul>
<h2>new link</h2>
<form method="post" action="/">
  go.r/<input name="name" required pattern="[a-z0-9_\-]{1,64}" placeholder="name">
  &rarr; <input name="url" type="url" required size="40" placeholder="http://wiki.r">
  <button>add</button>
</form>
<p>or <code>curl -d url=http://wiki.r http://go.r/wiki</code></p>
<script>
  const q = document.getElementById("q");
  q.addEventListener("input", () => {
    const needle = q.value.toLowerCase();
    for (const li of document.querySelectorAll("#links li")) {
      li.hidden = !li.textContent.toLowerCase().includes(needle);
    }
  });
</script>
`))

func (s *server) index(w http.ResponseWriter, r *http.Request) {
	query := strings.TrimSpace(r.URL.Query().Get("q"))
	links, err := s.links(query)
	if err != nil {
		log.Printf("index: %v", err)
		http.Error(w, "internal error", http.StatusInternalServerError)
		return
	}
	w.Header().Set("Content-Type", "text/html; charset=utf-8")
	if err := page.Execute(w, struct {
		Query string
		Links []link
	}{query, links}); err != nil {
		log.Printf("index: %v", err)
	}
}

func (s *server) post(w http.ResponseWriter, r *http.Request, name string) {
	r.Body = http.MaxBytesReader(w, r.Body, maxBody)
	if err := r.ParseForm(); err != nil {
		http.Error(w, "bad form", http.StatusBadRequest)
		return
	}
	if name == "" {
		name = r.PostForm.Get("name")
	}
	target := strings.TrimSpace(r.PostForm.Get("url"))
	if !nameRe.MatchString(name) {
		http.Error(w, "name must match [a-z0-9_-]{1,64}", http.StatusBadRequest)
		return
	}
	if !validURL(target) {
		http.Error(w, "url must be an http(s) URL", http.StatusBadRequest)
		return
	}
	existing, err := s.create(name, target)
	if errors.Is(err, errFull) {
		http.Error(w, "too many links", http.StatusInsufficientStorage)
		return
	}
	if err != nil {
		log.Printf("create %s: %v", name, err)
		http.Error(w, "internal error", http.StatusInternalServerError)
		return
	}
	if existing != target {
		http.Error(w, fmt.Sprintf("%s is taken: %s", name, existing), http.StatusConflict)
		return
	}
	w.WriteHeader(http.StatusCreated)
	fmt.Fprintf(w, "http://%s/%s\n", r.Host, name)
}

func (s *server) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	// the request as sent, not r.URL.Path: that one is decoded, so "a%20b"
	// would go out as "a b"
	m := requestRe.FindStringSubmatch(r.RequestURI)
	if m == nil || !printableRe.MatchString(r.RequestURI) {
		http.Error(w, "bad request", http.StatusBadRequest)
		return
	}
	name, rest := m[1], m[2]

	switch r.Method {
	case http.MethodPost:
		if rest != "" {
			http.NotFound(w, r)
			return
		}
		s.post(w, r, name)
	case http.MethodGet, http.MethodHead:
		if name == "" {
			s.index(w, r)
			return
		}
		target, ok := s.lookup(name)
		if !ok {
			http.Error(w, "no link named "+name, http.StatusNotFound)
			return
		}
		w.Header().Set("Location", target+rest)
		w.WriteHeader(http.StatusFound)
	default:
		w.Header().Set("Allow", "GET, HEAD, POST")
		http.Error(w, "method not allowed", http.StatusMethodNotAllowed)
	}
}

// handler is the server for browsers: a page on another site cannot add
// links through the browser of someone who reaches go.r. Requests without
// Origin and Sec-Fetch-Site (curl) pass.
func handler(s *server) http.Handler {
	return http.NewCrossOriginProtection().Handler(s)
}

func loadFixed(path string) (map[string]string, error) {
	fixed := map[string]string{}
	if path == "" {
		return fixed, nil
	}
	data, err := os.ReadFile(path)
	if err != nil {
		return nil, err
	}
	if err := json.Unmarshal(data, &fixed); err != nil {
		return nil, fmt.Errorf("%s: %w", path, err)
	}
	for name, target := range fixed {
		if !nameRe.MatchString(name) || !validURL(target) {
			return nil, fmt.Errorf("%s: bad link %q -> %q", path, name, target)
		}
	}
	return fixed, nil
}

func main() {
	listen := flag.String("listen", "127.0.0.1:8731", "address to listen on")
	maxLinks := flag.Int("max", 10000, "how many links can be created")
	dir := flag.String("links", "", "directory of the created links")
	fixedFile := flag.String("fixed", "", "JSON file of links that cannot be taken (name -> URL)")
	flag.Parse()
	if *dir == "" {
		log.Fatal("-links is required")
	}
	fixed, err := loadFixed(*fixedFile)
	if err != nil {
		log.Fatal(err)
	}
	if err := os.MkdirAll(*dir, 0o700); err != nil {
		log.Fatal(err)
	}
	log.Printf("listening on %s", *listen)
	root, err := os.OpenRoot(*dir)
	if err != nil {
		log.Fatal(err)
	}
	srv := http.Server{
		Addr:         *listen,
		Handler:      handler(&server{root: root, fixed: fixed, max: *maxLinks}),
		ReadTimeout:  10 * time.Second,
		WriteTimeout: 10 * time.Second,
	}
	log.Fatal(srv.ListenAndServe())
}
