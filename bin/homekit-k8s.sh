#!/usr/bin/env bash
#
# homekit-k8s.sh - move the three HomeKit bridges off launchd and onto Colima's k3s.
#
#   ./homekit-k8s.sh preflight             check Colima, k3s, the bridged LAN address, jars, configs
#   ./homekit-k8s.sh migrate [name ...]    cut bridges over one at a time (default: all three)
#   ./homekit-k8s.sh update  [name ...]    rebuild the jars and images, then roll the Deployments
#   ./homekit-k8s.sh sync    [name ...]    fast-forward each repo to origin/main, then update
#   ./homekit-k8s.sh status                where each bridge runs and whether it answers
#   ./homekit-k8s.sh logs <name>           follow one bridge's log
#   ./homekit-k8s.sh rollback <name ...>   back to launchd, carrying the pairing state with it
#
# Names: daikin, span, cellgate.
#
# Assumes Colima was started with
#     colima start --kubernetes --network-address --network-mode bridged
# so the VM has its own address on the LAN (HomeKit discovery is link-local mDNS) and k3s runs
# on the Docker runtime (so an image built with `docker` is visible to k3s without a registry).
#
# WHAT `migrate` DOES FOR EACH BRIDGE
#   1. Builds an image from the same web jar launchd runs today - before any downtime.
#   2. Backs up the repo's data/ directory to ~/.homekit-stack/backup/.
#   3. Stops the launchd daemon and parks its plist in ~/.homekit-stack/launchd-disabled/.
#   4. Copies data/ - config, credentials and the HomeKit pairing state - into the bridge's
#      PVC, so the accessories stay paired. If the config names this Mac's LAN address, the
#      copy (not the original) is rewritten to the VM's.
#   5. Starts a one-replica, Recreate, hostNetwork Deployment and waits for it to be healthy.
#   6. Checks the HomeKit port is bound where an iPhone can reach it.
#   If 5 or 6 fails it rolls itself back to launchd, so a bad cut-over costs a minute.
#
# ONE COPY OF EACH BRIDGE, EVER - the same rule as homekit-up.sh. That is why the Deployments
# are replicas: 1 with strategy Recreate (a RollingUpdate would briefly run two copies
# advertising the same HomeKit identity), and why launchd is stopped before the pod starts.
#
# The manifests it applies are written to ~/.homekit-stack/k8s/ so they can go into Git.

set -euo pipefail

# --------------------------------------------------------------------------- settings

PROFILE="${PROFILE:-default}"                 # Colima profile
KCTX="${KCTX:-colima}"                        # kubectl context Colima created
DOCKER_CTX="${DOCKER_CTX:-colima}"            # docker context Colima created
NS="${NS:-homekit}"
LAN_IF="${LAN_IF:-en0}"                       # the Mac mini's Ethernet port
REPO_ROOT="${REPO_ROOT:-$HOME/IdeaProjects}"  # or set DAIKIN_REPO / SPAN_REPO / CELLGATE_REPO
STATE_DIR="${STATE_DIR:-$HOME/.homekit-stack}"
# Inside the homekit-infra repo the manifests go to its k8s/bridges, so they can be committed;
# a copy of this script on its own writes them to ~/.homekit-stack/k8s as before.
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
if [ -d "$SCRIPT_DIR/../k8s/bridges" ]; then
  MANIFEST_DIR="${MANIFEST_DIR:-$(cd "$SCRIPT_DIR/../k8s/bridges" && pwd)}"
else
  MANIFEST_DIR="${MANIFEST_DIR:-$STATE_DIR/k8s}"
fi
BASE_IMAGE="${BASE_IMAGE:-eclipse-temurin:27-jre}"
HELPER_IMAGE="${HELPER_IMAGE:-busybox:1.37}"
HOMEKIT_UP="${HOMEKIT_UP:-$HOME/homekit-up.sh}"
TZ_NAME="${TZ_NAME:-America/Los_Angeles}"
ROLLOUT_TIMEOUT="${ROLLOUT_TIMEOUT:-180}"
HOMEKIT_WAIT="${HOMEKIT_WAIT:-90}"            # seconds to wait for the HomeKit port after the pod is ready
BIND_KEY="${BIND_KEY:-bindAddress}"           # config key all three bridges read for the HomeKit address

ALL="daikin span cellgate"

