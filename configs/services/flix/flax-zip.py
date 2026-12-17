# GET /<folder>/?zip (nginx sends only these here): the file list mod_zip
# turns into <folder>.zip, CRC "-" (mod_zip computes it while streaming).
# Dot files and symlinks are left out, symlinks are never followed; on the
# root also yellow's file list (index, index.tmp).
import os
import stat
import sys
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import quote, unquote, urlsplit

ROOT = os.path.realpath(sys.argv[2])


class Handler(BaseHTTPRequestHandler):
    def do_GET(self):
        parts = [p for p in unquote(urlsplit(self.path).path).split("/") if p]
        top = os.path.join(ROOT, *parts)
        # "." and ".." are dot names; realpath differs if one is a symlink
        if any(p.startswith(".") for p in parts) or os.path.realpath(top) != top or not os.path.isdir(top):
            return self.send_error(404)
        lines = []
        for dirpath, dirs, files in os.walk(top):
            dirs[:] = sorted(d for d in dirs if not d.startswith(".") and not os.path.islink(os.path.join(dirpath, d)))
            for name in dirs + sorted(f for f in files if not f.startswith(".")):
                path = os.path.join(dirpath, name)
                zipname = os.path.relpath(path, top)
                # a newline would end the line in the list
                if "\n" in zipname or "\r" in zipname or (dirpath == ROOT and name in ("index", "index.tmp")):
                    continue
                st = os.lstat(path)
                if stat.S_ISDIR(st.st_mode):
                    lines.append(f"0 0 @directory {zipname}/\n")
                elif stat.S_ISREG(st.st_mode):
                    lines.append(f"- {st.st_size} {quote('/' + os.path.relpath(path, ROOT))} {zipname}\n")
        if not lines:
            return self.send_error(404)
        body = "".join(lines).encode()
        self.send_response(200)
        self.send_header("X-Archive-Files", "zip")
        name = os.path.basename(top) + ".zip"
        self.send_header("Content-Disposition", "attachment; filename*=UTF-8''" + quote(name, safe=""))
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)


ThreadingHTTPServer(("127.0.0.1", int(sys.argv[1])), Handler).serve_forever()
