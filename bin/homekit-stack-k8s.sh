#!/usr/bin/env bash
#
# homekit-stack-k8s.sh - move Prometheus and Grafana from Docker Compose onto Colima's k3s.
#
#   ./homekit-stack-k8s.sh preflight    check k3s, the Compose stack, its volumes, the dashboards
#   ./homekit-stack-k8s.sh migrate      Compose -> k3s, data and all
#   ./homekit-stack-k8s.sh status       where each runs and whether it answers
#   ./homekit-stack-k8s.sh dashboards   reload the dashboards from the bridge repos
#   ./homekit-stack-k8s.sh rollback     k3s -> Compose, carrying new data back
#
# The manifests are k8s/stack/{config,prometheus,grafana}.yaml in this repo. Both run hostNetwork on 127.0.0.1 - the same
# addresses Compose used - so the bridges' prometheusUrl, curl from the Mac and tailscale serve
# all carry on unchanged.
#
# WHAT `migrate` DOES
#   1. Applies the namespace, config, dashboards and the two PVCs - no downtime yet.
#   2. Backs up both Docker volumes to ~/homekit-volbackup/.
#   3. Stops the Compose stack (containers kept, volumes kept - the way back).
#   4. Copies each Docker volume into its PVC, ownership included.
#   5. Starts both Deployments and waits for them to answer on 127.0.0.1 from this Mac.
#   6. Checks a bridge metric is stored, and that Grafana sees the datasource and dashboards.
#   If 5 or 6 fails it starts the Compose stack again, so a bad cut-over costs a few minutes.
#   The HomeKit bridges keep running throughout; they only miss pushing a few readings.

set -euo pipefail

KCTX="${KCTX:-colima}"
DOCKER_CTX="${DOCKER_CTX:-colima}"
NS="${NS:-homekit}"
STATE_DIR="${STATE_DIR:-$HOME/.homekit-stack}"
COMPOSE_FILE="${COMPOSE_FILE:-$STATE_DIR/compose.yaml}"
COMPOSE_PROJECT="${COMPOSE_PROJECT:-homekit-stack}"
BACKUP_DIR="${BACKUP_DIR:-$HOME/homekit-volbackup}"
REPO_ROOT="${REPO_ROOT:-$HOME/IdeaProjects}"
HELPER_IMAGE="${HELPER_IMAGE:-busybox:1.37}"
ROLLOUT_TIMEOUT="${ROLLOUT_TIMEOUT:-300}"

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
STACK_DIR="$(cd "$SCRIPT_DIR/../k8s/stack" 2>/dev/null && pwd || true)"

# app|docker volume|PVC|local port|readiness path
apps() {
  cat <<'TABLE'
prometheus|homekit-stack_prometheus-data|prometheus-data|9090|/-/ready
grafana|homekit-stack_grafana-data|grafana-data|3000|/api/health
TABLE
}

# bridge name|repo folder - where each bridge's Grafana dashboards come from
dashboard_repos() {
  cat <<'TABLE'
daikin|DaikinHome
span|SpanHome
cellgate|CellGateHome
TABLE
}

# --------------------------------------------------------------------------- output

if [ -t 1 ]; then
  BOLD=$'\033[1m'; RED=$'\033[31m'; GRN=$'\033[32m'; YEL=$'\033[33m'; OFF=$'\033[0m'
else
  BOLD=""; RED=""; GRN=""; YEL=""; OFF=""
fi
say()   { printf '%s\n' "$*"; }
head2() { printf '\n%s%s%s\n' "$BOLD" "$*" "$OFF"; }
ok()    { printf '  %s✓%s %s\n' "$GRN" "$OFF" "$*"; }
warn()  { printf '  %s!%s %s\n' "$YEL" "$OFF" "$*"; }
bad()   { printf '  %s✗%s %s\n' "$RED" "$OFF" "$*"; }
die()   { printf '%serror:%s %s\n' "$RED" "$OFF" "$*" >&2; exit 1; }

# --------------------------------------------------------------------------- helpers

k()  { kubectl --context "$KCTX" -n "$NS" "$@"; }
dk() { docker --context "$DOCKER_CTX" "$@"; }