# name|repo folder|web jar|config file|env prefix|http port|HomeKit port|tailscale serve port
service_table() {
  cat <<'TABLE'
daikin|DaikinHome|daikin-home-web.jar|daikin.config.json|DAIKIN|8080|51826|9443
span|SpanHome|span-home-web.jar|span-home.config.json|SPAN|8089|51828|8443
cellgate|CellGateHome|cellgate-home-web.jar|cellgate.config.json|CELLGATE|8090|51829|10000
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
is_ip()   { printf '%s' "${1:-}" | grep -Eq '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$'; }
re_ip()   { printf '%s' "$1" | sed 's/\./\\./g'; }

# Sets NAME FOLDER JAR CONFIG PREFIX HTTP HOMEKIT SERVE_PORT REPO LABEL PLIST PARKED.
load() {
  local row override
  row="$(service_table | awk -F'|' -v n="$1" '$1==n')"
  [ -n "$row" ] || die "unknown bridge '$1' (daikin, span or cellgate)"
  IFS='|' read -r NAME FOLDER JAR CONFIG PREFIX HTTP HOMEKIT SERVE_PORT <<EOF
$row
EOF
  override="$(eval "printf '%s' \"\${${PREFIX}_REPO:-}\"")"
  REPO="${override:-$REPO_ROOT/$FOLDER}"
  LABEL="com.chelin.homekit.$NAME"
  PLIST="/Library/LaunchDaemons/$LABEL.plist"
  PARKED="$STATE_DIR/launchd-disabled/$LABEL.plist"
}

# The VM's LAN address (from `colima list`) and this Mac's.
net_info() {
  [ -n "${VM_IP:-}" ] && return 0
  VM_IP="$(colima list 2>/dev/null | awk -v p="$PROFILE" 'NR>1 && $1==p {print $NF}')"
  is_ip "$VM_IP" || die "Colima profile '$PROFILE' has no LAN address - start it with --network-address --network-mode bridged"
  MAC_IP="$(ipconfig getifaddr "$LAN_IF" 2>/dev/null || true)"
  is_ip "$MAC_IP" || die "no IPv4 address on $LAN_IF - set LAN_IF to the Ethernet interface"
}

ensure_ns() {
  kubectl --context "$KCTX" create namespace "$NS" --dry-run=client -o yaml \
    | kubectl --context "$KCTX" apply -f - >/dev/null
}

# Who holds a TCP port on this Mac. sudo, because tailscaled runs as root and plain lsof
# cannot see it - which is how the CellGate/serve clash stayed hidden.
port_holders() {
  sudo lsof -nP -iTCP:"$1" -sTCP:LISTEN -Fc 2>/dev/null | sed -n 's/^c//p' | sort -u | tr '\n' ' '
}

# Waits up to a minute for every port given to be free on this Mac. Colima forwards a port
# the pod listens on back to 127.0.0.1 here, and lets it go a few seconds after the pod stops.
wait_host_ports_free() {
  local p busy
  for _ in $(seq 1 30); do
    busy=0
    for p in "$@"; do [ -n "$(port_holders "$p")" ] && busy=1; done
    [ "$busy" -eq 0 ] && return 0
    sleep 2
  done
  return 1
}

backup_data() {
  local f
  mkdir -p "$STATE_DIR/backup"
  f="$STATE_DIR/backup/$NAME-$1-$(date +%Y%m%d-%H%M%S).tgz"
  COPYFILE_DISABLE=1 tar -C "$REPO" -czf "$f" data
  ok "$NAME: data/ backed up to $f"
}

# --------------------------------------------------------------------------- launchd

launchd_loaded() { sudo launchctl print "system/$LABEL" >/dev/null 2>&1; }

stop_launchd() {
  if launchd_loaded; then
    # bootout sends SIGTERM and waits ExitTimeOut, so the pairing state is written out.
    sudo launchctl bootout "system/$LABEL" 2>/dev/null || true
    for _ in $(seq 1 40); do launchd_loaded || break; sleep 1; done
    launchd_loaded && die "$NAME: $LABEL did not unload"
  fi
  if [ -f "$PLIST" ]; then
    mkdir -p "$(dirname "$PARKED")"
    sudo mv "$PLIST" "$PARKED"
  fi
  ok "$NAME: launchd daemon stopped, plist parked in $(dirname "$PARKED")"
}

start_launchd() {
  if [ -f "$PARKED" ]; then
    sudo mv "$PARKED" "$PLIST"
    sudo chown root:wheel "$PLIST"
    sudo chmod 644 "$PLIST"
  fi
  [ -f "$PLIST" ] || die "$NAME: no plist at $PLIST or $PARKED to restore"
  launchd_loaded || sudo launchctl bootstrap system "$PLIST"
}

# --------------------------------------------------------------------------- images and manifests

