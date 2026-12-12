#!/usr/bin/env bash
#
# remove-docker-desktop.sh - uninstall Docker Desktop and leave Colima as the only Docker.
#
# Why: Docker Desktop starting at login took 127.0.0.1:9090 and :3000 on this Mac, so Grafana
# and every check from the Mac talked to its stale stack instead of Colima's.
#
# What it keeps working:
#   - the docker CLI, `docker compose` and `docker buildx`, from Homebrew
#   - kubectl, from Homebrew (Colima's k3s needs it on the LaunchDaemon's PATH)
#   - the colima docker and kubectl contexts
#
# What it removes:
#   - Docker Desktop itself, its VM and data (old volumes included - the HomeKit stack's data
#     lives in Colima now, with a copy in ~/homekit-volbackup)
#   - links it left in /usr/local/bin and ~/.docker, its context, its credential helper setting
#   - its root helpers and launch daemons
#   - the ~/.docker/bin and completion lines it added to ~/.zshrc (backed up first)
#
#   DRY_RUN=1 ./remove-docker-desktop.sh   show what would happen
#   ./remove-docker-desktop.sh             do it

set -uo pipefail

DRY_RUN="${DRY_RUN:-0}"
APP="/Applications/Docker.app"
DOCKER_CFG="$HOME/.docker/config.json"
BREW="${BREW:-/opt/homebrew/bin/brew}"
STAMP="$(date +%Y%m%d-%H%M%S)"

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

# Runs a command, or only prints it in a dry run.
run() {
  if [ "$DRY_RUN" = 1 ]; then
    printf '    would run: %s\n' "$*"
  else
    "$@"
  fi
}

# Removes a path if present. Some of Docker's folders under ~/Library are protected by macOS
# privacy controls; a failure there is reported, not fatal.
remove() {
  local p="$1" use_sudo="${2:-}"
  [ -e "$p" ] || [ -L "$p" ] || return 0
  if [ "$DRY_RUN" = 1 ]; then
    printf '    would remove: %s\n' "$p"
    return 0
  fi
  if $use_sudo rm -rf "$p" 2>/dev/null; then
    ok "removed $p"
  else
    warn "could not remove $p (macOS may protect it) - delete it in Finder if you want the space back"
  fi
}

# --------------------------------------------------------------------------- 0. safety

head2 "Checking Colima first"
command -v colima >/dev/null || die "colima not found - not removing the only Docker you have"
colima status >/dev/null 2>&1 || die "Colima is not running - start it, then run this again"
docker --context colima info >/dev/null 2>&1 || die "the docker CLI cannot reach Colima"
ok "Colima is running and the docker CLI reaches it"
[ "$DRY_RUN" = 1 ] && warn "dry run: nothing will be changed"
sudo -v || die "sudo is needed for the root helpers and /usr/local/bin"

# --------------------------------------------------------------------------- 1. Homebrew tools

head2 "Homebrew replacements for what Docker Desktop provided"
[ -x "$BREW" ] || die "Homebrew not found at $BREW (set BREW=...)"
for f in docker docker-compose docker-buildx kubectl; do
  if "$BREW" list --formula "$f" >/dev/null 2>&1; then
    ok "$f already installed"
  else
    run "$BREW" install "$f" || die "could not install $f"
  fi
done

# --------------------------------------------------------------------------- 2. quit and uninstall

head2 "Quitting Docker Desktop"
if pgrep -f 'Docker.app|com.docker.backend' >/dev/null 2>&1; then
  run osascript -e 'quit app "Docker"' 2>/dev/null || true
  [ "$DRY_RUN" = 1 ] || sleep 5
  if [ "$DRY_RUN" != 1 ] && pgrep -f 'com.docker.backend' >/dev/null 2>&1; then
    pkill -f 'com.docker.backend' 2>/dev/null || true
    sleep 2
  fi
  ok "Docker Desktop is not running"
else
  ok "it was not running"
fi

head2 "Uninstalling Docker Desktop"
if [ -x "$APP/Contents/MacOS/uninstall" ]; then
  # Docker's own uninstaller: removes its VM, data and settings.
  run "$APP/Contents/MacOS/uninstall" || warn "Docker's uninstaller reported an error; carrying on with the cleanup"
else
  warn "no uninstaller at $APP/Contents/MacOS/uninstall - cleaning up by hand"
fi
remove "$APP" sudo

# --------------------------------------------------------------------------- 3. leftovers

head2 "Root helpers and launch daemons"
for plist in /Library/LaunchDaemons/com.docker.*.plist; do
  [ -e "$plist" ] || continue
  label="$(basename "$plist" .plist)"
  run sudo launchctl bootout "system/$label" 2>/dev/null || true
  remove "$plist" sudo
done
for helper in /Library/PrivilegedHelperTools/com.docker.*; do
  remove "$helper" sudo
done
ok "done"

