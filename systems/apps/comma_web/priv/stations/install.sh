#!/bin/sh
# Installs the Comma station on this machine and enrolls it in a Comma Workspace:
#   curl -fsSL __ORIGIN__/stations/install.sh | sh -s -- <token>
# The token comes from "Add station" in Comma (single use, one hour). Without a token, a station that is
# already enrolled is updated in place and keeps its data (~/.comma-station).
# Served by Comma (CommaWeb.StationEndpoints); the release is the one
# Comma's manifest pins, Node comes from __RELEASES__, the station runs as a user service (launchd, or systemd
# --user with lingering), and an update
# hands over to the new release (SIGUSR2) or drains and restarts (SIGUSR1) so running turns are not cut off.
set -eu
origin="__ORIGIN__"
releases="__RELEASES__"
token="${1:-}"
# STILLFAIL_DATA is not read: an agent of a still.fail station on this machine has it set, to that station's directory.
data="${COMMA_STATION_DATA:-$HOME/.comma-station}"
# A Comma station from before its rename lives in ~/.stillfail under launchd's fail.still.station. It moves here, once,
# when the update restarts it (migrate_data): a link stays at the old place, for the paths its chats keep. A still.fail
# station in that directory is another product's and stays.
final_data="$data"
if grep -q '"provider" *: *"comma"' "$HOME/.stillfail/mesh/cloud.json" 2>/dev/null && [ ! -L "$HOME/.stillfail" ]; then
  if [ "$data" = "$HOME/.comma-station" ] && [ ! -f "$data/mesh/cloud.json" ]; then
    data="$HOME/.stillfail"
  fi
fi
# Where the update is, for the station to show (download, handoff, drain, restart).
step() { [ -d "$data/run" ] && printf '%s\n' "$1" > "$data/run/update.step" 2>/dev/null || true; }
if [ -z "$token" ] && [ ! -f "$data/mesh/cloud.json" ]; then
  echo "usage: curl -fsSL $origin/stations/install.sh | sh -s -- <token>" >&2
  echo "Get a token from \"Add station\" in Comma. Without one, only an enrolled station is updated." >&2
  exit 2
fi
move_station=""
[ "${2:-}" = "--move-station" ] && move_station=yes
# A station enrolled elsewhere (still.fail cloud, or another Comma) is left alone: updating it from here would
# replace its release with Comma's, and enrolling it would move it out of its workspace. Moving it needs
# --move-station after the token. A cloud.json without a provider is a Comma one.
cloud="$data/mesh/cloud.json"
if [ -f "$cloud" ]; then
  enrolled_provider=$(sed -n 's/.*"provider" *: *"\([^"]*\)".*/\1/p' "$cloud" | head -1)
  enrolled_origin=$(sed -n 's/.*"origin" *: *"\([^"]*\)".*/\1/p' "$cloud" | head -1)
  if [ "${enrolled_provider:-stillfail}" != comma ] || [ "$enrolled_origin" != "$origin" ]; then
    if [ -z "$token" ]; then
      echo "Error: the station in $data is enrolled with ${enrolled_provider:-stillfail} at ${enrolled_origin:-an unknown origin}, not this Comma ($origin)." >&2
      echo "Aborted: update it from where it is enrolled. Nothing was changed." >&2
      exit 3
    fi
    if [ -z "$move_station" ]; then
      echo "Error: the station in $data is enrolled with ${enrolled_provider:-stillfail} at ${enrolled_origin:-an unknown origin}." >&2
      echo "Enrolling it here moves it to Comma and replaces its release. To do that, run:" >&2
      echo "  curl -fsSL $origin/stations/install.sh | sh -s -- $token --move-station" >&2
      echo "Aborted: station was not enrolled. Nothing was changed." >&2
      exit 3
    fi
  fi
