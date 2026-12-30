# pathwatch

**Scheduled network path probes with automatic incident snapshots.**

Uptime checks tell you a server is up. pathwatch tells you whether a real transfer over the real path completes at a usable speed right now. And when it doesn't, it captures the evidence at that moment, while the problem is still happening.

Plain bash + systemd. Optional Telegraf + InfluxDB + Grafana for dashboards.

---

## Why

Intermittent network problems are the hardest to fix, because they are gone by the time anyone looks:

- users report "sometimes nothing loads", but ping and uptime monitoring stay green;
- every manual test after a complaint comes back fine;
- the one TCP flow that stalled for 8 seconds left no trace.

pathwatch measures what users actually experience, on a schedule, and takes a diagnostic snapshot on its own as soon as something degrades.

It was built for a real investigation. That story is told in [Case 01 — "Ping is green, throughput is dead"](https://github.com/layer9ops/case-studies/tree/main/case-01-intermittent-throughput). A longer write-up is [on dev.to](https://dev.to/layer9ops/ping-was-green-throughput-was-dead-catching-an-intermittent-network-problem-between-two-vps-c86).

## How it works

```mermaid
flowchart LR
    T[systemd timer<br/>every 5 min] --> P[pathwatch.sh]
    P --> H[http probes<br/>download · connect · TTFB · Mbit/s]
    P --> C[tcp probes<br/>connect time]
    P --> S[host metrics<br/>CPU steal · retransmits · traffic]
    H & C & S --> F[(CSV + InfluxDB<br/>line protocol)]
    F --> TG[Telegraf] --> I[(InfluxDB)] --> G[Grafana]
    H & C -->|degraded| X[pathwatch-snapshot.sh]
    X --> R["incident folder:<br/>mtr ICMP + TCP · ss -ti · curl timing<br/>vmstat · top · dmesg · your commands"]
    X -.->|optional| N[Telegram / webhook]
```

A probe is **degraded** when it fails, falls below an absolute floor, or drops below 30% of its own median over the last day. Because each probe is compared with its own history, a path that is normally slow does not trigger alerts.

On degradation pathwatch:

1. records the incident (`incidents.log` and a `pathwatch_incident` metric for Grafana);
2. saves a snapshot to `/var/lib/pathwatch/incidents/<time>-<node>/`, at most once per 30 minutes:

   | File | What it shows |
   |---|---|
   | `10_iface_rate`, `11_vmstat`, `12_top` | Was the host busy or the link saturated? Taken first, before the snapshot adds load. Watch the `st` (steal) column. |
   | `31_ss_<host>` | Live TCP sockets to each target: rtt, cwnd, retransmits. |
   | `32_mtr_icmp_*`, `33_mtr_tcp_*` | Where on the path loss and latency start, over ICMP and over the real TCP port. |
   | `4x_curl_<probe>` | Each http probe again, larger, with DNS · connect · TLS · TTFB · total split out. |
   | `60_extra_*` | Output of your own commands (`SNAPSHOT_EXTRA`), e.g. application logs. |

3. optionally asks peer machines to take a snapshot at the same moment (`SNAPSHOT_PEERS`), so you see both ends of the path;
4. optionally notifies Telegram or any Slack-compatible webhook.

## Quick start

On every machine you want to measure from (Debian/Ubuntu; RHEL-family should work but is less tested):

```bash
git clone https://github.com/layer9ops/pathwatch.git
cd pathwatch
sudo ./install.sh
sudo nano /etc/pathwatch.conf          # define your probes
sudo /opt/pathwatch/pathwatch.sh       # test run
sudo systemctl enable --now pathwatch.timer
```

A test run prints a summary:

```
probe,ok,connect_ms,ttfb_ms,total_ms,mbps,note
cdn,1,4.12,38.55,151.73,708.42,rc=0 http=200 bytes=10000000
backend,1,31.08,0,31.08,0,tcp backend.example.com:443
OK
```

Results accumulate in `/var/lib/pathwatch/probes.csv`, so pathwatch is useful even without a dashboard.

## Configuration

`/etc/pathwatch.conf` is a sourced bash file. The important part is `PROBES`, one probe per line:

```bash
PROBES="
cdn        | http | https://speed.cloudflare.com/__down?bytes=10000000 | bytes=10000000
backend    | tcp  | backend.example.com:443                             | max_ms=300
via_proxy  | http | https://speed.cloudflare.com/__down?bytes=10000000 | bytes=10000000 | proxy=socks5h://127.0.0.1:1080
api        | http | https://api.example.com/health                      | min_mbps=0 | header=Authorization: Bearer xyz
"
```

| Type | Target | Options |
|---|---|---|
| `http` | URL to download | `bytes=N` require N bytes · `proxy=URL` · `min_mbps=N` per-probe floor · `header=H: v` |
| `tcp` | `host:port` | `max_ms=N` degraded above this connect time |

A probe through a proxy (`via_proxy` above) measures a tunnel end to end. Put a direct probe to the same URL next to it, and you can tell whether a slowdown is in the tunnel or in the network behind it.

Everything else (thresholds, cooldown, retention, notifications, extra snapshot commands) is documented inline in [`pathwatch.conf.example`](pathwatch.conf.example).

### Choosing probe size and interval

**Small probes lie.** A 2 MB download over a 40 ms path never leaves TCP slow start. It reports around 16 Mbit/s on a 1 Gbit/s link and makes a healthy path look broken. Use about 10 MB for paths in the hundreds of Mbit/s.

**Large probes cost traffic.** One 10 MB probe every 5 minutes is about 86 GB per month per machine. On metered plans, use fewer download probes, a longer timer interval (`OnCalendar=*:0/15`), or keep the large probe on one machine and use `tcp` probes elsewhere.

## Dashboards (optional)

`stack/` contains InfluxDB 2 + Grafana in Docker, with the data source and a 12-panel dashboard provisioned automatically: throughput, failed probes, TTFB, TCP connect, ping RTT and loss, retransmits, CPU steal, traffic, incidents, load, TCP connections.

```bash
cd stack
cp .env.example .env && nano .env      # openssl rand -hex 32 for the secrets
docker compose up -d
ssh -L 3300:127.0.0.1:3300 user@this-host    # then open http://localhost:3300
```

On each probing machine, install Telegraf, use [`telegraf/telegraf.conf`](telegraf/telegraf.conf) (set `node`, the InfluxDB address and the token in `/etc/default/telegraf`), and allow the machine to reach port 8086 in your firewall. Both containers use host networking, so the host firewall applies to them. Docker-published ports would bypass it.

## Files

```
pathwatch.sh            probe runner (systemd timer)
pathwatch-snapshot.sh   incident snapshot, also usable by hand
pathwatch.conf.example  configuration with every option explained
install.sh / uninstall.sh
systemd/  logrotate/  telegraf/  stack/
```

Data lives in `/var/lib/pathwatch/`: `probes.csv`, `sys.csv`, `metrics.influx`, `incidents.log`, `incidents/`.

## Requirements

bash 4+, curl, iproute2 (`ss`, `ip`), procps, flock, mtr (optional, recommended). The systemd service runs as root by default, mainly for mtr's TCP mode and for reading the journal in snapshots.

## License

MIT