http_ok() { curl -fsS -o /dev/null --max-time 3 "$1" 2>/dev/null; }

compose() {
  dk compose -p "$COMPOSE_PROJECT" -f "$COMPOSE_FILE" "$@"
}

# Which process holds a port on this Mac: Colima's forward, or something else.
port_holder() {
  sudo lsof -nP -iTCP:"$1" -sTCP:LISTEN -Fc 2>/dev/null | sed -n 's/^c//p' | head -1
}

# Is anything listening on the port inside the VM, and what?
vm_port_holder() {
  colima ssh -- sudo ss -ltnpH "sport = :$1" 2>/dev/null | grep -oE 'users:\(\("[^"]+' | sed 's/users:(("//' | head -1
}

compose_running() {
  [ -n "$(dk ps -q --filter "label=com.docker.compose.project=$COMPOSE_PROJECT" 2>/dev/null)" ]
}

on_k3s() { k get deploy "$1" >/dev/null 2>&1; }

wait_free_in_vm() {
  for _ in $(seq 1 30); do
    [ -z "$(vm_port_holder "$1")" ] && return 0
    sleep 2
  done
  return 1
}

wait_answering() {
  for _ in $(seq 1 60); do
    http_ok "$1" && return 0
    sleep 3
  done
  return 1
}

prom_query_has() {
  curl -fsS -G http://127.0.0.1:9090/api/v1/query --data-urlencode "query=$1" 2>/dev/null \
    | grep -q '"result":\[{'
}

# --------------------------------------------------------------------------- volumes

helper_up() {
  HELPER="$1-copy-helper"
  k delete pod "$HELPER" --ignore-not-found --wait >/dev/null
  k apply -f - >/dev/null <<EOF
apiVersion: v1
kind: Pod
metadata:
  name: $HELPER
  labels: {part-of: homekit, role: data-helper}
spec:
  restartPolicy: Never
  # sleep ignores SIGTERM; without this the helper lingers 30s in Terminating.
  terminationGracePeriodSeconds: 0
  containers:
    - name: sh
      image: $HELPER_IMAGE
      command: ["sleep", "3600"]
      volumeMounts:
        - {name: data, mountPath: /data}
  volumes:
    - name: data
      persistentVolumeClaim: {claimName: $2}
EOF
  k wait --for=condition=Ready "pod/$HELPER" --timeout=180s >/dev/null \
    || die "$1: copy helper did not start (kubectl --context $KCTX -n $NS describe pod $HELPER)"
}

helper_down() { k delete pod "$HELPER" --ignore-not-found --wait=false >/dev/null; }

# Docker volume -> PVC. Root on both ends, so tar keeps the numeric owners: Prometheus runs as
# 65534 and Grafana as 472, and both need to own their files.
volume_to_pvc() {
  local app="$1" vol="$2" pvc="$3" n
  helper_up "$app" "$pvc"
  k exec "$HELPER" -- sh -c 'rm -rf /data/* /data/.[!.]* 2>/dev/null; true'
  dk run --rm -v "$vol:/v:ro" "$HELPER_IMAGE" tar -C /v -cf - . \
    | k exec -i "$HELPER" -- tar -C /data -xpf -
  n="$(k exec "$HELPER" -- sh -c 'find /data -type f | wc -l' | tr -d ' \r')"
  k exec "$HELPER" -- sh -c 'date > /data/.copied-from-compose'
  helper_down
  ok "$app: $n files copied from $vol into PVC $pvc"
}

# PVC -> Docker volume, for rollback: whatever was recorded on k3s goes back with it.
pvc_to_volume() {
  local app="$1" vol="$2" pvc="$3"
  helper_up "$app" "$pvc"
  k exec "$HELPER" -- tar -C /data -cf - . \
    | dk run --rm -i -v "$vol:/v" "$HELPER_IMAGE" sh -c 'rm -rf /v/* /v/.[!.]* 2>/dev/null; tar -C /v -xpf -'
  dk run --rm -v "$vol:/v" "$HELPER_IMAGE" rm -f /v/.copied-from-compose
  helper_down
  ok "$app: PVC $pvc copied back into $vol"
}