fi
os=$(uname -s)
# The release Comma pins (/stations/releases/station.json), written in when this script was served: the bundle of
# each platform, its sha256 when the manifest gives one, and the commit the bundle must be built from.
release_version="__VERSION__"
release_commit="__COMMIT__"
case "$os-$(uname -m)" in
  Darwin-arm64) platform=darwin-arm64; artifact="__URL_DARWIN_ARM64__"; artifact_sha="__SHA_DARWIN_ARM64__" ;;
  Linux-x86_64) platform=linux-x64; artifact="__URL_LINUX_X64__"; artifact_sha="__SHA_LINUX_X64__" ;;
  Linux-aarch64|Linux-arm64) platform=linux-arm64; artifact="__URL_LINUX_ARM64__"; artifact_sha="__SHA_LINUX_ARM64__" ;;
  *) echo "This machine is not supported: $(uname -s) $(uname -m)" >&2; exit 1 ;;
esac
app="$data/app"
label="surf.comma.station"
former_label="fail.still.station"
plist="$HOME/Library/LaunchAgents/$label.plist"
unit_dir="${XDG_CONFIG_HOME:-$HOME/.config}/systemd/user"
unit="comma-station.service"
user_systemd() { command -v systemctl >/dev/null 2>&1 && systemctl --user show-environment >/dev/null 2>&1; }
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

echo "Downloading the Comma station $release_version..."
step download
curl -fL --progress-bar "$artifact" -o "$tmp/comma-station.tar.gz"
if [ -n "$artifact_sha" ]; then
  got=$({ shasum -a 256 "$tmp/comma-station.tar.gz" 2>/dev/null || sha256sum "$tmp/comma-station.tar.gz"; } | cut -d' ' -f1)
  if [ "$got" != "$artifact_sha" ]; then
    echo "The station download does not match the sha256 Comma pins for $release_version. Nothing was changed." >&2
    exit 1
  fi
fi
tar -xzf "$tmp/comma-station.tar.gz" -C "$tmp"
if [ -n "$release_commit" ] && [ "$(cat "$tmp/comma-station/VERSION" 2>/dev/null)" != "$release_commit" ]; then
  echo "The station at $artifact is not the release Comma pins ($release_version). Nothing was changed." >&2
  exit 1
fi
printf '%s\n' stable > "$tmp/comma-station/CHANNEL"

# The Node the release runs on (NODE_VERSION) is kept apart in <data>/node/v<version>, once per version, and linked
# at <app>/node. The machine's own Node is used when it is exactly that version; else it is downloaded and checked.
node_dir=""
if [ -f "$tmp/comma-station/NODE_VERSION" ]; then
  node_version=$(cat "$tmp/comma-station/NODE_VERSION")
  node_dir="$data/node/v$node_version"
  if [ ! -x "$node_dir/bin/node" ]; then
    rm -rf "$node_dir.part"
    mkdir -p "$node_dir.part/bin"
    own=$(command -v node 2>/dev/null || true)
    if [ -n "$own" ] && [ "$("$own" -v 2>/dev/null)" = "v$node_version" ]; then
      cp "$own" "$node_dir.part/bin/node"
    else
      node_file="node-v$node_version-$platform.tar.gz"
      echo "Downloading Node $node_version..."
      if ! curl -fL --progress-bar "$releases/node/$node_file" -o "$tmp/$node_file" || ! curl -fsSL "$releases/node/$node_file.sha256" -o "$tmp/$node_file.sha256"; then
        echo "Node $node_version could not be downloaded from $releases." >&2
        exit 1
      fi
      want=$(cut -d' ' -f1 < "$tmp/$node_file.sha256")
      got=$({ shasum -a 256 "$tmp/$node_file" 2>/dev/null || sha256sum "$tmp/$node_file"; } | cut -d' ' -f1)
      if [ -z "$want" ] || [ "$want" != "$got" ]; then
        echo "The Node $node_version download does not match its checksum." >&2
        exit 1
      fi
      tar -xzf "$tmp/$node_file" -C "$node_dir.part"
    fi
    "$node_dir.part/bin/node" -v >/dev/null 2>&1 || { echo "Node $node_version does not run on this machine." >&2; exit 1; }
    mv "$node_dir.part" "$node_dir"
  fi
  ln -s "$node_dir" "$tmp/comma-station/node"
