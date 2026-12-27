#!/usr/bin/env bash
# pathwatch — diagnostic snapshot.
# Called by pathwatch.sh when a probe degrades. Can also be run by hand:
#   /opt/pathwatch/pathwatch-snapshot.sh "manual check"
#
# Collects, into $DATA_DIR/incidents/<time>-<node>/ :
#   - system state first (before we add load): CPU steal, load, interface rate, TCP counters
#   - per probe target: TCP socket details (ss -ti), mtr over ICMP and TCP
#   - a repeat of every http probe with a full curl timing breakdown
#   - your own extra commands (SNAPSHOT_EXTRA in the config)
set -uo pipefail

CONF="${PATHWATCH_CONF:-/etc/pathwatch.conf}"
# shellcheck source=/dev/null
. "$CONF"
NODE_NAME="${NODE_NAME:-$(hostname -s)}"
DATA_DIR="${DATA_DIR:-/var/lib/pathwatch}"
REASON="${1:-manual run}"
SNAPSHOT_TIMEOUT="${SNAPSHOT_TIMEOUT:-90}"
MTR_COUNT="${MTR_COUNT:-40}"
NET_IF="${NET_IF:-$(ip route show default 2>/dev/null | awk '{for(i=1;i<NF;i++) if($i=="dev"){print $(i+1); exit}}')}"
export NET_IF

