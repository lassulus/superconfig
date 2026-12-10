package main

import (
	"bufio"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log"
	"mime"
	"net"
	"net/http"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"syscall"
	"time"
)

// The downloads of a session: its Firefox saves every download into one
// folder of the session's state (module.nix), so they outlive stops and
// move with it. Their owner is the session's dynamic user, under
// /var/lib/private, which the backend cannot read. For each request the
// backend starts the slot's downloads unit, which runs this program as
// that user (-downloads <folder>) with its stdin and stdout connected to a
// socket the backend listens on, also while the session is stopped. They
// speak one round: a JSON downloadRequest line from the backend, a JSON
// downloadAnswer line back, and for a fetch the file's bytes after it.

// download is a finished file in the downloads folder.
type download struct {
	Name     string    `json:"name"`
	Size     int64     `json:"size"`
	Modified time.Time `json:"modified"`
}

type downloadRequest struct {
	// list, get or delete
	Op   string `json:"op"`
	Name string `json:"name,omitempty"`
}

type downloadAnswer struct {
	// the HTTP status the backend answers with
	Status int    `json:"status"`
	Error  string `json:"error,omitempty"`
	// of list
	List []download `json:"list,omitempty"`
	// of get: the number of bytes that follow
	Size int64 `json:"size,omitempty"`
}

// listDownloads lists the finished files in dir, by name: regular files
// only (no symlinks, folders or others), without Firefox's <name>.part of
// a running download and the empty <name> it keeps meanwhile. A missing
// dir has none.
func listDownloads(dir string) ([]download, error) {
	entries, err := os.ReadDir(dir)
	if errors.Is(err, os.ErrNotExist) {
		return []download{}, nil
	}
	if err != nil {
		return nil, err
	}
	names := map[string]bool{}
	for _, e := range entries {
		names[e.Name()] = true
	}
	list := []download{}
	for _, e := range entries {
		if !e.Type().IsRegular() || strings.HasSuffix(e.Name(), ".part") || names[e.Name()+".part"] {
			continue
		}
		info, err := e.Info()
		if err != nil {
			// gone meanwhile
			continue
		}
		list = append(list, download{Name: e.Name(), Size: info.Size(), Modified: info.ModTime().UTC()})
	}
	return list, nil
}

var errNoDownload = errors.New("no such download")

// findDownload returns the path of the finished file name in dir. Only
// names of a fresh listing count, so none has a slash, is . or .., or is
// anything but a regular file.
func findDownload(dir, name string) (string, error) {
	list, err := listDownloads(dir)
	if err != nil {
		return "", err
	}
	for _, d := range list {
		if d.Name == name {
			return filepath.Join(dir, d.Name), nil
		}
	}
	return "", errNoDownload
}

// serveDownloads answers one request of the backend on rw for the
// downloads in dir.
func serveDownloads(dir string, rw io.ReadWriter) error {
	// the whole line: the backend's write of it may wait for its end
	line, err := bufio.NewReader(rw).ReadBytes('\n')
	if err != nil {
		return err
	}
	var req downloadRequest
	if err := json.Unmarshal(line, &req); err != nil {
		return err
	}
	answer := func(a downloadAnswer) error {
		b, _ := json.Marshal(a)
		_, err := rw.Write(append(b, '\n'))
		return err
	}
	failed := func(err error) error {
		status := http.StatusInternalServerError
		if errors.Is(err, errNoDownload) {
			status = http.StatusNotFound
		}
		return answer(downloadAnswer{Status: status, Error: err.Error()})
	}
	switch req.Op {
	case "list":
		list, err := listDownloads(dir)
		if err != nil {
			return failed(err)
		}
		return answer(downloadAnswer{Status: http.StatusOK, List: list})
	case "get":
		path, err := findDownload(dir, req.Name)
		if err != nil {
			return failed(err)
		}
		// replaced since the listing: no symlink is followed, and a FIFO
		// neither blocks the open nor passes the check
		f, err := os.OpenFile(path, os.O_RDONLY|syscall.O_NOFOLLOW|syscall.O_NONBLOCK, 0)
		if err != nil {
			return failed(errNoDownload)
		}
		defer f.Close()
		info, err := f.Stat()
		if err != nil || !info.Mode().IsRegular() {
			return failed(errNoDownload)
		}
		if err := answer(downloadAnswer{Status: http.StatusOK, Size: info.Size()}); err != nil {
			return err
		}
		// a file that shrank meanwhile sends less; the backend cuts its answer
		_, err = io.CopyN(rw, f, info.Size())
		return err
	case "delete":
		path, err := findDownload(dir, req.Name)
		if err == nil {
			err = os.Remove(path)
		}
		if err != nil {
			return failed(err)
		}
		return answer(downloadAnswer{Status: http.StatusNoContent})
	}
	return answer(downloadAnswer{Status: http.StatusBadRequest, Error: "unknown op"})
}