fi
prune_node() {
  [ -n "$node_dir" ] || return 0
  for d in "$(dirname "$node_dir")"/v*; do
    [ "$d" = "$node_dir" ] || rm -rf "$d"
  done
}

# The agents the station starts are found on this PATH (Claude Code, Codex); each directory once.
agent_path=$(printf '%s' "$HOME/.local/bin:/opt/homebrew/bin:/usr/local/bin:$PATH:/usr/bin:/bin" | tr ':' '\n' | awk 'NF && !seen[$0]++' | paste -sd: -)
if [ "$os" = Darwin ]; then
  service_file="$plist"
  cat > "$tmp/service" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key><string>$label</string>
    <key>ProgramArguments</key><array><string>$final_data/app/bin/comma-station</string><string>start</string></array>
    <key>EnvironmentVariables</key><dict><key>PATH</key><string>$agent_path</string><key>COMMA_STATION_DATA</key><string>$final_data</string></dict>
    <key>RunAtLoad</key><true/>
    <key>KeepAlive</key><true/>
    <key>StandardOutPath</key><string>$final_data/station.log</string>
    <key>StandardErrorPath</key><string>$final_data/station.log</string>
</dict>
</plist>
PLIST
elif user_systemd; then
  service_file="$unit_dir/$unit"
  # KillMode=process: stopping the service stops the station, not the jobs it runs.
  cat > "$tmp/service" <<UNIT
[Unit]
Description=Comma station
After=network-online.target

[Service]
ExecStart=$final_data/app/bin/comma-station start
Environment=PATH=$agent_path
Environment=COMMA_STATION_DATA=$final_data
Restart=always
RestartSec=5
KillMode=process
StandardOutput=append:$final_data/station.log
StandardError=append:$final_data/station.log

[Install]
WantedBy=default.target
UNIT
else
  service_file=""
fi

# What the running station says of itself (run/station.json): its pid, when it started, what it can do.
station_json="$data/run/station.json"
said() { sed -n "s/.*\"$1\": *\([0-9]*\).*/\1/p" "$station_json" 2>/dev/null | head -1; }
prev_started=""
prev_pid=""
if [ -f "$station_json" ]; then
  prev_started=$(said startedAt)
  cand_pid=$(said pid)
  case "$(ps -p "${cand_pid:-0}" -o command= 2>/dev/null)" in
    *comma-station*|*stillfail-station*) prev_pid="$cand_pid" ;;
  esac
fi
pid=""
[ -z "$token" ] && pid="$prev_pid"
stop_pid() {
  sp_pid="$1"
  [ -n "$sp_pid" ] && kill -0 "$sp_pid" 2>/dev/null || return 0
  kill "$sp_pid" 2>/dev/null || true
  for _ in 1 2 3 4 5 6 7 8 9 10; do
    kill -0 "$sp_pid" 2>/dev/null || return 0
    sleep 1
  done
  kill -9 "$sp_pid" 2>/dev/null || true
}
without_path() { sed -e 's#<key>PATH</key><string>[^<]*</string>##' -e '/^Environment=PATH=/d' "$1"; }
same_service() { [ -z "$service_file" ] || { [ -f "$service_file" ] && [ "$(without_path "$tmp/service")" = "$(without_path "$service_file")" ]; }; }
inside_station() {
  p=$$
  while [ -n "$p" ] && [ "$p" -gt 1 ]; do
    [ "$p" = "$pid" ] && return 0
    p=$(ps -o ppid= -p "$p" 2>/dev/null | tr -d ' ')
  done
  return 1
}

if [ -n "$pid" ] && [ -f "$app/VERSION" ] && cmp -s "$tmp/comma-station/VERSION" "$app/VERSION" && same_service; then
  echo "The station is up to date ($(cut -c1-7 "$app/VERSION"))."
  exit 0
