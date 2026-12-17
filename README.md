# homekit-infra

How the HomeKit bridges ([DaikinHome](../DaikinHome), [SpanHome](../SpanHome),
[CellGateHome](../CellGateHome)) and their Prometheus and Grafana run on the Mac mini: in
Colima's k3s, started at boot with nobody logged in.

## Layout

| Path | What |
| --- | --- |
| `bin/homekit-k8s.sh` | Bridges: `migrate` from launchd, `sync` to origin/main, `update` after a local change, `status`, `logs`, `rollback` |
| `bin/homekit-stack-k8s.sh` | Prometheus and Grafana: `migrate` from Docker Compose, `dashboards`, `status`, `rollback` |
| `bin/homekit-k8s-fix-hosts.sh` | Points SPAN at the panels' IPs (pods cannot resolve `.local`) and fixes `prometheusUrl` |
| `bin/remove-docker-desktop.sh` | Uninstalls Docker Desktop, keeping Colima as the only Docker |
| `k8s/bridges/` | The three bridge Deployments and PVCs - written by `homekit-k8s.sh` |
| `k8s/stack/` | Prometheus and Grafana: `config.yaml` (ConfigMaps, PVCs), `prometheus.yaml`, `grafana.yaml` |

Nothing here is secret. The bridges' configs, credentials and HomeKit pairing state live in
their PVCs, not in this repo.

## How it fits together

```
Mac mini (macOS)
├── launchd: com.chelin.colima      colima start at boot (bridged network, k3s)
├── launchd: com.tailscale.tailscaled
├── launchd: GitHub Actions runner
└── Colima VM 192.168.1.190 (bridged onto en0, DHCP reservation in UniFi)
    └── k3s, namespace homekit - every pod hostNetwork
        ├── daikin     HomeKit :51826 on 192.168.1.190, dashboard :8080
        ├── span       HomeKit :51828,                   dashboard :8089
        ├── cellgate   HomeKit :51829,                   dashboard :8090
        ├── prometheus 127.0.0.1:9090 (OTLP receiver; the bridges push here)
        └── grafana    127.0.0.1:3000
```

Colima forwards every port the VM listens on to `127.0.0.1` on the Mac; `tailscale serve`
publishes those on the tailnet:

| Tailnet | Local |
| --- | --- |
| `https://charlies-mac-mini.taild6930a.ts.net/` | Grafana, 127.0.0.1:3000 |
| `:9443` | Daikin, 127.0.0.1:8080 |
| `:8443` | SPAN Breaker Board, 127.0.0.1:8089 |
| `:10000` | CellGate, 127.0.0.1:8090 |

## Things that bit, and why the setup is the way it is

- **HomeKit is mDNS, so the bridges must be on the LAN.** Colima runs bridged
  (`network.mode: bridged`, set when the VM is created - it cannot be changed later) with
  `preferredRoute: true`, and every bridge pod is `hostNetwork`.
- **The bridges must be told which address to advertise.** Without `bindAddress` they pick the
  first interface, which in the VM is the NAT side. `homekit-k8s.sh migrate` sets `bindAddress`
  to the VM's IP in the PVC copy of each config - hence the DHCP reservation.
- **Pods cannot resolve `.local` names.** SPAN panels need a `host` IP each
  (`homekit-k8s-fix-hosts.sh`), also reserved in UniFi.
- **`localhost` is not always 127.0.0.1.** On macOS it resolves to `::1` first, and the
  forwarded ports are IPv4 only. Configs say `127.0.0.1`.
- **Spring Boot trusts `X-Forwarded-For` on Kubernetes.** Through `tailscale serve`, a request
  would look like it came from a tailnet address (100.64/10) and the dashboards would refuse it.
  The Deployments set `SERVER_FORWARD_HEADERS_STRATEGY=NONE`.
- **Only one thing may hold 127.0.0.1:9090 and :3000 on the Mac.** Docker Desktop starting at
  login took them, and Grafana silently showed its stale copy. Docker Desktop is uninstalled.
- **The k3s API port is fixed in `~/.colima/default/colima.yaml`** (`kubernetes.port: 53811`):
  k3s's saved state remembers it, and a different port puts k3s in a restart loop.
- **The Colima LaunchDaemon** runs `colima start` with `KeepAlive.SuccessfulExit=false` (retry
  on failure only), `AbandonProcessGroup` (leave the VM running when `colima start` returns)
  and a `PATH` that includes `/opt/homebrew/bin`, where `kubectl` must be.
- **`sync` refuses rather than resolves.** A dirty tree, a branch other than main, or local
  commits origin does not have all stop it, and the merge is `--ff-only`. It also compiles
  before touching any Deployment, because `build_image` only copies `web/target/<jar>` - a
  sync that pulled and rolled without compiling would ship the previous code and report
  success.
- **FileVault** keeps the disk locked after a power cut until someone unlocks it at the login
  window. For planned reboots use `sudo fdesetup authrestart`.

## Day to day

```bash
bin/homekit-k8s.sh status
bin/homekit-k8s.sh sync                   # fast-forward all three to origin/main, then roll what moved
bin/homekit-k8s.sh sync daikin            # just one
bin/homekit-k8s.sh update span            # after changing SpanHome locally: builds, rolls the image
bin/homekit-k8s.sh logs daikin
bin/homekit-stack-k8s.sh dashboards       # after changing a dashboard in a bridge repo
k9s --context colima -n homekit
```