build_image() {
  local tag ctx
  [ -f "$REPO/web/target/$JAR" ] || die "$NAME: $REPO/web/target/$JAR not built - run $HOMEKIT_UP build"
  tag="homekit/$NAME:$(date +%Y%m%d-%H%M%S)"
  ctx="$(mktemp -d)"
  cp "$REPO/web/target/$JAR" "$ctx/app.jar"
  # The same java flags launchd and homekit-up.sh use.
  cat > "$ctx/Dockerfile" <<EOF
FROM $BASE_IMAGE
COPY app.jar /app/app.jar
WORKDIR /data
ENTRYPOINT ["java", "-XX:MaxRAMPercentage=70", "-jar", "/app/app.jar"]
EOF
  if ! dk build -q -t "$tag" "$ctx" >/dev/null; then
    rm -rf "$ctx"
    die "$NAME: image build failed"
  fi
  rm -rf "$ctx"
  IMAGE="$tag"
  ok "$NAME: image $IMAGE"
}

render_manifests() {
  mkdir -p "$MANIFEST_DIR"
  PVC_MANIFEST="$MANIFEST_DIR/$NAME-pvc.yaml"
  MANIFEST="$MANIFEST_DIR/$NAME.yaml"

  cat > "$PVC_MANIFEST" <<EOF
# Written by homekit-k8s.sh. Holds config, credentials and the HomeKit pairing state.
apiVersion: v1
kind: PersistentVolumeClaim
metadata:
  name: $NAME-data
  namespace: $NS
  labels: {app: $NAME, part-of: homekit}
spec:
  accessModes: [ReadWriteOnce]
  storageClassName: local-path
  resources:
    requests:
      storage: 1Gi
EOF

  cat > "$MANIFEST" <<EOF
# Written by homekit-k8s.sh.
#
# hostNetwork: HomeKit discovery is mDNS, so the bridge has to sit on the VM's bridged LAN
# interface rather than behind the pod network.
# replicas 1 + Recreate: never two copies advertising one HomeKit identity.
apiVersion: apps/v1
kind: Deployment
metadata:
  name: $NAME
  namespace: $NS
  labels: {app: $NAME, part-of: homekit}
spec:
  replicas: 1
  strategy:
    type: Recreate
  selector:
    matchLabels: {app: $NAME}
  template:
    metadata:
      labels: {app: $NAME, part-of: homekit}
    spec:
      hostNetwork: true
      dnsPolicy: ClusterFirstWithHostNet
      # Time for Spring's shutdown hook to close the advert and write the pairing state.
      terminationGracePeriodSeconds: 20
      containers:
        - name: bridge
          image: $IMAGE
          imagePullPolicy: Never
          env:
            - {name: ${PREFIX}_CONFIG_FILE, value: /data/$CONFIG}
            - {name: ${PREFIX}_DATA_DIRECTORY, value: /data}
            - {name: TZ, value: $TZ_NAME}
            # Spring Boot honours X-Forwarded-For by default when it detects Kubernetes. Then a
            # request through tailscale serve appears to come from the tailnet client
            # (100.64/10), and the dashboards refuse it as "not on the home network". NONE
            # keeps the behaviour the bridges had on launchd: the proxy's own address counts.
            - {name: SERVER_FORWARD_HEADERS_STRATEGY, value: NONE}
          ports:
            - {name: http, containerPort: $HTTP}
            - {name: homekit, containerPort: $HOMEKIT}
          startupProbe:
            httpGet: {path: /actuator/health/liveness, port: $HTTP}
            periodSeconds: 5
            failureThreshold: 36
          livenessProbe:
            httpGet: {path: /actuator/health/liveness, port: $HTTP}
            periodSeconds: 20
            failureThreshold: 3
          readinessProbe:
            httpGet: {path: /actuator/health/readiness, port: $HTTP}
            periodSeconds: 10
          resources:
            requests: {cpu: 100m, memory: 384Mi}
            limits: {memory: 1Gi}
          volumeMounts:
            - {name: data, mountPath: /data}
      volumes:
        - name: data
          persistentVolumeClaim: {claimName: $NAME-data}
EOF
}

# --------------------------------------------------------------------------- moving data/

helper_up() {
  HELPER="$NAME-data-helper"
  k delete pod "$HELPER" --ignore-not-found --wait >/dev/null
  k apply -f - >/dev/null <<EOF
apiVersion: v1
kind: Pod
metadata:
  name: $HELPER
  labels: {part-of: homekit, role: data-helper}
spec:
  restartPolicy: Never
  # sleep ignores SIGTERM; without this every helper lingers 30s in Terminating.
  terminationGracePeriodSeconds: 0
  containers:
    - name: sh
      image: $HELPER_IMAGE
      command: ["sleep", "3600"]
      volumeMounts:
        - {name: data, mountPath: /data}
  volumes:
    - name: data
      persistentVolumeClaim: {claimName: $NAME-data}
EOF
  k wait --for=condition=Ready "pod/$HELPER" --timeout=180s >/dev/null \
    || die "$NAME: data helper pod did not start (kubectl --context $KCTX -n $NS describe pod $HELPER)"
}

helper_down() { k delete pod "$HELPER" --ignore-not-found --wait=false >/dev/null; }