fi

swapped=""
swap_app() {
  mkdir -p "$data"
  rm -rf "$app.old"
  [ -d "$app" ] && mv "$app" "$app.old"
  mv "$tmp/comma-station" "$app"
  swapped=yes
}

# Handed over without stopping: the new release takes the old one's place and the running station execs it.
handed=""
if [ -n "$pid" ] && [ -n "$(said handoff)" ] && [ "$data" = "$final_data" ] && same_service; then
  started=$(said startedAt)
  swap_app
  rm -f "$data/run/handoff-failed"
  step handoff
  echo "Handing over to the new release..."
  kill -USR2 "$pid"
  for _ in $(seq 1 120); do
    sleep 1
    if [ "$(said startedAt)" != "$started" ]; then
      [ "$(said pid)" = "$pid" ] && handed=yes
      break
    fi
    [ -f "$data/run/handoff-failed" ] && break
  done
  if [ -n "$handed" ]; then
    rm -rf "$app.old"
    prune_node
  elif [ -f "$data/run/handoff-failed" ]; then
    echo "The handoff failed ($(cat "$data/run/handoff-failed")); restarting instead." >&2
  elif [ "$(said startedAt)" != "$started" ]; then
    handed=restarted
    rm -rf "$app.old"
  else
    echo "The station did not answer the handoff; restarting instead." >&2
  fi
fi

