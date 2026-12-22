# diskguard

A tiny Docker container that watches the free space of a disk and, when it
drops to a limit (default **10 GB**):

1. **pauses Transmission's downloads**, so the disk cannot fill up, and
2. **sends you a notification** ("Server maintenance needed") via
   [ntfy](https://ntfy.sh) and/or a JSON webhook (for example Home Assistant).

When you have freed up space, it can resume exactly the torrents it paused,
either automatically or with one command. Torrents you stopped yourself are
never touched.

- Alpine based, runs as a non-root user and works with a read-only root filesystem
- Builds locally on the machine that runs it (x86 PC or Raspberry Pi), no registry or accounts needed
- Pure POSIX shell + `curl` + `jq`, no daemon, no database
- Covered by an automated test-suite (see [Development](#development))

---

## Quick start

You need Docker with the compose plugin on the machine whose disk you want to
watch.

```bash
git clone https://github.com/YOURNAME/diskguard.git    # or just unzip the project
cd diskguard
cp .env.example .env
nano .env                  # at least TR_URL and NTFY_URL (or WEBHOOK_URL)
nano docker-compose.yml    # set the disk to watch (see below)
docker compose up -d --build
docker logs -f diskguard
```

In `docker-compose.yml`, change the host path of the disk to watch:

```yaml
      - /mnt/storage:/data:ro
```

Update later: `git pull && docker compose up -d --build`.

Check that everything works:

```bash
docker exec diskguard diskguard status   # free space + is Transmission reachable?
docker exec diskguard diskguard test     # sends a test notification
```

At startup the log tells you whether it could connect to Transmission, for example
`connected to Transmission 4.0.5`.

> **Which disk to mount?** The one that holds your Transmission *incomplete*
> and *download* directories. Mount it read-only (`:ro`); diskguard only reads
> the free space. If the container's own filesystem is detected instead of a
> mounted disk, it logs a warning at startup.

---

## How it works

Every `CHECK_INTERVAL` seconds diskguard reads the free space of `WATCH_PATH`
and is in one of three zones:

```
free space
   │
   │   above MIN_FREE_GB + HYSTERESIS_GB   OK     re-arm the alert,
   │                                              resume torrents if AUTO_RESUME=true
   ├── 15 GB ─────────────────────────────────────────────────────────
   │   between the two limits              HOLD   do nothing
   ├── 10 GB ─────────────────────────────────────────────────────────
   │   at or below MIN_FREE_GB             LOW    stop downloads (every cycle)
   │                                              send ONE notification
   ▼
```

(numbers shown for the default `MIN_FREE_GB=10`, `HYSTERESIS_GB=5`)

Details worth knowing:

- **Only downloads are paused** (downloading and queued-to-download torrents).
  Seeding continues. Set `STOP_SEEDING=true` to pause seeding as well.
- **It re-checks while low**, so torrents that Sonarr/Radarr add, or that you
  start by hand, are stopped again within one interval.
- **It remembers what it stopped** (in the `/state` volume, which survives
  restarts). Resuming starts only those torrents. Anything you had stopped
  yourself stays stopped.
- **One notification per low-space event.** The alert re-arms only after the
  free space climbs above `MIN_FREE_GB + HYSTERESIS_GB`, so a disk hovering
  around 10 GB does not spam you. If sending fails, it is retried every cycle
  until at least one channel accepts it.
- **Fail-safe:** if free space cannot be read, nothing is stopped. If
  Transmission cannot be reached, you still get the notification, and the
  message says that pausing failed.

---

## Configuration

All settings are environment variables (put them in `.env`).

| Variable | Default | Description |
|---|---|---|
| `TR_URL` | `http://localhost:9091/transmission/rpc` | Transmission RPC URL. **Inside the container `localhost` is the container itself**, so set the LAN IP of the Transmission host. |
| `TR_USER` / `TR_PASS` | empty | RPC credentials. Leave empty if RPC authentication is off. |
| `TR_HOST_HEADER` | empty | Send this `Host:` header (see [HTTP 421](#troubleshooting)). Example: `localhost`. |
| `WATCH_PATH` | `/data` | Path **inside the container** of the disk to watch. Normally leave it and change the compose volume instead. |
| `MIN_FREE_GB` | `10` | Pause downloads at or below this many GB free. |
| `HYSTERESIS_GB` | `5` | Space must exceed `MIN_FREE_GB + HYSTERESIS_GB` before the alert re-arms or torrents auto-resume. |
| `CHECK_INTERVAL` | `30` | Seconds between checks (minimum 5). |
| `AUTO_RESUME` | `false` | `true`: resume the torrents diskguard paused once space has recovered. `false`: you resume manually. |
| `STOP_SEEDING` | `false` | `true`: also pause seeding torrents. |
| `NTFY_URL` | empty | Full ntfy topic URL, e.g. `https://ntfy.sh/my-long-random-topic`. |
| `NTFY_TOKEN` | empty | Bearer token for protected ntfy servers. |
| `NTFY_PRIORITY` | `high` | ntfy priority of the low-space alert. |
| `WEBHOOK_URL` | empty | URL that receives a JSON `POST` (Home Assistant etc.). |
| `TZ` | `Etc/UTC` | Time zone for log timestamps. |

Set at least one of `NTFY_URL` / `WEBHOOK_URL`, otherwise diskguard still
pauses downloads but cannot tell you about it (it logs a warning at startup).

Invalid values (for example `CHECK_INTERVAL=abc`) make the container exit with
a clear error message instead of running with surprising defaults.

> `.env` tips: avoid `#` and `$` in passwords, or wrap the value in single quotes.
> If you edit `.env` on Windows, save it with LF line endings (in VS Code: click
> `CRLF` in the status bar and choose `LF`).

### Choosing the interval and limit

A fast connection can fill a disk quickly. 1 Gbit/s is roughly 6.6 GB per minute,
so with `CHECK_INTERVAL=30` the disk can shrink by up to about 3.3 GB between
two checks. The defaults (30 s, 10 GB) leave enough margin for a gigabit line.
On a faster connection, lower `CHECK_INTERVAL` or raise `MIN_FREE_GB`.

---

## Notifications

### ntfy

1. Install the ntfy app and subscribe to a long, random topic name.
2. Put `NTFY_URL=https://ntfy.sh/<that-topic>` in `.env`.
3. `docker exec diskguard diskguard test`

Self-hosted ntfy with access control: also set `NTFY_TOKEN`.

### Webhook / Home Assistant

`WEBHOOK_URL` receives a JSON `POST`:

```json
{
  "event": "low",
  "title": "Server maintenance needed",
  "message": "Only 9.4 GB free on /data (limit 10 GB). Transmission downloads were paused. ...",
  "path": "/data",
  "free_gb": 9.4,
  "min_free_gb": 10
}
```

`event` is `low`, `recovered` (only with `AUTO_RESUME=true`) or `test`.

Home Assistant example (create a secret webhook id and use the URL
`http://<ha-ip>:8123/api/webhook/<id>`):

```yaml
automation:
  - alias: "Diskguard alert"
    triggers:
      - trigger: webhook
        webhook_id: "your-secret-webhook-id"
        allowed_methods: [POST]
        local_only: true
    actions:
      - action: notify.mobile_app_your_phone
        data:
          title: "{{ trigger.json.title }}"
          message: "{{ trigger.json.message }}"
```

---

## Commands

Run them with `docker exec diskguard diskguard <command>`:

| Command | What it does |
|---|---|
| `status` | Free space, thresholds, whether an alert was sent, how many torrents diskguard paused, and whether Transmission is reachable. |
| `resume` | Starts the torrents diskguard paused. Warns you if the disk is still low (they would be paused again). |
| `test` | Sends a test notification to all configured channels. |
| `check` | Runs one check cycle and exits. |
| `run` | The watch loop (the container default). |
| `health` | Exit code 0 if the loop is alive (used by the Docker `HEALTHCHECK`). |

Typical maintenance flow after an alert: free up space, then
`docker exec diskguard diskguard resume`. Or set `AUTO_RESUME=true` and do nothing.

---

## Networking notes

`TR_URL` must be reachable **from inside the diskguard container**.

- **Transmission published on the host** (most common): use the host's LAN IP,
  e.g. `http://192.168.1.50:9091/transmission/rpc`.
- **Transmission behind Gluetun** (`network_mode: service:gluetun`): publish
  `9091:9091` on the **gluetun** service and add `FIREWALL_INPUT_PORTS=9091` to
  its environment, then use the host's LAN IP as above.
- **Same Docker network:** you can use the container name
  (`http://transmission:9091/transmission/rpc`), but see HTTP 421 below.

Diskguard must run on the machine whose disk you want to watch, because it
reads the disk space through the volume you mount.

### Which path to watch (MergerFS, NTFS, multiple disks)

`df` is asked about the mounted path, so you get the free space of whatever
filesystem sits there. With a MergerFS pool that is the combined free space of
the pool. If your downloads land on one specific disk of the pool, mount that
disk's path instead, so you measure the disk that actually fills up.

---

## Troubleshooting

| Symptom (in `docker logs diskguard`) | Cause / fix |
|---|---|
| `cannot reach http://...` | Wrong `TR_URL`, port not published, or a firewall. Remember `localhost` is the container itself. |
| `authentication failed` | `TR_USER` / `TR_PASS` wrong, or RPC authentication is off while credentials are set (clear them). |
| `HTTP 421` or `HTTP 403` | Transmission's **host whitelist**: it only accepts the hostnames listed in `rpc-host-whitelist` (IP addresses are normally accepted). Use the IP address in `TR_URL`, add the hostname to Transmission's `rpc-host-whitelist`, or set `TR_HOST_HEADER=localhost`. A 403 can also mean the container's IP is not in `rpc-whitelist`. |
| `unexpected reply (not a Transmission RPC response...)` | `TR_URL` points at something else (a reverse proxy login page, the web UI path). It must end in `/transmission/rpc` (or your custom RPC path). |
| `WATCH_PATH ... is on the container's own filesystem` | The volume is missing or wrong. Mount the host disk, e.g. `- /mnt/storage:/data:ro`. |
| `cannot read free space ...` | `df` failed on the mount. Torrents are left untouched until it works again. |
| `ntfy notification failed: ... 401/403` | Topic requires auth: set `NTFY_TOKEN`. |
| Container shows `unhealthy` | The watch loop has not run for several intervals. Check the logs. |

Self-signed HTTPS for `TR_URL` is not supported; use the plain `http://` LAN
URL or a reverse proxy with a valid certificate.

---

## What diskguard does *not* do

- It does not delete anything.
- It only controls **Transmission**. Sonarr/Radarr can still grab and queue
  releases; also set *Settings → Media Management → Minimum Free Space* there.
- It watches **one path**. If your incomplete dir and download dir are on
  different disks, run a second instance for the second disk (different
  `container_name`, mount, and `diskguard_state` volume).
- Transmission already writing to disk between two checks cannot be undone;
  size `MIN_FREE_GB` and `CHECK_INTERVAL` accordingly.
- Software, not a safety guarantee: if the notification channel is down and
  nobody reads the container logs, you will not know. Use `docker logs` or a
  container monitor as a second line of defence.

---

## Development

```
diskguard.sh                 the whole program (POSIX sh)
Dockerfile                   Alpine image
docker-compose.yml           builds and runs the image locally
tests/run-tests.sh           test-suite
tests/mock_transmission.py   fake Transmission RPC server + notification sink
tests/bin/df                 fake df used by the tests
```

Run the tests (needs `bash`, `curl`, `jq`, `python3`; `shellcheck` and
`busybox` optional):

```bash
shellcheck -s sh diskguard.sh
bash tests/run-tests.sh                    # dash
SH="busybox sh" bash tests/run-tests.sh    # busybox ash, the shell in the Alpine image
```

The suite starts a mock Transmission server (implementing the real session-id
handshake, basic auth and host check) and covers: all three zones, pausing
only downloads, never resuming torrents you stopped yourself, one alert per
event, alert retry, auto-resume, auth failures, host whitelist, broken `df`,
unreachable Transmission, config validation, health check and clean SIGTERM
shutdown. The mock follows the documented RPC protocol; if your Transmission
version behaves differently, please open an issue.

---

## License

MIT, see [LICENSE](LICENSE).