# Replaces the PVC's contents with the repo's data/ as launchd left it.
seed_pvc() {
  local n
  helper_up
  k exec "$HELPER" -- sh -c 'rm -rf /data/* /data/.[!.]* 2>/dev/null; true'
  # COPYFILE_DISABLE stops macOS tar adding ._ AppleDouble files.
  COPYFILE_DISABLE=1 tar -C "$REPO/data" -cf - . | k exec -i "$HELPER" -- tar -C /data -xf -
  if grep -qF "$MAC_IP" "$REPO/data/$CONFIG"; then
    k exec "$HELPER" -- sed -i "s/$(re_ip "$MAC_IP")/$VM_IP/g" "/data/$CONFIG"
    k exec "$HELPER" -- sh -c "echo '$MAC_IP $VM_IP' > /data/.ip-rewrite"
    warn "$NAME: config named this Mac's address $MAC_IP; the PVC copy now says $VM_IP"
  fi
  # A file path in the config that points into the repo's data/ (a credentials file, say)
  # does not exist in the pod; there the same file is under /data.
  if grep -qF "$REPO/data" "$REPO/data/$CONFIG"; then
    k exec "$HELPER" -- sed -i "s#$REPO/data#/data#g" "/data/$CONFIG"
    k exec "$HELPER" -- sh -c "echo '$REPO/data' > /data/.path-rewrite"
    warn "$NAME: config paths under $REPO/data now say /data in the PVC copy"
  fi
  # Pin the address the bridge advertises on. With no bindAddress the bridges pick the first
  # non-loopback interface, which in the VM is the NAT side (eth0) - unreachable from an
  # iPhone. plutil edits JSON in place on macOS.
  local tmp
  tmp="$(mktemp)"
  k exec "$HELPER" -- cat "/data/$CONFIG" > "$tmp"
  plutil -replace "$BIND_KEY" -string "$VM_IP" "$tmp" \
    || die "$NAME: could not set $BIND_KEY in the PVC copy of $CONFIG"
  # "localhost" can resolve to ::1 first, and Prometheus is published on 127.0.0.1 only -
  # which silently drops every metrics push. Spell out the IPv4 loopback.
  # Matched without the scheme: plutil writes "/" as "\/", so the URL reads http:\/\/localhost.
  if grep -q 'localhost:9090' "$tmp"; then
    sed -i '' 's#localhost:9090#127.0.0.1:9090#g' "$tmp"
    ok "$NAME: PVC copy of $CONFIG pushes metrics to http://127.0.0.1:9090"
  fi
  k exec -i "$HELPER" -- sh -c "cat > '/data/$CONFIG'" < "$tmp"
  rm -f "$tmp"
  ok "$NAME: PVC copy of $CONFIG sets $BIND_KEY=$VM_IP"
  k exec "$HELPER" -- sh -c 'date > /data/.seeded-from-launchd'
  n="$(k exec "$HELPER" -- sh -c 'find /data -type f | wc -l' | tr -d ' \r')"
  helper_down
  ok "$NAME: $n files copied into PVC $NAME-data"
}

# Copies the PVC back over the repo's data/, so pairings made while on k3s survive a rollback.
unseed_pvc() {
  local tmp
  helper_up
  if ! k exec "$HELPER" -- test -f /data/.seeded-from-launchd; then
    helper_down
    warn "$NAME: PVC was never seeded - nothing to copy back"
    return 0
  fi
  backup_data "pre-rollback"
  # Everything but the config comes back: the config in data/ was never touched while the
  # bridge ran on k3s, and the PVC copy carries the VM's address and /data paths.
  tmp="$(mktemp -d)"
  k exec "$HELPER" -- tar -C /data -cf - . | tar -C "$tmp" -xf -
  rm -f "$tmp/$CONFIG" "$tmp/.ip-rewrite" "$tmp/.path-rewrite" "$tmp/.seeded-from-launchd"
  cp -Rp "$tmp/." "$REPO/data/"
  rm -rf "$tmp"
  helper_down
  ok "$NAME: pairing state copied back to $REPO/data"
}

# --------------------------------------------------------------------------- checks

# Saves the pod's log before a rollback deletes it, and shows the lines that matter.
dump_logs() {
  local f
  mkdir -p "$STATE_DIR/logs"
  f="$STATE_DIR/logs/$NAME-k8s-failed-$(date +%Y%m%d-%H%M%S).log"
  k logs "deploy/$NAME" --tail=-1 > "$f" 2>&1 || true
  say "      Pod log saved to $f; the warnings and errors in it:"
  grep -E ' (WARN|ERROR) |Exception|homekit|HomeKit|bind|mDNS|JmDNS' "$f" | grep -vE '^\s+at ' \
    | tail -15 | cut -c1-220 | sed 's/^/        /' || true
}