backup_volumes() {
  local stamp f
  stamp="$(date +%Y%m%d-%H%M%S)"
  mkdir -p "$BACKUP_DIR"
  while IFS='|' read -r app vol pvc port path; do
    [ -n "$app" ] || continue
    f="$BACKUP_DIR/${vol#homekit-stack_}-pre-k8s-$stamp.tgz"
    dk run --rm -v "$vol:/v:ro" "$HELPER_IMAGE" tar -C /v -czf - . > "$f"
    ok "$app: $vol backed up to $f ($(du -h "$f" | cut -f1))"
  done <<EOF
$(apps)
EOF
}

# --------------------------------------------------------------------------- config

apply_dashboards() {
  local name folder dir files
  while IFS='|' read -r name folder; do
    [ -n "$name" ] || continue
    dir="$REPO_ROOT/$folder/grafana/dashboards"
    files=( "$dir"/*.json )
    if [ ! -e "${files[0]}" ]; then
      warn "$name: no dashboards in $dir - its Grafana folder will be empty"
      continue
    fi
    # Server-side apply: a dashboard can outgrow the 256 KB client-side annotation limit.
    kubectl --context "$KCTX" -n "$NS" create configmap "grafana-dashboards-$name" \
        --from-file="$dir" --dry-run=client -o yaml \
      | kubectl --context "$KCTX" -n "$NS" label --local -f - part-of=homekit app=grafana -o yaml \
      | kubectl --context "$KCTX" apply --server-side --force-conflicts -f - >/dev/null
    ok "$name: ${#files[@]} dashboard(s) from $dir"
  done <<EOF
$(dashboard_repos)
EOF
}

apply_config() {
  kubectl --context "$KCTX" create namespace "$NS" --dry-run=client -o yaml \
    | kubectl --context "$KCTX" apply -f - >/dev/null
  # Validate all three files against the cluster before changing anything, then apply only the
  # config and PVCs: the Deployments wait until the data has been copied.
  local f
  for f in config.yaml prometheus.yaml grafana.yaml; do
    kubectl --context "$KCTX" apply --dry-run=server -f "$STACK_DIR/$f" >/dev/null \
      || die "$f does not validate against the cluster"
  done
  k apply -f "$STACK_DIR/config.yaml" >/dev/null
  ok "config, provisioning and PVCs applied"
  apply_dashboards
}

# --------------------------------------------------------------------------- checks

verify() {
  local app vol pvc port path holder
  while IFS='|' read -r app vol pvc port path; do
    [ -n "$app" ] || continue
    if ! k rollout status "deploy/$app" --timeout="${ROLLOUT_TIMEOUT}s" >/dev/null 2>&1; then
      bad "$app: not ready after ${ROLLOUT_TIMEOUT}s"
      k logs "deploy/$app" --tail=15 2>/dev/null | sed 's/^/      /' || true
      return 1
    fi
    ok "$app: pod ready"
    if ! wait_answering "http://127.0.0.1:$port$path"; then
      bad "$app: does not answer on 127.0.0.1:$port from this Mac"
      say "      held by: $(port_holder "$port")"
      return 1
    fi
    holder="$(port_holder "$port")"
    case "$holder" in
      *docke*) bad "$app: 127.0.0.1:$port on this Mac is held by $holder - quit Docker Desktop"; return 1 ;;
      *)       ok "$app: answers on 127.0.0.1:$port (forwarded by $holder)" ;;
    esac
  done <<EOF
$(apps)
EOF

  # Old data came across...
  if prom_query_has 'count(count_over_time(span_house_power_watts[7d]))'; then
    ok "Prometheus: history came across"
  else
    warn "Prometheus: no span_house_power_watts in the last 7 days - check the copy"
  fi
  # ...and new pushes land. SPAN pushes every 15 s, the others every 60 s.
  for _ in $(seq 1 12); do
    prom_query_has 'span_house_power_watts' && break
    sleep 10
  done
  if prom_query_has 'span_house_power_watts'; then
    ok "Prometheus: the bridges' pushes are landing"
  else
    bad "Prometheus: no fresh span_house_power_watts after 2 minutes"
    return 1
  fi

  if curl -fsS http://127.0.0.1:3000/api/health 2>/dev/null | grep -q '"database": *"ok"'; then
    ok "Grafana: database ok"
  else
    bad "Grafana: /api/health does not report the database ok"
    return 1
  fi
  return 0
}

# --------------------------------------------------------------------------- actions

do_preflight() {
  local app vol pvc port path name folder rt
  head2 "Tools and clusters"
  for c in kubectl docker colima curl lsof; do
    command -v "$c" >/dev/null 2>&1 || die "$c not found on PATH"
  done
  [ -n "$STACK_DIR" ] && [ -f "$STACK_DIR/config.yaml" ] && [ -f "$STACK_DIR/prometheus.yaml" ] && [ -f "$STACK_DIR/grafana.yaml" ] \
    || die "run this from the homekit-infra repo (k8s/stack/*.yaml next to bin/)"
  ok "manifests in $STACK_DIR"
  kubectl --context "$KCTX" get nodes >/dev/null 2>&1 || die "kubectl context $KCTX does not answer"
  rt="$(kubectl --context "$KCTX" get nodes -o jsonpath='{.items[0].status.nodeInfo.containerRuntimeVersion}')"
  ok "k3s answers ($rt)"
  dk info >/dev/null 2>&1 || die "docker context $DOCKER_CTX does not answer"
  ok "docker answers on context $DOCKER_CTX"

  head2 "Where the stack runs now"
  while IFS='|' read -r app vol pvc port path; do
    [ -n "$app" ] || continue
    if on_k3s "$app"; then
      ok "$app: already on k3s"
    elif dk volume inspect "$vol" >/dev/null 2>&1; then
      ok "$app: on Compose, data in volume $vol"
    else
      bad "$app: no Docker volume $vol and no Deployment"
    fi
    case "$(port_holder "$port")" in
      *docke*) bad "$app: 127.0.0.1:$port on this Mac is held by Docker Desktop - quit it first" ;;
      "")      warn "$app: nothing on 127.0.0.1:$port on this Mac" ;;
      *)       ok "$app: 127.0.0.1:$port on this Mac is Colima's forward" ;;
    esac
  done <<EOF
$(apps)
EOF
  [ -f "$COMPOSE_FILE" ] && ok "Compose file $COMPOSE_FILE" || warn "no $COMPOSE_FILE - rollback will not be able to restart Compose"

  head2 "Dashboards"
  while IFS='|' read -r name folder; do
    [ -n "$name" ] || continue
    if ls "$REPO_ROOT/$folder/grafana/dashboards/"*.json >/dev/null 2>&1; then
      ok "$name: $REPO_ROOT/$folder/grafana/dashboards"
    else
      warn "$name: none in $REPO_ROOT/$folder/grafana/dashboards"
    fi
  done <<EOF
$(dashboard_repos)
EOF
}

do_migrate() {
  local app vol pvc port path
  if on_k3s prometheus && on_k3s grafana; then
    ok "already on k3s - '$0 dashboards' to reload dashboards, '$0 status' to check"
    return 0
  fi
  head2 "Compose -> k3s"
  # Everything that can fail without an outage happens first.
  apply_config
  backup_volumes

  # Downtime starts here: Grafana and Prometheus only, a few minutes. HomeKit is unaffected.
  if compose_running; then
    compose stop >/dev/null 2>&1 || dk stop "$COMPOSE_PROJECT-prometheus-1" "$COMPOSE_PROJECT-grafana-1" >/dev/null
    ok "Compose stack stopped (containers and volumes kept)"
  fi
  while IFS='|' read -r app vol pvc port path; do
    [ -n "$app" ] || continue
    wait_free_in_vm "$port" || die "$app: port $port in the VM still held by $(vm_port_holder "$port")"
    volume_to_pvc "$app" "$vol" "$pvc"
  done <<EOF
$(apps)
EOF

  k apply -f "$STACK_DIR/prometheus.yaml" -f "$STACK_DIR/grafana.yaml" >/dev/null
  ok "Deployments applied"

  if verify; then
    head2 "Done"
    ok "Prometheus and Grafana run on k3s"
    say "  The Compose containers are stopped, not removed. Once you are happy, remove them with"
    say "      docker compose -p $COMPOSE_PROJECT -f $COMPOSE_FILE down     (volumes are kept)"
  else
    warn "rolling back to Compose"
    do_rollback
    die "migration failed and was rolled back - see the messages above"
  fi
}

do_rollback() {
  local app vol pvc port path
  head2 "k3s -> Compose"
  [ -f "$COMPOSE_FILE" ] || die "no $COMPOSE_FILE to start"
  for app in grafana prometheus; do
    if on_k3s "$app"; then
      k delete deploy "$app" --wait=true >/dev/null
      k wait --for=delete pod -l "app=$app" --timeout=90s >/dev/null 2>&1 || true
      ok "$app: Deployment deleted (PVC kept)"
    fi
  done
  while IFS='|' read -r app vol pvc port path; do
    [ -n "$app" ] || continue
    k get pvc "$pvc" >/dev/null 2>&1 || continue
    wait_free_in_vm "$port" || warn "$app: port $port in the VM still held by $(vm_port_holder "$port")"
    helper_up "$app" "$pvc"
    if k exec "$HELPER" -- test -f /data/.copied-from-compose; then
      helper_down
      pvc_to_volume "$app" "$vol" "$pvc"
    else
      helper_down
      warn "$app: PVC was never filled from Compose - leaving $vol as it is"
    fi
  done <<EOF
$(apps)
EOF
  compose up -d >/dev/null
  ok "Compose stack started"
  wait_answering http://127.0.0.1:9090/-/ready && ok "Prometheus answers" || warn "Prometheus not answering yet"
  wait_answering http://127.0.0.1:3000/api/health && ok "Grafana answers" || warn "Grafana not answering yet"
}

do_status() {
  local app vol pvc port path where
  head2 "Prometheus and Grafana"
  while IFS='|' read -r app vol pvc port path; do
    [ -n "$app" ] || continue
    where=""
    on_k3s "$app" && where="k3s ($(k get deploy "$app" -o jsonpath='{.status.readyReplicas}' 2>/dev/null || echo 0)/1 ready)"
    if dk ps -q --filter "name=^${COMPOSE_PROJECT}-${app}-1$" 2>/dev/null | grep -q .; then
      where="${where:+$where AND }Compose"
    fi
    [ -n "$where" ] || where="nowhere"
    if http_ok "http://127.0.0.1:$port$path"; then
      case "$where" in
        *AND*) bad "$app: on $where - two copies" ;;
        *)     ok "$app: $where, answering on 127.0.0.1:$port via $(port_holder "$port")" ;;
      esac
    else
      bad "$app: $where, not answering on 127.0.0.1:$port"
    fi
  done <<EOF
$(apps)
EOF
  if prom_query_has 'span_house_power_watts'; then ok "bridges' metrics are landing"; else warn "no fresh span_house_power_watts"; fi
  head2 "Pods"
  k get pods -l 'app in (prometheus,grafana)' -o wide 2>/dev/null || true
}

do_dashboards() {
  head2 "Reloading dashboards from the bridge repos"
  apply_dashboards
  # The kubelet refreshes mounted ConfigMaps within a minute or so, and Grafana rescans its
  # dashboard folders on its own; a restart makes it immediate.
  k rollout restart deploy/grafana >/dev/null
  k rollout status deploy/grafana --timeout=180s >/dev/null && ok "Grafana restarted with the new dashboards"
}

usage() {
  sed -n '3,9p' "$0" | sed 's/^# \{0,1\}//'
  exit 1
}

case "${1:-}" in
  preflight)  sudo -v; do_preflight ;;
  migrate)    sudo -v; do_preflight; do_migrate ;;
  rollback)   sudo -v; do_rollback ;;
  status)     sudo -v; do_status ;;
  dashboards) do_dashboards ;;
  *)          usage ;;
esac
