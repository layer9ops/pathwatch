#!/usr/bin/env bash
# pathwatch — scheduled network path probes with automatic incident snapshots.
#
# Runs every few minutes from a systemd timer. For each probe in the config it
# measures the real path (a download, or a TCP connect), writes the result to
# CSV and to an InfluxDB line-protocol file, and decides whether the result is
# degraded: below an absolute floor, or far below the probe's own recent median.
# On degradation it collects a diagnostic snapshot (pathwatch-snapshot.sh)
# while the problem is still happening.
#
# Config: /etc/pathwatch.conf   (override with PATHWATCH_CONF=...)
set -uo pipefail

CONF="${PATHWATCH_CONF:-/etc/pathwatch.conf}"
if [[ ! -r "$CONF" ]]; then echo "Config not found: $CONF" >&2; exit 1; fi
# shellcheck source=/dev/null
. "$CONF"

NODE_NAME="${NODE_NAME:-$(hostname -s)}"
: "${PROBES:?PROBES is not set in $CONF}"
DATA_DIR="${DATA_DIR:-/var/lib/pathwatch}"
CURL_TIMEOUT="${CURL_TIMEOUT:-60}"
TCP_TIMEOUT="${TCP_TIMEOUT:-5}"
ABS_MIN_MBPS="${ABS_MIN_MBPS:-3}"
REL_RATIO="${REL_RATIO:-0.3}"
BASELINE_SAMPLES="${BASELINE_SAMPLES:-288}"
MIN_BASELINE="${MIN_BASELINE:-12}"
INCIDENT_PROBES="${INCIDENT_PROBES:-}"
INCIDENT_COOLDOWN_MIN="${INCIDENT_COOLDOWN_MIN:-30}"
RETENTION_DAYS="${RETENTION_DAYS:-14}"
NET_IF="${NET_IF:-$(ip route show default 2>/dev/null | awk '{for(i=1;i<NF;i++) if($i=="dev"){print $(i+1); exit}}')}"

SCRIPT_DIR="$(cd "$(dirname "$(readlink -f "$0")")" && pwd)"
CSV="$DATA_DIR/probes.csv"
SYS_CSV="$DATA_DIR/sys.csv"
INFLUX="$DATA_DIR/metrics.influx"
STATE="$DATA_DIR/state"
INC_DIR="$DATA_DIR/incidents"

mkdir -p "$STATE" "$INC_DIR"
chmod 755 "$DATA_DIR"
touch "$INFLUX"; chmod 644 "$INFLUX"

exec 9>"$STATE/lock"
flock -n 9 || { echo "Already running" >&2; exit 0; }

[[ -s "$CSV" ]] || echo "time,epoch,node,probe,ok,connect_ms,ttfb_ms,total_ms,mbps,note" > "$CSV"
[[ -s "$SYS_CSV" ]] || echo "time,epoch,node,steal_pct,load1,rx_mbps,tx_mbps,retrans_pct,tcp_estab" > "$SYS_CSV"

NOW_EPOCH=$(date +%s)
NOW_ISO=$(date -Is)
NOW_NS="${NOW_EPOCH}000000000"
BAD=()          # "probe: reason"
ALL_NAMES=()