verify_bridge() {
  local bound
  if ! k rollout status "deploy/$NAME" --timeout="${ROLLOUT_TIMEOUT}s" >/dev/null 2>&1; then
    bad "$NAME: Deployment not ready after ${ROLLOUT_TIMEOUT}s"
    k logs "deploy/$NAME" --tail=20 2>/dev/null | sed 's/^/      /' || true
    return 1
  fi
  ok "$NAME: pod ready"

  # An address only the VM can see (the NAT interface) would leave every accessory at
  # "No Response", while every other check here still passes.
  # The HomeKit server can start after Spring reports ready (a bridge may sign in to its
  # cloud first), so give it up to HOMEKIT_WAIT seconds to appear.
  bound=""
  for _ in $(seq 1 $((HOMEKIT_WAIT / 3))); do
    bound="$(colima ssh -p "$PROFILE" -- sudo ss -ltnH "sport = :$HOMEKIT" 2>/dev/null | awk '{print $4}' | head -1)"
    [ -n "$bound" ] && break
    sleep 3
  done
  case "$bound" in
    "$VM_IP:$HOMEKIT"|"[::ffff:$VM_IP]:$HOMEKIT"|"*:$HOMEKIT"|"0.0.0.0:$HOMEKIT"|"[::]:$HOMEKIT")
      ok "$NAME: HomeKit port bound on $bound" ;;
    "")
      bad "$NAME: nothing listening on HomeKit port $HOMEKIT inside the VM after ${HOMEKIT_WAIT}s"
      dump_logs
      return 1 ;;
    *)
      bad "$NAME: HomeKit port bound on $bound, which an iPhone cannot reach"
      dump_logs
      say "      Usually the VM's default route is still its NAT interface. Restart Colima with"
      say "      --network-preferred-route so the LAN interface is the default, then migrate again."
      return 1 ;;
  esac

  # The pod must answer on the VM's LAN address - that is what an iPhone talks to.
  if ! colima ssh -p "$PROFILE" -- curl -fsS -o /dev/null --max-time 3 \
       "http://$VM_IP:$HTTP/actuator/health/liveness" 2>/dev/null; then
    bad "$NAME: does not answer on the VM's LAN address $VM_IP:$HTTP"
    return 1
  fi
  # From the Mac itself it may not: macOS's bridged networking does not always let the host
  # reach its own guest. The rest of the LAN can, so this is only a warning.
  if http_ok "http://$VM_IP:$HTTP/actuator/health/liveness"; then
    ok "$NAME: dashboard http://$VM_IP:$HTTP/"
  else
    warn "$NAME: answers on $VM_IP:$HTTP, but not from this Mac (normal for bridged mode) - check from the MacBook"
  fi

  if http_ok "http://127.0.0.1:$HTTP/actuator/health/liveness"; then
    ok "$NAME: also on 127.0.0.1:$HTTP through Colima's port forward - tailscale serve :$SERVE_PORT unchanged"
  else
    warn "$NAME: not forwarded to 127.0.0.1:$HTTP on this Mac; point tailscale serve at the VM:"
    say  "      sudo tailscale serve --bg --https=$SERVE_PORT http://$VM_IP:$HTTP"
  fi
  return 0
}

show_mdns() {
  local tmp pid
  head2 "HomeKit adverts visible from this Mac (_hap._tcp, 4 seconds)"
  tmp="$(mktemp)"
  dns-sd -B _hap._tcp local. >"$tmp" 2>&1 &
  pid=$!
  sleep 4
  kill "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
  awk '/ Add /{ $1=$2=$3=$4=$5=$6=""; sub(/^ +/, ""); print "  " $0 }' "$tmp" | sort -u
  rm -f "$tmp"
  say "  The real test is the Home app: each accessory should respond within a minute."
}

# --------------------------------------------------------------------------- actions

