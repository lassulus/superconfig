# ./download.nix: a folder of the listing as zip (nested folders, an empty
# one, spaces and unicode in names; dot files and symlinks left out), the
# link on folder pages but not the root, no way out of the download dir, and
# plain downloads unchanged; flaxget's /index rebuilt after imports into
# movies/ and shows/ (also hardlinks, as Radarr/Sonarr import torrents).
{ pkgs }:
pkgs.testers.runNixOSTest {
  name = "flax-zip";
  nodes.machine = {
    imports = [
      ../../../modules/ports.nix
      ./download.nix
    ];
    environment.systemPackages = [ pkgs.python3 ];
  };

  testScript =
    { nodes, ... }:
    ''
      import json

      machine.wait_for_unit("nginx.service")
      machine.wait_for_unit("flax-zip.service")
      machine.wait_for_open_port(80)
      machine.wait_for_open_port(${toString nodes.machine.lass.servicePorts.flax-zip})

      # the watcher retries until both folders exist
      machine.succeed("mkdir -p /var/download/movies /var/download/shows")
      machine.wait_until_succeeds("pgrep -x inotifywait")
      machine.sleep(2)  # its watches are set

      F = "/var/download/movies/A Film"
      machine.succeed(
          "echo secret > /root/secret",
          f"mkdir -p '{F}/sub dir/deeper' '{F}/empty' '{F}/.hidden-dir'",
          f"head -c 3000000 /dev/urandom > '{F}/film.mkv'",
          f"echo untertitel > '{F}/sub dir/ünïcode ✓ name.srt'",
          f"echo deep > '{F}/sub dir/deeper/a%20b?c#d.txt'",
          f"echo hidden > '{F}/.hidden'",
          f"echo hidden > '{F}/.hidden-dir/x'",
          f"ln -s /root/secret '{F}/escape'",
          f"ln -s /root '{F}/escape-dir'",
          "ln -s /root /var/download/link",
          # the expected zip content: no dot files, no symlinks
          f"cp -r '{F}' /tmp/want",
          "rm -r /tmp/want/.hidden /tmp/want/.hidden-dir /tmp/want/escape /tmp/want/escape-dir",
      )

      def status(url, *args):
          return machine.succeed(
              f"curl -s -o /dev/null -w '%{{http_code}}' {' '.join(args)} '{url}'"
          )

      with subtest("folder pages link their zip, the root does not"):
          page = machine.succeed("curl -sf http://localhost/movies/A%20Film/")
          assert '<a href="?zip">Download as zip</a>' in page, page
          assert "film.mkv" in page, page
          page = machine.succeed("curl -sf http://localhost/")
          assert "?zip" not in page and "movies/" in page, page
          page = machine.succeed("curl -sf 'http://localhost/?zip'")
          assert "Download as zip" not in page and "movies/" in page, page

      with subtest("folder as zip"):
          headers = machine.succeed(
              "curl -sf -D - -o /tmp/a.zip 'http://localhost/movies/A%20Film/?zip'"
          ).lower()
          print(headers)
          # nix turns the three quotes into two
          assert "content-disposition: attachment; filename*=utf-8'''a%20film.zip" in headers
          size = machine.succeed("stat -c %s /tmp/a.zip").strip()
          assert f"content-length: {size}" in headers
          assert "accept-ranges" not in headers
          info = json.loads(machine.succeed(
              "python3 -c 'import json, zipfile; z = zipfile.ZipFile(\"/tmp/a.zip\");"
              " assert z.testzip() is None;"
              " print(json.dumps([(i.filename, i.compress_type) for i in z.infolist()]))'"
          ))
          print(info)
          # 0: stored, not compressed
          assert all(c == 0 for _, c in info), info
          names = [n for n, _ in info]
          assert "empty/" in names and "sub dir/ünïcode ✓ name.srt" in names, names
          machine.succeed(
              "python3 -m zipfile -e /tmp/a.zip /tmp/got",
              "diff -r /tmp/want /tmp/got",
          )

      with subtest("nothing outside the download dir, no symlinks"):
          for url in [
              "http://localhost/link/?zip",
              "http://localhost/movies/A%20Film/escape-dir/?zip",
              "http://localhost/movies/../../root/?zip",
              "http://localhost/movies/%2e%2e/%2e%2e/root/?zip",
              "http://localhost/%2e%2e/root/?zip",
              "http://localhost/movies/A%20Film/.hidden-dir/?zip",
          ]:
              code = status(url, "--path-as-is")
              assert code[0] == "4", f"{url}: {code}"
          port = ${toString nodes.machine.lass.servicePorts.flax-zip}
          for path in ["/../root/", "/%2e%2e/root/", "/movies/%2E%2E/%2e%2e/root/", "/link/", "/movies/A%20Film/escape-dir/"]:
              code = status(f"http://127.0.0.1:{port}{path}", "--path-as-is")
              assert code == "404", f"{path}: {code}"

      with subtest("plain downloads and flaxget's /index"):
          machine.wait_until_succeeds(
              "curl -sf http://localhost/index | grep -qx './movies/A Film/film.mkv'", timeout=120
          )
          machine.succeed(
              f"curl -sf -o /tmp/film.mkv 'http://localhost/movies/A%20Film/film.mkv' && cmp /tmp/film.mkv '{F}/film.mkv'",
          )

      with subtest("an import (hardlink) lands in /index"):
          machine.succeed(
              "mkdir -p '/var/download/shows/A Show/Season 01'",
              f"ln '{F}/film.mkv' '/var/download/shows/A Show/Season 01/A Show - S01E01.mkv'",
          )
          machine.wait_until_succeeds(
              "curl -sf http://localhost/index | grep -qx './shows/A Show/Season 01/A Show - S01E01.mkv'",
              timeout=120,
          )
    '';
}
