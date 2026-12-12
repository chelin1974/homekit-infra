#!/usr/bin/env bash
#
# homekit-k8s-fix-hosts.sh - fix the two things that stop the k3s bridges recording metrics.
#
#   1. SPAN: the panels are listed by serial only, so the bridge connects to
#      span-<serial>.local. Pods resolve names through CoreDNS, which cannot do mDNS, so both
#      panels stay disconnected (stale accessories, and nothing for the exporter to send).
#      This resolves each panel's IPv4 address on this Mac, where Bonjour works, and writes it
#      into the panel's "host" in the PVC copy of the config.
#   2. All three: "prometheusUrl" says localhost; spell out 127.0.0.1.
#
# Only the copies in the PVCs are changed; the configs in the repos' data/ are untouched.
# A bridge is restarted only if its config changed. Run it again any time a panel's IP changes.
#
#   ./homekit-k8s-fix-hosts.sh            do it
#   DRY_RUN=1 ./homekit-k8s-fix-hosts.sh  show what would change

set -euo pipefail

KCTX="${KCTX:-colima}"
NS="${NS:-homekit}"
PROM="${PROM:-http://127.0.0.1:9090}"
DRY_RUN="${DRY_RUN:-0}"

if [ -t 1 ]; then
  BOLD=$'\033[1m'; RED=$'\033[31m'; GRN=$'\033[32m'; YEL=$'\033[33m'; OFF=$'\033[0m'
else
  BOLD=""; RED=""; GRN=""; YEL=""; OFF=""
fi
head2() { printf '\n%s%s%s\n' "$BOLD" "$*" "$OFF"; }
ok()    { printf '  %s✓%s %s\n' "$GRN" "$OFF" "$*"; }
warn()  { printf '  %s!%s %s\n' "$YEL" "$OFF" "$*"; }
bad()   { printf '  %s✗%s %s\n' "$RED" "$OFF" "$*"; }
die()   { printf '%serror:%s %s\n' "$RED" "$OFF" "$*" >&2; exit 1; }

k() { kubectl --context "$KCTX" -n "$NS" "$@"; }

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

# plutil reads a value from a JSON file; empty when the key is absent.
get() { plutil -extract "$1" raw -o - "$2" 2>/dev/null || true; }

# This Mac's view of a .local name: the first IPv4 address Bonjour gives back.
resolve_v4() {
  dscacheutil -q host -a name "$1" 2>/dev/null | awk '/^ip_address:/ {print $2; exit}'
}

pull()    { k exec "deploy/$1" -- cat "/data/$2" > "$WORK/$1.json"; cp "$WORK/$1.json" "$WORK/$1.orig"; }
push()    { k exec -i "deploy/$1" -- sh -c "cat > '/data/$2'" < "$WORK/$1.json"; }
changed() { ! cmp -s "$WORK/$1.json" "$WORK/$1.orig"; }

fix_prometheus_url() {
  local name="$1" url
  url="$(get prometheusUrl "$WORK/$name.json")"
  case "$url" in
    *localhost*)
      plutil -replace prometheusUrl -string "${url/localhost/127.0.0.1}" "$WORK/$name.json"
      ok "$name: prometheusUrl $url -> ${url/localhost/127.0.0.1}" ;;
    "") warn "$name: no prometheusUrl in the config - this bridge records no metrics" ;;
    *)  ok "$name: prometheusUrl $url" ;;
  esac
}

fix_span_hosts() {
  local i=0 serial host name want
  while serial="$(get "panels.$i.serial" "$WORK/span.json")"; [ -n "$serial" ]; do
    name="$(get "panels.$i.name" "$WORK/span.json")"
    host="$(get "panels.$i.host" "$WORK/span.json")"
    want="$(resolve_v4 "span-$serial.local")"
    if [ -z "$want" ]; then
      bad "span: panel ${name:-$i} (span-$serial.local) does not resolve on this Mac - is it online?"
    elif [ "$host" = "$want" ]; then
      ok "span: panel ${name:-$i} already at $want"
    else
      plutil -replace "panels.$i.host" -string "$want" "$WORK/span.json"
      ok "span: panel ${name:-$i} host ${host:-span-$serial.local} -> $want"
    fi
    i=$((i + 1))
  done
  [ "$i" -gt 0 ] || die "span: no panels in the config"
}

