# remote-unlock [--flake PATH] [--stdin | --pass ENTRY] [--tor-timeout SECONDS] <machine>
#
# Types the disk passphrase of <machine> (configs/initrd-unlock) into its
# initrd over Tor and waits until the booted system answers. It does not
# reboot: `ssh root@<machine>.r reboot` first, then this.
#
#  1. reads the passphrase from pass (admin/<machine>/luks, the entry the old
#     unlock of configs/pass.nix used) or stdin; it is never printed
#  2. waits for the initrd's onion service, whose name and host key come
#     from the flake's public vars; the passphrase only goes to that key
#  3. answers the passphrase prompt there (initrd-unlock)
#  4. waits for <machine>.r to answer with the booted system's host key
#
# Tor: the SOCKS5 proxy in $TOR_SOCKS (host:port) if set. Otherwise a
# private tor for this run: own temporary DataDirectory, a SOCKS port on a
# free localhost port and nothing else, used once it has bootstrapped
# (--tor-timeout, default 600s) and killed with its directory on every exit.
#
# The waits probe with authentication off (the host key is checked before
# any authentication), so with phonetpm the unlock is the only signature.
{
  writeShellApplication,
  coreutils,
  gnugrep,
  netcat,
  openssh,
  pass,
  tor,
}:
writeShellApplication {
  name = "remote-unlock";
  runtimeInputs = [
    coreutils
    gnugrep
    # libressl's nc: SOCKS5 with -X 5 -x, on Linux and darwin
    netcat
    openssh
    pass
    tor
  ];
  text = ''
    usage() {
      echo "usage: remote-unlock [--flake PATH] [--stdin | --pass ENTRY] [--tor-timeout SECONDS] <machine>" >&2
      exit 1
    }

    flake=.
    stdin=0
    entry=
    tor_timeout=600
    while [ $# -gt 0 ]; do
      case $1 in
      --flake | --pass | --tor-timeout)
        [ $# -ge 2 ] || usage
        case $1 in
        --flake) flake=$2 ;;
        --pass) entry=$2 ;;
        --tor-timeout) tor_timeout=$2 ;;
        esac
        shift 2
        ;;
      --stdin)
        stdin=1
        shift
        ;;
      -*) usage ;;
      *) break ;;
      esac
    done
    [ $# -eq 1 ] || usage
    [[ $tor_timeout =~ ^[0-9]+$ ]] || usage
    machine=$1
    host=$machine.r

    step() {
      printf '\033[1m== %s\033[0m\n' "$*" >&2
    }

    vars=$flake/vars/per-machine/$machine
    for f in initrd-unlock-tor/hostname initrd-unlock-ssh/ssh_host_ed25519_key.pub ssh/ssh.id_ed25519.pub; do
      [ -s "$vars/$f/value" ] || {
        echo "$vars/$f/value is missing: no configs/initrd-unlock on $machine, or its vars are not generated" >&2
        exit 1
      }
    done
    read -r onion <"$vars/initrd-unlock-tor/hostname/value"
    read -r initrd_type initrd_key _ <"$vars/initrd-unlock-ssh/ssh_host_ed25519_key.pub/value"
    read -r booted_type booted_key _ <"$vars/ssh/ssh.id_ed25519.pub/value"

    tmp=$(mktemp -d)
    tor_pid=
    cleanup() {
      if [ -n "$tor_pid" ]; then
        kill "$tor_pid" 2>/dev/null || :
        wait "$tor_pid" 2>/dev/null || :
      fi
      rm -rf "$tmp"
    }
    trap cleanup EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM HUP

    {
      echo "$onion $initrd_type $initrd_key"
      echo "booted-$machine $booted_type $booted_key"
    } >"$tmp/known_hosts"

    # first, so nothing waits on a missing passphrase
    if [ "$stdin" = 1 ]; then
      step "reading the passphrase from stdin"
      IFS= read -r pw || [ -n "''${pw:-}" ] || pw=
    else
      entry=''${entry:-admin/$machine/luks}
      step "reading the passphrase from pass $entry"
      pw=$(pass show "$entry" | head -n1)
    fi
    [ -n "$pw" ] || {
      echo "empty passphrase" >&2
      exit 1
    }

    if [ -n "''${TOR_SOCKS:-}" ]; then
      socks=$TOR_SOCKS
      step "using the Tor SOCKS proxy $socks"
    else
      step "starting a private tor"
      mkdir -m 700 "$tmp/tor"
      # tor wants a regular file as torrc, not /dev/null; everything else is
      # on the command line
      : >"$tmp/torrc"
      tor -f "$tmp/torrc" --defaults-torrc "$tmp/torrc" \
        --DataDirectory "$tmp/tor" \
        --SocksPort 127.0.0.1:auto --ControlPort 0 --DNSPort 0 --TransPort 0 --ORPort 0 \
        --Log "notice file $tmp/tor.log" --Log "err stderr" >/dev/null &
      tor_pid=$!
      start=$SECONDS
      until grep -q 'Bootstrapped 100%' "$tmp/tor.log" 2>/dev/null; do
        kill -0 "$tor_pid" 2>/dev/null || {
          echo "tor exited: $(tail -n3 "$tmp/tor.log" 2>/dev/null)" >&2
          exit 1
        }
        if ((SECONDS - start >= tor_timeout)); then
          echo "tor did not bootstrap within ''${tor_timeout}s: $(grep -o 'Bootstrapped [0-9]*%.*' "$tmp/tor.log" | tail -n1)" >&2
          exit 1
        fi
        sleep 1
      done
      socks=$(grep -o 'Socks listener connection (ready) on 127\.0\.0\.1:[0-9]*' "$tmp/tor.log" | head -n1 | grep -o '[^ ]*$')
      [ -n "$socks" ] || {
        echo "tor bootstrapped but did not log its SOCKS port" >&2
        exit 1
      }
      echo "tor bootstrapped, SOCKS on $socks (''$((SECONDS - start))s)" >&2
    fi

    ssh_opts=(-o UserKnownHostsFile="$tmp/known_hosts" -o GlobalKnownHostsFile=/dev/null
      -o StrictHostKeyChecking=yes -o BatchMode=yes)
    initrd_opts=(-o "ProxyCommand=nc -X 5 -x $socks %h %p" -o ConnectTimeout=120)
    booted_opts=(-o HostKeyAlias="booted-$machine" -o ConnectTimeout=10)

    # wait_for <what> <seconds> <ssh args...>: until the host shows the key
    # we expect; no authentication is attempted
    wait_for() {
      local what=$1 timeout=$2 start=$SECONDS out
      shift 2
      while :; do
        out=$(ssh "''${ssh_opts[@]}" -o IdentityAgent=none -o PubkeyAuthentication=no \
          -o PasswordAuthentication=no -o KbdInteractiveAuthentication=no "$@" true 2>&1) || :
        [[ $out == *"Permission denied"* ]] && return 0
        if ((SECONDS - start >= timeout)); then
          echo "$what did not answer within ''${timeout}s: $(tail -n1 <<<"$out")" >&2
          exit 1
        fi
        echo "waiting for $what ($((SECONDS - start))s)" >&2
        sleep 5
      done
    }

    # boot, wifi, the initrd's Tor bootstrap and publishing the onion
    # service: minutes
    step "waiting for the initrd of $machine on $onion"
    wait_for "the initrd's onion service" 1800 "''${initrd_opts[@]}" "root@$onion"

    step "unlocking $machine"
    rc=0
    printf '%s\n' "$pw" | ssh "''${ssh_opts[@]}" "''${initrd_opts[@]}" "root@$onion" initrd-unlock || rc=$?
    unset pw
    case $rc in
    0) ;;
    # the initrd switched to stage 2 under the session
    255) echo "connection closed" >&2 ;;
    1)
      echo "the passphrase was rejected, the initrd still waits (console or another try)" >&2
      exit 1
      ;;
    *)
      echo "initrd-unlock failed ($rc)" >&2
      exit "$rc"
      ;;
    esac

    step "waiting for $host to boot"
    wait_for "the booted system on $host" 900 "''${booted_opts[@]}" "root@$host"
    step "$machine is up"
  '';
}