calc() { awk "BEGIN{printf \"%.2f\", $1}"; }
lt()   { awk -v a="$1" -v b="$2" 'BEGIN{exit !(a+0 < b+0)}'; }
trim() { local v=$1; v=${v#"${v%%[![:space:]]*}"}; v=${v%"${v##*[![:space:]]}"}; printf '%s' "$v"; }
tag()  { local v=${1//\\/\\\\}; v=${v// /\\ }; v=${v//,/\\,}; v=${v//=/\\=}; printf '%s' "$v"; }  # influx tag escaping

notify() {
  local msg=$1
  if [[ -n "${TG_BOT_TOKEN:-}" && -n "${TG_CHAT_ID:-}" ]]; then
    curl -sf -m 15 -o /dev/null ${NOTIFY_PROXY:+--proxy "$NOTIFY_PROXY"} \
      --data-urlencode "chat_id=${TG_CHAT_ID}" --data-urlencode "text=${msg}" \
      "https://api.telegram.org/bot${TG_BOT_TOKEN}/sendMessage" || true
  fi
  if [[ -n "${WEBHOOK_URL:-}" ]]; then   # Slack/Mattermost/Discord-compatible {"text": "..."}
    local json; json=$(printf '%s' "$msg" | sed 's/\\/\\\\/g; s/"/\\"/g')
    curl -sf -m 15 -o /dev/null ${NOTIFY_PROXY:+--proxy "$NOTIFY_PROXY"} \
      -H 'Content-Type: application/json' -d "{\"text\":\"${json}\"}" "$WEBHOOK_URL" || true
  fi
}

median_of() {  # prints "<count> <median>" over successful runs of a probe
  awk -F, -v t="$1" '$4==t && $5==1 {print $9}' "$CSV" | tail -n "$BASELINE_SAMPLES" | sort -g |
    awk '{a[NR]=$1} END{if(NR==0){print "0 0"; exit} m=(NR%2)?a[(NR+1)/2]:(a[NR/2]+a[NR/2+1])/2; print NR, m}'
}

judge_speed() {  # <probe> <ok> <mbps> <min_mbps>
  local t=$1 ok=$2 m=$3 floor=$4 n med
  if [[ $ok != 1 ]]; then BAD+=("$t: failed or timed out"); return; fi
  if lt "$m" "$floor"; then BAD+=("$t: ${m} Mbit/s below floor ${floor}"); return; fi
  read -r n med < <(median_of "$t")
  if (( n >= MIN_BASELINE )) && lt "$m" "$(calc "$med*$REL_RATIO")"; then
    BAD+=("$t: ${m} Mbit/s vs median ${med}")
  fi
}

write_probe() {  # <probe> <ok> <connect_ms> <ttfb_ms> <total_ms> <mbps> <note>
  local note=${7//,/;}
  echo "$NOW_ISO,$NOW_EPOCH,$NODE_NAME,$1,$2,$3,$4,$5,$6,$note" >> "$CSV"
  echo "pathwatch_probe,node=$(tag "$NODE_NAME"),probe=$(tag "$1") ok=${2}i,connect_ms=$3,ttfb_ms=$4,total_ms=$5,mbps=$6 $NOW_NS" >> "$INFLUX"
}

# http probe: download <url> and measure transfer speed after the first byte.
# options: proxy=<url>  bytes=<N> (request a range of N bytes and require them)
#          min_mbps=<N> (per-probe floor)  header=<H: v>
http_probe() {
  local t=$1 url=$2; shift 2
  local proxy="" bytes="" floor="$ABS_MIN_MBPS" extra=() o
  for o in "$@"; do
    case "$o" in
      proxy=*)    proxy=${o#proxy=} ;;
      bytes=*)    bytes=${o#bytes=} ;;
      min_mbps=*) floor=${o#min_mbps=} ;;
      header=*)   extra+=(-H "${o#header=}") ;;
      '') ;;
      *) echo "probe $t: unknown option '$o'" >&2 ;;
    esac
  done
  [[ -n $proxy ]] && extra+=(--proxy "$proxy")
  [[ -n $bytes ]] && extra+=(-r "0-$((bytes-1))")

  local out rc code tc ts tt sz sp ok=0 mbps
  out=$(curl -sL -o /dev/null --max-time "$CURL_TIMEOUT" --connect-timeout 10 \
      -w '%{http_code} %{time_connect} %{time_starttransfer} %{time_total} %{size_download} %{speed_download}' \
      "${extra[@]}" "$url" 2>/dev/null)
  rc=$?
  read -r code tc ts tt sz sp <<<"$out"
  code=${code:-000}; tc=${tc:-0}; ts=${ts:-0}; tt=${tt:-0}; sz=${sz:-0}; sp=${sp:-0}
  mbps=$(awk -v sz="$sz" -v ts="$ts" -v tt="$tt" -v sp="$sp" \
    'BEGIN{d=tt-ts; v=(d>0.01)? sz*8/d/1e6 : sp*8/1e6; printf "%.2f", v}')
  if (( rc == 0 )) && [[ $code == 2?? ]] && (( sz > 0 )); then
    ok=1
    if [[ -n $bytes ]] && lt "$sz" "$(calc "$bytes*0.9")"; then ok=0; fi
  fi
  judge_speed "$t" "$ok" "$mbps" "$floor"   # before writing, so this run is not in its own median
  write_probe "$t" "$ok" "$(calc "$tc*1000")" "$(calc "$ts*1000")" "$(calc "$tt*1000")" "$mbps" "rc=$rc http=$code bytes=$sz"
}

# tcp probe: time to open a TCP connection to host:port.  options: max_ms=<N>
tcp_probe() {
  local t=$1 target=$2; shift 2
  local h=${target%:*} p=${target##*:} max_ms="" o s e ms ok=1
  for o in "$@"; do case "$o" in max_ms=*) max_ms=${o#max_ms=} ;; '') ;; *) echo "probe $t: unknown option '$o'" >&2 ;; esac; done
  s=$(date +%s%N)
  if timeout "$TCP_TIMEOUT" bash -c "exec 3<>/dev/tcp/$h/$p" 2>/dev/null; then
    e=$(date +%s%N); ms=$(calc "($e-$s)/1000000")
    if [[ -n $max_ms ]] && lt "$max_ms" "$ms"; then BAD+=("$t: TCP connect ${ms} ms above ${max_ms}"); fi
  else
    ok=0; ms=-1; BAD+=("$t: no TCP connection to $h:$p")
  fi
  write_probe "$t" "$ok" "$ms" 0 "$ms" 0 "tcp $h:$p"
}

sys_metrics() {
  local a b i tot=0 steal load1 rx tx outs retr estab rxm=0 txm=0 rp=0
  read -r -a a < <(grep '^cpu ' /proc/stat); sleep 2; read -r -a b < <(grep '^cpu ' /proc/stat)
  for i in 1 2 3 4 5 6 7 8; do tot=$(( tot + ${b[i]:-0} - ${a[i]:-0} )); done
  steal=$(calc "($tot>0) ? $(( ${b[8]:-0} - ${a[8]:-0} ))*100/$tot : 0")
  load1=$(cut -d' ' -f1 /proc/loadavg)
  read -r rx tx < <(sed 's/:/ /' /proc/net/dev | awk -v i="$NET_IF" '$1==i{print $2, $10}')
  read -r outs retr estab < <(awk '/^Tcp:/{ if(!h){for(i=1;i<=NF;i++)k[i]=$i; h=1}
      else {for(i=1;i<=NF;i++)v[k[i]]=$i; print v["OutSegs"], v["RetransSegs"], v["CurrEstab"]}}' /proc/net/snmp)
  rx=${rx:-0}; tx=${tx:-0}; outs=${outs:-0}; retr=${retr:-0}; estab=${estab:-0}
  if [[ -r "$STATE/sys_prev" ]]; then
    local pe prx ptx pouts pretr dt
    read -r pe prx ptx pouts pretr < "$STATE/sys_prev"
    dt=$(( NOW_EPOCH - pe ))
    if (( dt > 0 && rx >= prx && tx >= ptx )); then
      rxm=$(calc "($rx-$prx)*8/$dt/1000000"); txm=$(calc "($tx-$ptx)*8/$dt/1000000")
    fi
    if (( outs > pouts && retr >= pretr )); then rp=$(calc "($retr-$pretr)*100/($outs-$pouts)"); fi
  fi
  echo "$NOW_EPOCH $rx $tx $outs $retr" > "$STATE/sys_prev"
  echo "$NOW_ISO,$NOW_EPOCH,$NODE_NAME,$steal,$load1,$rxm,$txm,$rp,$estab" >> "$SYS_CSV"
  echo "pathwatch_sys,node=$(tag "$NODE_NAME") steal_pct=$steal,load1=$load1,rx_mbps=$rxm,tx_mbps=$txm,retrans_pct=$rp,tcp_estab=${estab}i $NOW_NS" >> "$INFLUX"
}

handle_incident() {
  local trig=() b name reason last=0 watch=" ${INCIDENT_PROBES:-${ALL_NAMES[*]}} "
  for b in "${BAD[@]}"; do
    name=${b%%:*}
    [[ $watch == *" $name "* ]] && trig+=("$b")
  done
  if (( ${#trig[@]} == 0 )); then
    echo "pathwatch_incident,node=$(tag "$NODE_NAME") active=0i $NOW_NS" >> "$INFLUX"; return
  fi
  echo "pathwatch_incident,node=$(tag "$NODE_NAME") active=1i $NOW_NS" >> "$INFLUX"
  reason=$(printf '%s; ' "${trig[@]}"); reason=${reason%; }
  echo "$NOW_ISO DEGRADED: $reason" >> "$DATA_DIR/incidents.log"
  [[ -r "$STATE/last_incident" ]] && last=$(<"$STATE/last_incident")
  (( NOW_EPOCH - last < INCIDENT_COOLDOWN_MIN * 60 )) && return   # a snapshot was taken recently
  echo "$NOW_EPOCH" > "$STATE/last_incident"
  notify "⚠️ pathwatch ${NODE_NAME}: ${reason}"

  # Optional: ask peers to take a snapshot at the same moment (needs SSH keys)
  local peer pids=()
  for peer in ${SNAPSHOT_PEERS:-}; do
    ssh -o BatchMode=yes -o ConnectTimeout=10 -o StrictHostKeyChecking=accept-new "$peer" \
      "/opt/pathwatch/pathwatch-snapshot.sh $(printf %q "requested by ${NODE_NAME}: ${reason}")" >/dev/null 2>&1 &
    pids+=($!)
  done
  "$SCRIPT_DIR/pathwatch-snapshot.sh" "$reason" >/dev/null
  (( ${#pids[@]} )) && wait "${pids[@]}"
}

# ---------- run probes ----------
while IFS='|' read -r name type target o1 o2 o3 o4; do
  name=$(trim "$name"); type=$(trim "${type:-}"); target=$(trim "${target:-}")
  o1=$(trim "${o1:-}"); o2=$(trim "${o2:-}"); o3=$(trim "${o3:-}"); o4=$(trim "${o4:-}")
  [[ -z $name || $name == \#* ]] && continue
  if [[ ! $name =~ ^[A-Za-z0-9_.-]+$ ]]; then echo "skip probe '$name': use letters, digits, _ . -" >&2; continue; fi
  ALL_NAMES+=("$name")
  case "$type" in
    http) http_probe "$name" "$target" "${o1:-}" "${o2:-}" "${o3:-}" "${o4:-}" ;;
    tcp)  tcp_probe  "$name" "$target" "${o1:-}" "${o2:-}" "${o3:-}" "${o4:-}" ;;
    *)    echo "skip probe '$name': unknown type '$type' (use http or tcp)" >&2 ;;
  esac
done <<<"$PROBES"

sys_metrics
handle_incident
find "$INC_DIR" -mindepth 1 -maxdepth 1 -type d -mtime +"$RETENTION_DAYS" -exec rm -rf {} + 2>/dev/null

# Short summary (visible on manual runs and in journalctl -u pathwatch)
echo "probe,ok,connect_ms,ttfb_ms,total_ms,mbps,note"
grep ",$NOW_EPOCH,$NODE_NAME," "$CSV" | cut -d, -f4-
if (( ${#BAD[@]} )); then printf 'DEGRADED: %s\n' "${BAD[@]}"; else echo "OK"; fi
exit 0