do_preflight() {
  local c rt
  head2 "Tools"
  for c in colima docker kubectl curl lsof tar dns-sd; do
    command -v "$c" >/dev/null 2>&1 || die "$c not found on PATH"
  done
  ok "colima, docker, kubectl, curl, lsof, tar, dns-sd"

  head2 "Colima and k3s"
  colima status -p "$PROFILE" >/dev/null 2>&1 || die "Colima profile '$PROFILE' is not running"
  net_info
  [ "${VM_IP%.*}" = "${MAC_IP%.*}" ] \
    || die "VM address $VM_IP is not on this Mac's LAN ($MAC_IP on $LAN_IF) - bridged networking is not in effect"
  ok "VM $VM_IP is on the same LAN as this Mac ($MAC_IP on $LAN_IF)"
  kubectl --context "$KCTX" get nodes >/dev/null 2>&1 || die "kubectl context '$KCTX' does not answer"
  rt="$(kubectl --context "$KCTX" get nodes -o jsonpath='{.items[0].status.nodeInfo.containerRuntimeVersion}')"
  case "$rt" in
    docker://*) ok "k3s on the Docker runtime ($rt)" ;;
    *) die "k3s runtime is '$rt', not docker - images built with docker are not visible to it" ;;
  esac
  dk info >/dev/null 2>&1 || die "docker context '$DOCKER_CTX' does not answer"
  if ! dk image inspect "$BASE_IMAGE" >/dev/null 2>&1; then
    dk pull -q "$BASE_IMAGE" >/dev/null || die "cannot pull $BASE_IMAGE - set BASE_IMAGE to a Java 27 JRE image"
  fi
  ok "base image $BASE_IMAGE"
  if colima ssh -p "$PROFILE" -- curl -fsS -o /dev/null --max-time 3 http://127.0.0.1:9090/-/ready 2>/dev/null; then
    ok "Prometheus answers inside the VM at 127.0.0.1:9090 - the bridges' prometheusUrl still works"
  else
    warn "Prometheus does not answer inside the VM - the bridges will run but record no metrics"
  fi

  head2 "Bridges"
  for c in $ALL; do
    load "$c"
    if [ ! -d "$REPO" ]; then bad "$NAME: no checkout at $REPO (set ${PREFIX}_REPO)"; continue; fi
    if [ -f "$REPO/web/target/$JAR" ]; then ok "$NAME: $JAR"; else bad "$NAME: $JAR not built - run $HOMEKIT_UP build"; fi
    if [ -f "$REPO/data/$CONFIG" ]; then
      ok "$NAME: data/$CONFIG"
      grep -qF "$MAC_IP" "$REPO/data/$CONFIG" && warn "$NAME: config names $MAC_IP; the k3s copy will say $VM_IP"
      grep -qF "$REPO/data" "$REPO/data/$CONFIG" && warn "$NAME: config paths under $REPO/data; the k3s copy will say /data"
      grep -v "$REPO/data" "$REPO/data/$CONFIG" | grep -q '"/Users/' \
        && warn "$NAME: config names other /Users/ paths, which do not exist in the pod - fix them first"
    else
      bad "$NAME: no $REPO/data/$CONFIG"
    fi
    if [ -f "$PLIST" ]; then
      ok "$NAME: on launchd ($LABEL)"
    elif kubectl --context "$KCTX" -n "$NS" get deploy "$NAME" >/dev/null 2>&1; then
      ok "$NAME: already on k3s"
    else
      warn "$NAME: neither a launchd plist nor a Deployment"
    fi
  done
}

migrate_one() {
  load "$1"
  net_info
  head2 "$NAME: launchd -> k3s"

  if [ ! -f "$PLIST" ] && k get deploy "$NAME" >/dev/null 2>&1; then
    ok "$NAME: already on k3s - use '$0 update $NAME' to roll a new build"
    return 0
  fi
  [ -f "$REPO/data/$CONFIG" ] || die "$NAME: no $REPO/data/$CONFIG"

  # Everything that can fail without an outage happens first.
  build_image
  render_manifests
  k apply -f "$PVC_MANIFEST" >/dev/null
  backup_data "pre-migrate"

  # Downtime starts here and lasts until the pod is ready - typically a minute or two.
  stop_launchd
  wait_host_ports_free "$HTTP" "$HOMEKIT" \
    || die "$NAME: ports still held on this Mac: $HTTP by $(port_holders "$HTTP"), $HOMEKIT by $(port_holders "$HOMEKIT") - run '$0 rollback $NAME' once that is sorted"
  seed_pvc
  k apply -f "$MANIFEST" >/dev/null

  if verify_bridge; then
    ok "$NAME: running on k3s; manifests in $MANIFEST_DIR"
  else
    warn "$NAME: rolling back to launchd"
    rollback_one "$NAME"
    die "$NAME: migration failed and was rolled back - see the messages above"
  fi
}

rollback_one() {
  load "$1"
  net_info
  head2 "$NAME: k3s -> launchd"
  if k get deploy "$NAME" >/dev/null 2>&1; then
    k delete deploy "$NAME" --wait=true >/dev/null
    k wait --for=delete pod -l "app=$NAME" --timeout=60s >/dev/null 2>&1 || true
    ok "$NAME: Deployment deleted (PVC $NAME-data kept)"
  fi
  if k get pvc "$NAME-data" >/dev/null 2>&1; then
    unseed_pvc
  fi
  wait_host_ports_free "$HTTP" "$HOMEKIT" \
    || warn "$NAME: ports $HTTP/$HOMEKIT still held on this Mac ($(port_holders "$HTTP")$(port_holders "$HOMEKIT"))"
  start_launchd
  for _ in $(seq 1 45); do
    if http_ok "http://127.0.0.1:$HTTP/actuator/health/liveness"; then
      ok "$NAME: back on launchd and healthy"
      return 0
    fi
    sleep 2
  done
  warn "$NAME: launchd copy not answering yet - see $STATE_DIR/logs/$NAME.log"
}