wait_ready() {
  k rollout status "deploy/$1" --timeout=180s >/dev/null 2>&1 \
    && ok "$1: restarted and ready" \
    || bad "$1: not ready after 180s - $0 changed only its PVC config; see: kubectl --context $KCTX -n $NS logs deploy/$1"
}

prom_has() {
  curl -fsS -G "$PROM/api/v1/query" --data-urlencode "query=$1" 2>/dev/null \
    | grep -q '"result":\[{'
}

# --------------------------------------------------------------------------- main

command -v kubectl >/dev/null || die "kubectl not found"
k get deploy span daikin cellgate >/dev/null || die "the three Deployments are not all in namespace $NS"

head2 "Reading the configs in the PVCs"
pull span span-home.config.json
pull daikin daikin.config.json
pull cellgate cellgate.config.json
ok "span, daikin, cellgate"

head2 "SPAN panel addresses"
fix_span_hosts

head2 "Metrics endpoint"
fix_prometheus_url span
fix_prometheus_url daikin
fix_prometheus_url cellgate

restart=""
for row in span:span-home.config.json daikin:daikin.config.json cellgate:cellgate.config.json; do
  n="${row%%:*}"; c="${row#*:}"
  changed "$n" || continue
  if [ "$DRY_RUN" = 1 ]; then
    warn "$n: would update /data/$c and restart"
  else
    push "$n" "$c"
    restart="$restart $n"
  fi
done

if [ -z "$restart" ]; then
  head2 "Nothing to restart"
  [ "$DRY_RUN" = 1 ] && exit 0
else
  head2 "Restarting:$restart"
  for n in $restart; do k rollout restart "deploy/$n" >/dev/null; done
  for n in $restart; do wait_ready "$n"; done
fi

head2 "Cloud name resolution from the pods (Daikin, CellGate)"
for n in daikin cellgate; do
  if k exec "deploy/$n" -- getent hosts api.github.com >/dev/null 2>&1; then
    ok "$n: DNS works from the pod"
  else
    bad "$n: the pod cannot resolve public names - CoreDNS or the VM's DNS is broken"
  fi
done

head2 "Waiting for metrics to land in Prometheus (up to 3 minutes)"
for _ in $(seq 1 18); do
  prom_has 'count(span_panel_power_watts)' && prom_has 'count({host_name="colima"})' && break
  sleep 10
done
for m in span_panel_power_watts daikin_mode_active; do
  if prom_has "count($m)"; then ok "$m: recording"; else warn "$m: nothing in the last 5 minutes"; fi
done
if prom_has 'count({service_name="cellgate-home"})'; then
  ok "cellgate-home: recording"
else
  warn "cellgate-home: nothing in the last 5 minutes"
fi

head2 "Recent warnings"
for n in span daikin cellgate; do
  w="$(k logs "deploy/$n" --since=5m 2>/dev/null | grep -E ' (WARN|ERROR) ' | tail -3 | cut -c1-200 || true)"
  if [ -n "$w" ]; then
    warn "$n:"; printf '%s\n' "$w" | sed 's/^/      /'
  else
    ok "$n: none"
  fi
done

printf '\n  Check the SPAN circuits in the Home app, and reserve these panel IPs in UniFi:\n'
i=0
while s="$(get "panels.$i.serial" "$WORK/span.json")"; [ -n "$s" ]; do
  printf '    %s  %s\n' "$(get "panels.$i.host" "$WORK/span.json")" "$(get "panels.$i.name" "$WORK/span.json")"
  i=$((i + 1))
done