trim() { local v=$1; v=${v#"${v%%[![:space:]]*}"}; v=${v%"${v##*[![:space:]]}"}; printf '%s' "$v"; }
run() {  # <file> <timeout> <command...>
  local f=$1 to=$2; shift 2
  { echo "### $(date -Is)  \$ $*"; timeout "$to" "$@" 2>&1; echo "### rc=$?"; echo; } >> "$DIR/$f.txt"
}
have() { command -v "$1" >/dev/null 2>&1; }
iface_bytes() { sed 's/:/ /' /proc/net/dev | awk -v i="$NET_IF" '$1==i{print $2, $10}'; }
iface_rate() {
  local a b
  read -r -a a < <(iface_bytes); sleep 5; read -r -a b < <(iface_bytes)
  awk -v r=$(( ${b[0]:-0} - ${a[0]:-0} )) -v t=$(( ${b[1]:-0} - ${a[1]:-0} )) \
    'BEGIN{printf "%s: rx %.2f Mbit/s, tx %.2f Mbit/s (5 s average)\n", ENVIRON["NET_IF"], r*8/5/1e6, t*8/5/1e6}'
}
safe() { printf '%s' "$1" | tr -c 'A-Za-z0-9._-' '_'; }   # string -> file-name-safe

DIR="$DATA_DIR/incidents/$(date +%Y%m%d-%H%M%S)-$(safe "$NODE_NAME")"
mkdir -p "$DIR"
exec 2>>"$DIR/_errors.log"

{
  echo "Node:   $NODE_NAME"
  echo "Time:   $(date -Is)"
  echo "Reason: $REASON"
} > "$DIR/00_reason.txt"

# ---------- 1. System state, before we load the link ----------
iface_rate > "$DIR/10_iface_rate.txt" 2>&1
run 11_vmstat 15 vmstat -w 1 5              # "st" column = CPU steal
run 12_top 10 top -bn1 -w 200
run 13_mem 5 free -m
run 13_mem 5 cat /proc/loadavg
run 14_ip_link 5 ip -s link show "$NET_IF"
run 15_ss_summary 5 ss -s
have nstat && run 16_nstat 5 nstat -az
if [[ -r /proc/sys/net/netfilter/nf_conntrack_count ]]; then
  run 17_conntrack 5 cat /proc/sys/net/netfilter/nf_conntrack_count /proc/sys/net/netfilter/nf_conntrack_max
fi
if have docker; then
  run 20_docker 20 docker ps -a
  run 20_docker 30 docker stats --no-stream
fi
run 22_dmesg 5 bash -c "dmesg -T 2>/dev/null | tail -n 80"
have journalctl && run 23_journal 15 journalctl -p warning --since "-20min" --no-pager -n 200

# ---------- 2. Network paths to every probe target ----------
# Build "host port" pairs from the probes (+ SNAPSHOT_HOSTS: "host[:port] ...")
TARGETS=()
HTTP_PROBES=()
while IFS='|' read -r name type target rest; do
  name=$(trim "$name"); type=$(trim "${type:-}"); target=$(trim "${target:-}")
  [[ -z $name || $name == \#* ]] && continue
  [[ $name =~ ^[A-Za-z0-9_.-]+$ ]] || continue
  case "$type" in
    http)
      HTTP_PROBES+=("$name|$target|${rest:-}")
      hp=$(awk -F/ '{print $3}' <<<"$target"); h=${hp%%:*}
      if [[ $hp == *:* ]]; then p=${hp##*:}; elif [[ $target == https:* ]]; then p=443; else p=80; fi
      TARGETS+=("$h $p") ;;
    tcp)
      TARGETS+=("${target%:*} ${target##*:}") ;;
  esac
done <<<"$PROBES"
for hp in ${SNAPSHOT_HOSTS:-}; do
  if [[ $hp == *:* ]]; then TARGETS+=("${hp%:*} ${hp##*:}"); else TARGETS+=("$hp 443"); fi
done
mapfile -t TARGETS < <(printf '%s\n' "${TARGETS[@]}" | awk 'NF && !seen[$0]++')

MTR=(mtr -rwbz -c "$MTR_COUNT" -i 0.5)
for t in "${TARGETS[@]}"; do
  read -r h p <<<"$t"
  f=$(safe "$h")
  run "30_dns_${f}" 15 bash -c "time getent ahosts '$h' | awk '{print \$1}' | sort -u"
  for ip in $(getent ahosts "$h" 2>/dev/null | awk '{print $1}' | sort -u | head -3); do
    run "31_ss_${f}" 10 ss -tin dst "$ip"     # rtt, retransmits, cwnd of live connections
  done
  if have mtr; then
    run "32_mtr_icmp_${f}" 150 "${MTR[@]}" "$h" &
    run "33_mtr_tcp_${f}_${p}" 150 "${MTR[@]}" --tcp --port "$p" "$h" &
  fi
done
wait

# ---------- 3. Repeat every http probe with a full timing breakdown ----------
i=0
for hp in "${HTTP_PROBES[@]}"; do
  IFS='|' read -r name url rest <<<"$hp"
  args=()
  IFS='|' read -r -a opts <<<"$rest"
  for o in "${opts[@]}"; do
    o=$(trim "$o")
    case "$o" in
      proxy=*)  args+=(--proxy "${o#proxy=}") ;;
      bytes=*)  args+=(-r "0-$(( ${o#bytes=} * ${SNAPSHOT_BYTES_FACTOR:-2} - 1 ))") ;;
      header=*) args+=(-H "${o#header=}") ;;
    esac
  done
  i=$((i+1))
  run "4${i}_curl_$(safe "$name")" "$SNAPSHOT_TIMEOUT" curl -sL -o /dev/null --max-time "$((SNAPSHOT_TIMEOUT-10))" --connect-timeout 10 \
    -w 'http=%{http_code} dns=%{time_namelookup}s connect=%{time_connect}s tls=%{time_appconnect}s ttfb=%{time_starttransfer}s total=%{time_total}s bytes=%{size_download} speed=%{speed_download}B/s remote=%{remote_ip}\n' \
    "${args[@]}" "$url"
done

# ---------- 4. Your own commands ----------
n=0
while IFS= read -r cmd; do
  cmd=$(trim "$cmd"); [[ -z $cmd || $cmd == \#* ]] && continue
  n=$((n+1)); run "60_extra_${n}" 60 bash -c "$cmd"
done <<<"${SNAPSHOT_EXTRA:-}"

run 90_probes_tail 5 tail -n 30 "$DATA_DIR/probes.csv"
run 91_sys_tail 5 tail -n 30 "$DATA_DIR/sys.csv"
ls -la "$DIR" > "$DIR/99_files.txt"
echo "$DIR"
