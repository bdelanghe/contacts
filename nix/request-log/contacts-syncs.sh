# contacts-syncs: which device each CardDAV request came from.
#
# Radicale's request log (programs.contacts.requestLog) has, for every request, the address the proxy forwarded for and the
# client's User-Agent. On a tailnet that address belongs to one device: it is bound to that device's WireGuard key. This
# script turns each address into the device's tailnet name, using `tailscale status --json`, and prints
#   time  device  method  path  user-agent
# for the last N requests (default 40). An address the tailnet does not know right now prints as itself.
# With no request in the log it prints "No sync was seen".
#
# usage: contacts-syncs [N]
# env:   RADICALE_LOG (the log), TAILSCALE (the CLI), CONTACTS_SYNCS_STATUS (a saved `tailscale status --json`, for tests)
set -euo pipefail
n=${1:-40}
case $n in '' | *[!0-9]*) echo "usage: contacts-syncs [N]" >&2; exit 2 ;; esac
log=${RADICALE_LOG:?RADICALE_LOG is not set}

if [ -n "${CONTACTS_SYNCS_STATUS:-}" ]; then status=$(cat "$CONTACTS_SYNCS_STATUS")
else status=$("${TAILSCALE:-tailscale}" status --json)
fi
# One "address<TAB>name" line for this machine and each peer, every address it has (IPv4 and IPv6).
nodes=$(mktemp); trap 'rm -f "$nodes"' EXIT
printf '%s' "$status" | jq -r > "$nodes" '
  [.Self] + [(.Peer // {})[]] | .[]
  | (.DNSName // "" | sub("\\.$"; "") | split(".")[0]) as $dns
  | (if $dns != "" then $dns else .HostName end) as $name
  | (.TailscaleIPs // [])[] | "\(.)\t\($name)"'

# grep answers 1 when no line matches: that is an answer here, not an error.
seen=$({ [ -f "$log.1" ] && cat "$log.1"; [ -f "$log" ] && cat "$log"; true; } \
  | { grep -F ' request for ' | grep -F ' received from ' || [ $? = 1 ]; })
if [ -z "$seen" ]; then echo "No sync was seen"; exit 0; fi

printf '%s\n' "$seen" | tail -n "$n" \
  | LC_ALL=C awk -F '\t' '
      FILENAME == ARGV[1] { if ($1 != "") name[$1] = $2; next }
      {
        t = substr($0, 2, 19)
        m = $0; sub(/^[^]]*\] \[[^]]*\] \[INFO\] /, "", m); split(m, w, " "); method = w[1]
        p = m; sub(/^[A-Z]+ request for \047/, "", p); sub(/\047.*/, "", p)
        ip = ""; if (match($0, /forwarded for \047[^\047]*\047/)) { ip = substr($0, RSTART + 15, RLENGTH - 16); sub(/,.*/, "", ip) }
        ua = "-"; if (match($0, / using \047.*\047/)) ua = substr($0, RSTART + 8, RLENGTH - 9)
        dev = (ip == "") ? "local" : ((ip in name) ? name[ip] : ip)
        printf "%s  %s  %s  %s  %s\n", t, dev, method, p, ua
      }' "$nodes" -