restart_and_finish() {
if [ -z "$handed" ] && [ -n "$pid" ] && [ -n "$(said drain)" ] && [ -z "${COMMA_STATION_NO_DRAIN:-}" ]; then
  # Restarted once no turn runs (at most about 10 minutes; it takes no new turns meanwhile).
  rm -f "$data/run/drained"
  step drain
  kill -USR1 "$pid"
  echo "Waiting for running turns to finish before the restart..."
  for _ in $(seq 1 630); do
    { [ -f "$data/run/drained" ] || ! kill -0 "$pid" 2>/dev/null; } && break
    sleep 1
  done
fi

if [ -z "$handed" ]; then
step restart
if [ "$os" = Darwin ]; then
  launchctl bootout "gui/$(id -u)/$label" 2>/dev/null || true
  for _ in 1 2 3 4 5 6 7 8 9 10; do launchctl print "gui/$(id -u)/$label" >/dev/null 2>&1 || break; sleep 1; done
  if [ "$data" != "$final_data" ] || [ -n "$move_station" ]; then
    for old_label in "$former_label" org.3720.ember.station build.monoid.station; do
      old_plist="$HOME/Library/LaunchAgents/$old_label.plist"
      # Stop fail.still.station unconditionally when migrating ~/.stillfail; stop other plists only when they target $data.
      if { [ "$data" != "$final_data" ] && [ "$old_label" = "$former_label" ]; } || { [ -f "$old_plist" ] && grep -Fq "$data" "$old_plist" 2>/dev/null; }; then
        launchctl bootout "gui/$(id -u)/$old_label" 2>/dev/null || true
        for _ in 1 2 3 4 5 6 7 8 9 10; do launchctl print "gui/$(id -u)/$old_label" >/dev/null 2>&1 || break; sleep 1; done
        rm -f "$old_plist"
      fi
    done
  fi
  [ -n "$prev_pid" ] && stop_pid "$prev_pid"
else
  if user_systemd; then
    systemctl --user stop "$unit" 2>/dev/null || true
    if [ "$data" != "$final_data" ] || [ -n "$move_station" ]; then
      for old_unit in stillfail-station.service monoid-station.service; do
        old_unit_file="$unit_dir/$old_unit"
        if { [ "$data" != "$final_data" ] && [ "$old_unit" = "stillfail-station.service" ]; } || { [ -f "$old_unit_file" ] && grep -Fq "$data" "$old_unit_file" 2>/dev/null; }; then
          systemctl --user disable --now "$old_unit" 2>/dev/null || true
          rm -f "$old_unit_file"
        fi
      done
    fi
  fi
  if { [ "$data" != "$final_data" ] || [ -n "$move_station" ]; } && [ -f "$data/stillfail.pid" ]; then
    stop_pid "$(cat "$data/stillfail.pid" 2>/dev/null || true)"
    rm -f "$data/stillfail.pid"
  fi
  if [ -f "$data/station.pid" ]; then
    stop_pid "$(cat "$data/station.pid" 2>/dev/null || true)"
    rm -f "$data/station.pid"
  fi
  [ -n "$prev_pid" ] && stop_pid "$prev_pid"
fi
[ -n "$swapped" ] || swap_app
rm -rf "$app.old"
prune_node
if [ "$data" != "$final_data" ]; then
  rm -rf "$final_data"
  mv "$data" "$final_data"
  ln -s "$final_data" "$data"
  rm -f "$HOME/.local/bin/stillfail"
  data="$final_data"
  app="$data/app"
  station_json="$data/run/station.json"
fi
fi
mkdir -p "$HOME/.local/bin"
ln -sf "$app/bin/comma-station" "$HOME/.local/bin/comma-station"

if [ -n "$token" ]; then
  echo "Enrolling this station in Comma..."
  enroll_err="$tmp/enroll.err"
  if ! "$app/bin/comma-station" station enroll "$origin" "$token" --provider comma 2>"$enroll_err"; then
    cat "$enroll_err" >&2
    if grep -Eq 'token_expired_or_used|answered (405|410):' "$enroll_err" 2>/dev/null && ! grep -Eqi 'generate a (new|fresh)|重新生成' "$enroll_err" 2>/dev/null; then
      echo "Enrollment tokens are single-use and expire. Generate a fresh install command in Comma (Settings > My devices) and run it again." >&2
    fi
    exit 1
  fi
fi

# Wait until the station service is actually running (fresh run/station.json pid or verified service state).
wait_station_ready() {
  ws_mode="$1"
  ws_wait="${COMMA_STATION_START_WAIT:-15}"
  [ "$ws_wait" = "0" ] && return 0
  ws_kicked=""
  ws_i=0
  while [ "$ws_i" -lt "$ws_wait" ]; do
    ws_i=$((ws_i + 1))
    cur_started=$(said startedAt)
    cur_pid=$(said pid)
    if [ -n "$cur_started" ] && [ "$cur_started" != "$prev_started" ] && [ -n "$cur_pid" ] && kill -0 "$cur_pid" 2>/dev/null; then
      return 0
    fi
    case "$ws_mode" in
      launchd)
        lp=$(launchctl print "gui/$(id -u)/$label" 2>/dev/null || true)
        case "$lp" in
          *"state = running"*)
            lp_pid=$(printf '%s\n' "$lp" | sed -n 's/.*pid = \([0-9][0-9]*\).*/\1/p' | head -1)
            if [ -z "$lp_pid" ] || kill -0 "$lp_pid" 2>/dev/null; then
              return 0
            fi
            ;;
          *"last exit code = (never exited)"*|*"last exit code = 0"*) ;;
          *"last exit code = "*) return 1 ;;
        esac
        if [ -z "$ws_kicked" ] && [ "$ws_i" -ge 2 ]; then
          ws_kicked=yes
          launchctl kickstart -k "gui/$(id -u)/$label" 2>/dev/null || true
        fi
        ;;
      systemd)
        unit_state=$(systemctl --user show -p ActiveState --value "$unit" 2>/dev/null || true)
        unit_sub=$(systemctl --user show -p SubState --value "$unit" 2>/dev/null || true)
        if [ "$unit_state" = active ] && { [ -z "$unit_sub" ] || [ "$unit_sub" = running ]; }; then
          return 0
        fi
        if [ "$unit_state" = failed ]; then
          return 1
        fi
        ;;
      nohup)
        if [ -n "${new_pid:-}" ]; then
          if ! kill -0 "$new_pid" 2>/dev/null; then
            return 1
          fi
          [ "$ws_i" -ge 2 ] && return 0
        fi
        ;;
    esac
    sleep 1
  done
  return 1
}