update_one() {
  load "$1"
  net_info
  head2 "$NAME: new build"
  k get deploy "$NAME" >/dev/null 2>&1 || die "$NAME is not on k3s yet - '$0 migrate $NAME' first"
  build_image
  render_manifests
  k set image "deploy/$NAME" "bridge=$IMAGE" >/dev/null
  verify_bridge \
    || die "$NAME: new build is not healthy - go back with: kubectl --context $KCTX -n $NS rollout undo deploy/$NAME"
}

# --------------------------------------------------------------------------- sync

# Fast-forward $REPO to origin/main. Cautious on purpose: this runs against a working
# checkout, and every failure mode here is a quiet one.
#   0 = updated   1 = already current   2 = refused
sync_repo() {
  local branch behind ahead
  [ -d "$REPO/.git" ] || { bad "$NAME: no git repo at $REPO"; return 2; }

  branch="$(git -C "$REPO" rev-parse --abbrev-ref HEAD 2>/dev/null)"
  if [ "$branch" != "main" ]; then
    # Syncing main from a feature branch either does nothing or quietly moves you off it.
    bad "$NAME: on branch '$branch', not main"
    return 2
  fi

  if [ -n "$(git -C "$REPO" status --porcelain 2>/dev/null)" ]; then
    # Not stashed: stashing hides work you were mid-way through and you find it days later.
    bad "$NAME: uncommitted changes"
    git -C "$REPO" status --short | sed 's/^/      /'
    return 2
  fi

  git -C "$REPO" fetch --quiet origin main 2>/dev/null \
    || { bad "$NAME: could not fetch origin"; return 2; }

  behind="$(git -C "$REPO" rev-list --count HEAD..FETCH_HEAD 2>/dev/null || echo 0)"
  ahead="$(git -C "$REPO" rev-list --count FETCH_HEAD..HEAD 2>/dev/null || echo 0)"

  if [ "$ahead" -gt 0 ] && [ "$behind" -gt 0 ]; then
    bad "$NAME: diverged from origin/main ($ahead ahead, $behind behind) - resolve by hand"
    return 2
  fi
  if [ "$ahead" -gt 0 ]; then
    bad "$NAME: $ahead local commit(s) not pushed - resolve by hand"
    return 2
  fi
  if [ "$behind" -eq 0 ]; then
    ok "$NAME: already current ($(git -C "$REPO" rev-parse --short HEAD))"
    return 1
  fi

  # --ff-only: a merge or rebase here would be this script inventing history.
  git -C "$REPO" merge --ff-only --quiet FETCH_HEAD 2>/dev/null \
    || { bad "$NAME: fast-forward refused"; return 2; }

  ok "$NAME: +$behind commit(s) -> $(git -C "$REPO" rev-parse --short HEAD)"
  git -C "$REPO" --no-pager log --oneline -n "$behind" | sed 's/^/      /'
  return 0
}

# build_image only COPIES web/target/<jar>; it does not compile. So a sync that pulled and
# rolled without compiling would ship the previous code and report success - which is the
# worst outcome available here. Compile explicitly, and prove the jar actually moved rather
# than trusting that maven did something.
#
# The proof is the jar's own mtime, before against after. The first version of this compared
# the jar against .git/HEAD, which was simply wrong: a fast-forward updates refs/heads/<branch>
# and leaves HEAD alone, because HEAD still holds "ref: refs/heads/main" and git has no reason
# to rewrite it. So .git/HEAD's mtime means "when a branch was last checked out here", which
# has nothing to do with the merge, and any repo whose last checkout came after its last build
# failed the check with the build working perfectly well.
compile_repo() {
  local jar_path marker
  jar_path="$REPO/web/target/$JAR"

  # A marker stamped "now", so the test below is simply "was the jar written after the build
  # started". Done with test -nt rather than stat, because stat's mtime flag is -c %Y on GNU
  # and -f %m on BSD, and -f on GNU means --file-system: a fallback chain between the two can
  # succeed with the wrong number instead of failing honestly.
  marker="$(mktemp)"

  say "  $NAME: mvn package"
  if ! ( cd "$REPO" && mvn -B -q -DskipTests package ); then
    rm -f "$marker"
    die "$NAME: maven build failed - nothing has been rolled"
  fi
  if [ ! -f "$jar_path" ]; then
    rm -f "$marker"
    die "$NAME: build produced no $jar_path"
  fi
  if [ ! "$jar_path" -nt "$marker" ]; then
    # maven exited 0 and left the jar alone, so build_image would package the previous code
    # and the rollout would report success. Stop, and say enough to debug it.
    rm -f "$marker"
    bad "$NAME: mvn exited 0 but did not rewrite $jar_path"
    die "$NAME: refusing to roll a jar this build did not produce"
  fi

  rm -f "$marker"
  ok "$NAME: $JAR rebuilt"
}