head2 "Links into Docker.app"
for dir in /usr/local/bin "$HOME/.docker/cli-plugins"; do
  [ -d "$dir" ] || continue
  for link in "$dir"/*; do
    [ -L "$link" ] || continue
    target="$(readlink "$link")"
    case "$target" in
      *Docker.app*|*"/.docker/bin/"*) remove "$link" sudo ;;
    esac
  done
done
remove "$HOME/.docker/bin"
ok "done"

head2 "Docker Desktop's settings and data under ~/Library"
for p in \
    "$HOME/Library/Group Containers/group.com.docker" \
    "$HOME/Library/Containers/com.docker.docker" \
    "$HOME/Library/Application Support/Docker Desktop" \
    "$HOME/Library/Preferences/com.docker.docker.plist" \
    "$HOME/Library/Saved Application State/com.electron.docker-frontend.savedState" \
    "$HOME/Library/Logs/Docker Desktop" \
    "$HOME/.docker/desktop" \
    "$HOME/.docker/run"; do
  remove "$p"
done

# --------------------------------------------------------------------------- 4. docker CLI config

head2 "docker CLI configuration (~/.docker/config.json)"
if [ -f "$DOCKER_CFG" ]; then
  run cp "$DOCKER_CFG" "$DOCKER_CFG.before-docker-desktop-removal-$STAMP"
  # "desktop" is Docker Desktop's credential helper; with it gone, every pull would fail.
  if [ "$(plutil -extract credsStore raw -o - "$DOCKER_CFG" 2>/dev/null)" = "desktop" ]; then
    run plutil -remove credsStore "$DOCKER_CFG" && ok "removed credsStore \"desktop\""
  fi
  run plutil -remove currentContext "$DOCKER_CFG" 2>/dev/null || true
  # Where Homebrew puts the compose and buildx plugins.
  run plutil -replace cliPluginsExtraDirs -json '["/opt/homebrew/lib/docker/cli-plugins"]' "$DOCKER_CFG" \
    && ok "docker looks for plugins in /opt/homebrew/lib/docker/cli-plugins"
else
  run mkdir -p "$HOME/.docker"
  if [ "$DRY_RUN" != 1 ]; then
    printf '{\n  "cliPluginsExtraDirs": ["/opt/homebrew/lib/docker/cli-plugins"]\n}\n' > "$DOCKER_CFG"
    ok "wrote $DOCKER_CFG"
  fi
fi
if docker context inspect desktop-linux >/dev/null 2>&1; then
  run docker context use colima >/dev/null
  run docker context rm -f desktop-linux >/dev/null && ok "removed the desktop-linux context"
fi
run docker context use colima >/dev/null && ok "docker context is colima"

# --------------------------------------------------------------------------- 5. shell

head2 "Shell startup file (.zshrc)"
if [ -f "$HOME/.zshrc" ] && grep -q '\.docker/' "$HOME/.zshrc"; then
  printf '    lines that mention ~/.docker:\n'
  grep -n '\.docker/' "$HOME/.zshrc" | sed 's/^/      /'
  if [ "$DRY_RUN" != 1 ]; then
    cp "$HOME/.zshrc" "$HOME/.zshrc.before-docker-desktop-removal-$STAMP"
    # Drop the lines that point into ~/.docker, and Docker Desktop's own marker comments.
    sed -i '' \
      -e '/\.docker\//d' \
      -e '/added by Docker Desktop/d' \
      -e '/End of Docker CLI completions/d' \
      "$HOME/.zshrc"
    ok "removed them (backup: ~/.zshrc.before-docker-desktop-removal-$STAMP)"
  fi
else
  ok "nothing of Docker Desktop's in ~/.zshrc"
fi

# --------------------------------------------------------------------------- 6. verify

[ "$DRY_RUN" = 1 ] && { head2 "Dry run finished - nothing was changed"; exit 0; }

head2 "Checking everything still works"
export PATH="/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
hash -r
docker info --format '{{.Name}}' >/dev/null 2>&1 && ok "docker -> $(docker context show)" || bad "docker cannot reach Colima"
docker compose version >/dev/null 2>&1 && ok "$(docker compose version)" || bad "docker compose not found"
docker buildx version >/dev/null 2>&1 && ok "docker buildx available" || warn "docker buildx not found"
kubectl --context colima get nodes >/dev/null 2>&1 && ok "kubectl -> $(command -v kubectl)" || bad "kubectl cannot reach k3s"
docker pull -q alpine >/dev/null 2>&1 && ok "image pulls work" || bad "image pulls fail - check credsStore in $DOCKER_CFG"

for port in 9090 3000; do
  holder="$(sudo lsof -nP -iTCP:"$port" -sTCP:LISTEN -Fc 2>/dev/null | sed -n 's/^c//p' | head -1)"
  case "$holder" in
    "")             warn "nothing on 127.0.0.1:$port - is Prometheus/Grafana running? (bin/homekit-stack-k8s.sh status)" ;;
    *docke*)        bad  "127.0.0.1:$port is still held by $holder" ;;
    *)              ok   "127.0.0.1:$port held by $holder (Colima's forward)" ;;
  esac
done

printf '\n  Open a new terminal so the ~/.zshrc change applies there.\n'