if [ -n "$handed" ]; then
  :
elif [ "$os" = Darwin ]; then
  mkdir -p "$(dirname "$plist")"
  cp "$tmp/service" "$plist"
  # Re-enable in case the service was previously disabled; otherwise bootstrap loads it without running it.
  launchctl enable "gui/$(id -u)/$label" 2>/dev/null || true
  started=""
  for _ in 1 2 3 4 5; do
    launchctl bootstrap "gui/$(id -u)" "$plist" 2>/dev/null && { started=yes; break; }
    sleep 2
  done
  [ -n "$started" ] || { echo "Error: the station service did not load: launchctl bootstrap gui/$(id -u) $plist" >&2; echo "  Log: $data/station.log" >&2; exit 1; }
  if ! wait_station_ready launchd; then
    echo "Error: the station service ($label) is loaded but not running." >&2
    echo "  Log: $data/station.log" >&2
    echo "  Inspect: launchctl print gui/$(id -u)/$label" >&2
    exit 1
  fi
else
  if user_systemd; then
    mkdir -p "$unit_dir"
    cp "$tmp/service" "$unit_dir/$unit"
    systemctl --user daemon-reload
    systemctl --user enable "$unit" >/dev/null 2>&1
    systemctl --user restart "$unit"
    if ! wait_station_ready systemd; then
      unit_state=$(systemctl --user show -p ActiveState --value "$unit" 2>/dev/null || true)
      echo "Error: the station service ($unit) did not start (state: ${unit_state:-unknown})." >&2
      echo "  Log: $data/station.log" >&2
      echo "  Inspect: systemctl --user status $unit" >&2
      exit 1
    fi
    loginctl enable-linger "$(id -un)" 2>/dev/null || lingering="no"
  else
    nohup env PATH="$agent_path" COMMA_STATION_DATA="$data" "$app/bin/comma-station" start >> "$data/station.log" 2>&1 &
    new_pid=$!
    echo "$new_pid" > "$data/station.pid"
    if ! wait_station_ready nohup; then
      echo "Error: the station process exited immediately after start." >&2
      echo "  Log: $data/station.log" >&2
      exit 1
    fi
    no_service="yes"
  fi
fi

echo
if [ "$handed" = yes ]; then
  echo "The station is updated."
else
  echo "The station is installed and running."
fi
echo "  App: $app"
echo "  Data: $data"
echo "  Log: $data/station.log"
echo "  Status: comma-station status"
[ "$os" = Linux ] && [ -z "${no_service:-}" ] && echo "  Service: systemctl --user status $unit"
[ -n "${lingering:-}" ] && echo "  To keep it running while signed out: sudo loginctl enable-linger $(id -un)"
[ -n "${no_service:-}" ] && echo "  No user service manager here: it runs in the background and does not start again after a reboot."
missing=""
command -v claude >/dev/null 2>&1 || missing="$missing Claude Code"
command -v codex >/dev/null 2>&1 || missing="$missing Codex"
if [ -n "$missing" ]; then
  echo
  echo "Not found on this machine:$missing"
  echo "  Claude Code: curl -fsSL https://claude.ai/install.sh | bash"
  echo "  Codex: npm install -g @openai/codex"
  echo "Sign in to them once; the station uses them as they are."
fi
}

if [ -z "$handed" ] && [ -n "$pid" ] && inside_station; then
  # Apart from the caller (its own process group, output to a file): it restarts once the caller's turn is over.
  mkdir -p "$data/run"
  echo "Updating in the background once this turn ends."
  echo "  Log: $data/run/update.log"
  trap - EXIT
  set -m
  ( trap '' HUP; restart_and_finish; rm -rf "$tmp" ) > "$data/run/update.log" 2>&1 < /dev/null &
  exit 0
fi
restart_and_finish