do_sync() {
  local force=false
  if [ "${1:-}" = "--force" ]; then force=true; shift; fi

  local wanted n rc changed refused
  wanted="${*:-$ALL}"
  changed=""
  refused=0

  head2 "Syncing against origin/main"
  for n in $wanted; do
    load "$n"
    # `sync_repo; rc=$?` would abort under `set -e` before rc was ever read: a standalone
    # command's non-zero status is not exempt, unlike one inside a && or || list.
    rc=0
    sync_repo || rc=$?
    [ "$rc" -eq 0 ] && changed="$changed $n"
    [ "$rc" -eq 2 ] && refused=$((refused + 1))
  done

  # Refusals stop everything: a half-synced set rolled one at a time is harder to reason
  # about afterwards than one that did not start.
  [ "$refused" -eq 0 ] || die "$refused repo(s) refused - nothing was built or rolled"

  [ "$force" = true ] && changed="$wanted"

  if [ -z "$(printf '%s' "$changed" | tr -d ' ')" ]; then
    say ""
    ok "everything already current - not rolling (use 'sync --force' to roll anyway)"
    return 0
  fi

  # Compile every changed repo before touching any Deployment, so a compile failure costs
  # nothing: the running pods keep serving on their current images.
  head2 "Building"
  for n in $changed; do load "$n"; compile_repo; done

  # update_one rolls the image and calls verify_bridge, which reports the rollout-undo
  # command if the new build is not healthy.
  for n in $changed; do update_one "$n"; done
}

do_status() {
  local n where ready local_ok vm_ok
  net_info
  head2 "Network"
  ok "Mac $MAC_IP on $LAN_IF, Colima VM $VM_IP"
  head2 "Bridges"
  for n in $ALL; do
    load "$n"
    where=""
    [ -f "$PLIST" ] && where="launchd"
    if k get deploy "$NAME" >/dev/null 2>&1; then
      ready="$(k get deploy "$NAME" -o jsonpath='{.status.readyReplicas}')"
      where="${where:+$where AND }k3s (${ready:-0}/1 ready)"
    fi
    [ -n "$where" ] || where="nowhere"
    vm_ok="no"; local_ok="no"
    http_ok "http://$VM_IP:$HTTP/actuator/health/liveness" && vm_ok="yes"
    http_ok "http://127.0.0.1:$HTTP/actuator/health/liveness" && local_ok="yes"
    case "$where" in
      *AND*) bad "$NAME: on $where - two copies, stop one now" ;;
      nowhere) bad "$NAME: not running" ;;
      *) ok "$NAME: $where; answers on VM:$HTTP=$vm_ok, 127.0.0.1:$HTTP=$local_ok" ;;
    esac
  done
  head2 "Pods"
  k get pods -o wide 2>/dev/null || warn "no namespace $NS yet"
}

post_notes() {
  head2 "Day to day"
  say "  Restart one bridge:   kubectl --context $KCTX -n $NS rollout restart deploy/<name>"
  say "  After a code change:  $0 update <name>   (runs $HOMEKIT_UP build, then rolls the image)"
  say "  Logs:                 $0 logs <name>"
  say "  Back to launchd:      $0 rollback <name>"
  say "  Backups of data/:     $STATE_DIR/backup/"
}

usage() {
  sed -n '3,11p' "$0" | sed 's/^# \{0,1\}//'
  exit 1
}

# --------------------------------------------------------------------------- main

cmd="${1:-}"
[ $# -gt 0 ] && shift
names="${*:-$ALL}"

case "$cmd" in
  preflight)
    sudo -v
    do_preflight ;;
  migrate)
    sudo -v
    do_preflight
    ensure_ns
    for n in $names; do migrate_one "$n"; done
    show_mdns
    post_notes ;;
  update)
    if [ -x "$HOMEKIT_UP" ]; then "$HOMEKIT_UP" build; fi
    sudo -v
    for n in $names; do update_one "$n"; done ;;
  sync)
    sudo -v
    do_sync $names ;;
  status)
    sudo -v
    do_status ;;
  logs)
    [ $# -eq 1 ] || die "usage: $0 logs <daikin|span|cellgate>"
    load "$1"
    k logs -f "deploy/$NAME" ;;
  rollback)
    [ $# -ge 1 ] || die "usage: $0 rollback <name ...>"
    sudo -v
    for n in "$@"; do rollback_one "$n"; done ;;
  *)
    usage ;;
esac