// helperConn is the connection to a helper unit; Close waits for the unit
// to end.
type helperConn struct {
	net.Conn
	done <-chan error
}

func (c helperConn) Close() error {
	c.Conn.Close()
	return <-c.done
}

// Downloads runs the slot's downloads unit, which connects to the socket
// <transfer dir>/<i>.sock this listens on (systemd connects it for the
// unit as root), and returns the connection.
func (s systemctl) Downloads(slot int) (io.ReadWriteCloser, error) {
	path := filepath.Join(s.transferDir, fmt.Sprintf("%d.sock", slot))
	os.Remove(path)
	l, err := net.Listen("unix", path)
	if err != nil {
		return nil, err
	}
	done := make(chan error, 1)
	go func() {
		_, err := s.run(s.downloadsUnit, slot, "start")
		// a unit that never connected ends the Accept
		l.Close()
		done <- err
	}()
	c, err := l.Accept()
	if err != nil {
		if err := <-done; err != nil {
			return nil, err
		}
		return nil, errors.New("the downloads unit did not connect")
	}
	l.Close()
	return helperConn{c, done}, nil
}

// handleDownloads lists the finished downloads of the slot as JSON.
func (b *backendServer) handleDownloads(w http.ResponseWriter, r *http.Request) {
	b.askDownloads(w, r, downloadRequest{Op: "list"}, func(a downloadAnswer, _ io.Reader) {
		if a.List == nil {
			a.List = []download{}
		}
		w.Header().Set("Content-Type", "application/json")
		json.NewEncoder(w).Encode(a.List)
	})
}

// handleDownload sends (GET) or deletes (DELETE) one download of the slot.
func (b *backendServer) handleDownload(w http.ResponseWriter, r *http.Request) {
	name := r.PathValue("name")
	if r.Method == http.MethodDelete {
		b.askDownloads(w, r, downloadRequest{Op: "delete", Name: name}, func(downloadAnswer, io.Reader) {
			w.WriteHeader(http.StatusNoContent)
		})
		return
	}
	b.askDownloads(w, r, downloadRequest{Op: "get", Name: name}, func(a downloadAnswer, file io.Reader) {
		kind := mime.TypeByExtension(filepath.Ext(name))
		if kind == "" {
			kind = "application/octet-stream"
		}
		h := w.Header()
		h.Set("Content-Type", kind)
		h.Set("Content-Length", strconv.FormatInt(a.Size, 10))
		h.Set("Content-Disposition", mime.FormatMediaType("attachment", map[string]string{"filename": name}))
		// the gateway's origin never runs what a page made Firefox save
		h.Set("X-Content-Type-Options", "nosniff")
		h.Set("Content-Security-Policy", "sandbox")
		// fewer bytes than Content-Length: net/http cuts the connection
		if _, err := io.Copy(w, file); err != nil {
			log.Printf("download: %v", err)
		}
	})
}

// askDownloads sends req to the slot's downloads unit and hands a
// successful answer, with the rest of the connection, to ok; errors are
// answered here. One request runs per slot at a time; the unit has one
// instance per slot.
func (b *backendServer) askDownloads(w http.ResponseWriter, r *http.Request, req downloadRequest, ok func(downloadAnswer, io.Reader)) {
	i, found := b.slot(w, r)
	if !found {
		return
	}
	select {
	case b.downloads[i] <- struct{}{}:
		defer func() { <-b.downloads[i] }()
	case <-r.Context().Done():
		return
	}
	conn, err := b.units.Downloads(i)
	if err != nil {
		fail(w, i, http.StatusInternalServerError, err)
		return
	}
	defer func() {
		if err := conn.Close(); err != nil {
			log.Printf("slot %d: downloads: %v", i, err)
		}
	}()
	line, _ := json.Marshal(req)
	if _, err := conn.Write(append(line, '\n')); err != nil {
		fail(w, i, http.StatusInternalServerError, err)
		return
	}
	br := bufio.NewReader(conn)
	var a downloadAnswer
	line, err = br.ReadBytes('\n')
	if err == nil {
		err = json.Unmarshal(line, &a)
	}
	if err != nil {
		fail(w, i, http.StatusInternalServerError, fmt.Errorf("downloads: %w", err))
		return
	}
	if a.Status >= 300 {
		http.Error(w, a.Error, a.Status)
		return
	}
	ok(a, io.LimitReader(br, a.Size))
}
