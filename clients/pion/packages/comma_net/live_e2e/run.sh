#!/usr/bin/env bash
# The core and the native host against a real Comma server on this machine (Linux, Docker or Podman): starts the
# self-host stack (compose.yaml) from the image CI built of `main`, with an empty database, runs this package against it,
# and removes every container, volume and network it made, however it ends. Only the model is scripted
# (systems/scripts/local-llm-mock.mjs), and in one part of the probes some answers on their way to the client (gate.mjs).
# By hand or nightly; with the image here already about two minutes, about ten with --controls.
#
#   PIONC=<pionc2> clients/pion/packages/comma_net/live_e2e/run.sh [--controls] [--repeat <n>]
#     --controls       also builds of the client with one thing broken in each (`control` below lists them); each must
#                      fail at its own step, and nowhere else
#     --repeat <n>     each probe n times
#     --which-image    only prints the server image it would take
#   COMMA_LIVE_IMAGE=<image>  this server, not the newest published of HEAD's own commits
#   COMMA_LIVE_LOGS=<dir>     keeps the logs there
#   DOCKER_COMPOSE=<binary>   Compose v2.24 or later, if `docker compose` and `docker-compose` are not it
#
# Exits 0 when every probe held, every control failed where it must, and nothing was left behind. Everything waited for
# has a limit: what never answers ends as a failure. Killed with -9 it cannot clean up; then, with the project it named
# (docker or podman):
#   P=label=com.docker.compose.project=<project>; docker ps -aq --filter $P | xargs docker rm -f -v
#   docker volume ls -q --filter $P | xargs docker volume rm; docker network ls -q --filter $P | xargs docker network rm
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$here/../../../../.." && pwd)
pion=$root/clients/pion
pionc="${PIONC:-pionc}"
die() { echo "live_e2e: $*" >&2; exit 1; }

controls=0 repeat=1 which=0
while [ $# -gt 0 ]; do
  case "$1" in
    --controls) controls=1 ;;
    --repeat) shift; repeat=${1:-}; [[ "$repeat" =~ ^[1-9][0-9]?$ ]] || die "--repeat takes a number from 1 to 99" ;;
    --which-image) which=1 ;;
    *) die "unknown option $1 (the head of $0 lists them)" ;;
  esac
  shift
done

# The image CI published of the newest of HEAD's commits that has one (not every commit does: only what changes the
# server is built). A registry that cannot be asked is an error, never an older image.
published_image() {
  local repo=afk-surf/comma token sha code n=0
  token=$(curl -fsS -m 20 --retry 2 "https://ghcr.io/token?scope=repository:$repo:pull" | sed -n 's/.*"token":"\([^"]*\)".*/\1/p')
  [ -n "$token" ] || die "ghcr.io gave no token"
  for sha in $(git -C "$root" rev-list -n 200 HEAD); do
    code=$(curl -sS -m 20 --retry 3 -o /dev/null -w '%{http_code}' -I -H "Authorization: Bearer $token" \
      -H 'Accept: application/vnd.oci.image.index.v1+json, application/vnd.oci.image.manifest.v1+json, application/vnd.docker.distribution.manifest.list.v2+json, application/vnd.docker.distribution.manifest.v2+json' \
      "https://ghcr.io/v2/$repo/manifests/sha-${sha:0:7}") || die "ghcr.io did not answer for ${sha:0:7}"
    case "$code" in
      200) echo "live_e2e: the server is $n commits behind HEAD" >&2; echo "ghcr.io/$repo:sha-${sha:0:7}"; return ;;
      404) n=$((n + 1)) ;;
      *) die "ghcr.io answered $code for ${sha:0:7}" ;;
    esac
  done
  die "none of the last $n commits has a published image (a shallow clone?); name one in COMMA_LIVE_IMAGE"
}
COMMA_LIVE_IMAGE=${COMMA_LIVE_IMAGE:-$(published_image)}
if [ "$which" = 1 ]; then echo "$COMMA_LIVE_IMAGE"; exit 0; fi

engine=
for e in docker podman; do
  if timeout --foreground -k 5 20 "$e" info >/dev/null 2>&1; then engine=$e; break; fi
done
[ -n "$engine" ] || die "neither Docker nor Podman answers"
compose=()
if [ -n "${DOCKER_COMPOSE:-}" ]; then compose=("$DOCKER_COMPOSE")
elif timeout --foreground -k 5 20 docker compose version >/dev/null 2>&1; then compose=(docker compose)
elif command -v docker-compose >/dev/null; then compose=(docker-compose)
else die "Compose v2 is not here; name its binary in DOCKER_COMPOSE"; fi

tmp=$(mktemp -d "${TMPDIR:-/tmp}/comma-live.XXXXXX")
project=$(basename "$tmp" | tr 'A-Z.' 'a-z-')
mine=label=com.docker.compose.project=$project
# The engine, given a minute to answer; while cleaning up, half of one, and no more than what is left until `deadline`.
# (its words through files: what a wrapper of it leaves running would hold a pipe open past the limit)
deadline=
ask() {
  local s=60 rc=0 out
  if [ -n "$deadline" ]; then
    s=$((deadline - SECONDS))
    if [ "$s" -le 0 ]; then return 124; fi
    if [ "$s" -gt 30 ]; then s=30; fi
  fi
  out=$(mktemp "$tmp/ask.XXXXXX")
  timeout --foreground -k 5 "$s" "$engine" "$@" >"$out" 2>"$out.err" || rc=$?
  cat "$out"; cat "$out.err" >&2
  rm -f "$out" "$out.err"
  return "$rc"
}
# This one and all it started.
# shellcheck disable=SC2317 # (called by the trap, as the two below)
stop_tree() {
  local child
  for child in $(ps -o pid= --ppid "$1"); do stop_tree "$child"; done
  kill "$1" 2>/dev/null || true
}
# By the project's label and the volumes its containers held, not with `compose down`: that stops at the first container
# whose network cannot be taken down (Podman without aardvark-dns), and leaves the rest.
# shellcheck disable=SC2317
sweep() {
  local ids='' held='' id left
  ids=$(ask ps -aq --filter "$mine" 2>/dev/null) || true
  for id in $ids; do
    held+=$(ask inspect --format '{{range .Mounts}}{{if eq .Type "volume"}}{{.Name}}{{"\n"}}{{end}}{{end}}' "$id" 2>/dev/null)$'\n' || true
  done
  for _ in 1 2 3; do
    [ -n "$ids" ] || break
    # shellcheck disable=SC2086 # (one word each)
    ask kill $ids >/dev/null 2>&1 || true
    for id in $ids; do ask rm -f -v "$id" >/dev/null 2>&1 || true; done
    ids=$(ask ps -aq --filter "$mine" 2>/dev/null) || true
  done
  for id in $(printf '%s\n' "$held"; ask volume ls -q --filter "$mine" 2>/dev/null); do ask volume rm "$id" >/dev/null 2>&1 || true; done
  for id in $(ask network ls -q --filter "$mine" 2>/dev/null); do ask network rm "$id" >/dev/null 2>&1 || true; done
  # (an engine that does not say what is left has not said "nothing")
  if ! left=$(ask ps -aq --filter "$mine" && ask network ls -q --filter "$mine" && ask volume ls -q --filter "$mine" &&
    all=$(ask volume ls -q) && { grep -Fx -f <(printf '%s\n' "$held" | grep . || echo "no volume") <<<"$all" || true; }); then
    echo "live_e2e: what is left behind of $project is not known: $engine did not answer (the head of $0 says how to look)"
    return 1
  fi
  left=$(sort -u <<<"$left" | grep -c . || true)
  echo "live_e2e: left behind of $project: $left"
  [ "$left" = 0 ]
}
# shellcheck disable=SC2317
finish() {
  local rc=$? pid name
  trap - EXIT; trap '' INT TERM HUP
  # (no signal ends the cleaning up, so it has an end of its own)
  deadline=$((SECONDS + 120))
  for pid in $(jobs -pr); do stop_tree "$pid"; done
  if [ -n "${COMMA_LIVE_LOGS:-}" ]; then
    mkdir -p "$COMMA_LIVE_LOGS"
    for name in $(ask ps -a --filter "$mine" --format '{{.Names}}' 2>/dev/null); do
      ask logs "$name" >"$tmp/${name#"$project-"}.log" 2>&1 || true
    done
    cp "$tmp"/*.log "$COMMA_LIVE_LOGS/" 2>/dev/null || true
  fi
  sweep || rc=1
  rm -rf "$tmp"
  exit "$rc"
}
trap finish EXIT
trap 'exit 130' INT
trap 'exit 143' TERM HUP

if [ "$engine" = podman ]; then
  # (it ends by itself once unused for so long, if this script could not end it)
  podman system service --time=900 "unix://$tmp/podman.sock" >"$tmp/podman.log" 2>&1 &
  for _ in $(seq 100); do [ -S "$tmp/podman.sock" ] && break; sleep 0.1; done
  export DOCKER_HOST=unix://$tmp/podman.sock
fi
free_ports() { python3 -c 'import socket
s = [socket.socket() for _ in range(4)]
for x in s: x.bind(("127.0.0.1", 0))
print(*(x.getsockname()[1] for x in s))'; }
read -r COMMA_LIVE_PORT COMMA_MAILPIT_PORT COMMA_SALIX_PORT COMMA_LIVE_GATE_PORT < <(free_ports)
# (two runs at once on one subnet: the second does not start its server, one time in 4064)
COMMA_LIVE_NET=10.$((RANDOM % 16 + 224)).$((RANDOM % 254 + 1))
export COMMA_LIVE_IMAGE COMMA_LIVE_PORT COMMA_MAILPIT_PORT COMMA_SALIX_PORT COMMA_LIVE_GATE_PORT COMMA_LIVE_NET
export COMPOSE_PROJECT_NAME=$project
# What the containers mount is read there by other users: a copy they may read, however this checkout's umask left it.
stack=$tmp/stack
mkdir -p "$stack/systems/scripts"
cp -R "$root/compose.yaml" "$root/selfhost" "$stack/"
cp "$root/systems/scripts/local-llm-mock.mjs" "$stack/systems/scripts/"
# (as many answers as the runs need: the script's own limit, 20, is for a person's local stack)
sed -i 's/^const maxVisibleSends = 20;$/const maxVisibleSends = 400;/' "$stack/systems/scripts/local-llm-mock.mjs"
grep -q '^const maxVisibleSends = 400;$' "$stack/systems/scripts/local-llm-mock.mjs" || die "the scripted model's limit is no longer where it was"
cp "$here/gate.mjs" "$stack/"
chmod -R a+rX "$stack"
export COMPOSE_FILE=$stack/compose.yaml:$stack/selfhost/compose.test.yaml:$here/compose.live.yaml

# --- The client, built while the server starts -----------------------------------------------------------------------

package=packages/comma_net/live_e2e
build() { (cd "$1" && timeout --foreground -k 5 600 "$pionc" build --release "$package" -o "$tmp/$2") >"$tmp/build-$2.log" 2>&1; }
# A copy of the client with one thing in it broken: <name> <file> <sed script>, and again where it is in two files.
plant() {
  local name=$1
  shift
  mkdir "$tmp/$name.src"
  # (what a package names outside clients/pion is found from the copy too)
  cp -R "$pion/." "$tmp/$name.src/"
  while [ $# -gt 0 ]; do
    sed -i "$2" "$tmp/$name.src/$1"
    if cmp -s "$pion/$1" "$tmp/$name.src/$1"; then die "control $name: its line is no longer in $1"; fi
    shift 2
  done
}
# The controls: <name> <the part it runs> <the step that must fail> <what its log must say was done before>, and, where
# that step could end the same way without the broken thing seen, <what its failure must say was seen>.
control_list=()
control() { control_list+=("$1|$2|$3|$4|${5-}"); }
if [ "$controls" = 1 ]; then
  control no-feed core "the change feed" "it wrote to the Task (202)"
  plant no-feed packages/comma_protocol/src/api.pion 's|/conversations/events?changes=1|/conversations/events?changes=0|'
  control no-cleanup core "the deleted Task's copy and draft to go" "[server] delete: :ok"
  plant no-cleanup packages/comma_core/src/kept_follow.pion 's|if deleted && !self\.chats|if false \&\& deleted \&\& !self.chats|'
  # #9072: Resend goes back to the code already sent
  control no-resend tasks "the second code" "Resend pressed"
  plant no-resend packages/comma_core/src/session.pion 's/if !resend && self\.resumable_email(/if self.resumable_email(/'
  # #9070: a Task's row without its model
  control no-model tasks "the rows as the server has them" "the Tasks another client made"
  plant no-model packages/comma_protocol/src/models.pion 's/Some(m) => decode_task_model(m)$/Some(_) => None/'
  # #9089: read ahead in the list's order, not the board's
  control list-order tasks "the next card's chat read ahead" "the server keeps the board's order"
  plant list-order packages/comma_bridge/src/bridge.pion 's/for id in m\.task_sequence() { ids\.push(id) }/for row in m.tasks.get() { ids.push(row.id) }/'
  # #9084: an archived Task taken for any other
  control archived-open tasks "the archived Task read-only" "another client archives it (200)"
  plant archived-open packages/comma_app_state/src/task_work.pion 's/self\.more\.work\.archived\.get()\.contains(thread)/false \&\& &/'
  # #9136: a feed's reply takes the chat's draft with it
  control reply-takes-draft tasks "the draft beside the reply" "it is one message of the open chat"
  plant reply-takes-draft packages/comma_core/src/task_feed.pion 's/self\.send_text(c, conv, words, false)/self.send_text(c, conv, words, true)/'
  # #9120: a failed Task leaves the dock as a cancelled one does
  control failed-gone tasks "the failed Task kept docked" "[server] fail: :ok"
  plant failed-gone packages/comma_app_state/src/task_dock.pion 's/TaskState::Cancelled => status == "failed" .*/TaskState::Cancelled => false/'
  # #9131: a device's offer without its name
  control no-device-name tasks "the device's name in Home" "a phone reports a device to set up (202)"
  plant no-device-name packages/comma_bridge/src/bridge.pion 's/pieces\.push((name, true))/pieces.push(("", true))/'
  # #9057: a workspace still being set up taken for a failed read
  control setup-fails faults "the models once it is set up" "it has no model yet"
  plant setup-fails packages/comma_core/src/task_places.pion 's/if self\.devices\.models_held == ws {$/if false {/'
  # #9054: a refused read of the profiles taken for none
  control refused-empty faults "the models after one read was refused" "the read of the keys was refused"
  plant refused-empty packages/comma_core/src/task_places.pion 's/match (self\.devices\.catalog, self\.devices\.profiles, self\.devices\.agents) {/match (self.devices.catalog, Some(self.devices.profiles.unwrap_or([])), self.devices.agents) {/'
  # #9125: a Task that does not say what it was delegated for
  control no-origin faults "the words from Home over the Task" "the Task the Router made"
  plant no-origin packages/comma_core/src/task_origin.pion 's/c\.origin_messages = origin_words(said)$/c.origin_messages = []/'
  # #9162: a feed's reply that failed while its workspace was left, forgotten
  control reply-forgotten faults "why the reply failed" "there the reply is refused"
  plant reply-forgotten packages/comma_core/src/task_feed.pion 's/^  next\.push((group, conv, why))$/  ()/'
  # #9086: Home's chat still shown once refused
  control refused-shown faults "the refused chat gone" "the server refuses the chat of a group"
  plant refused-shown packages/comma_core/src/home.pion 's/self\.leave_home(confirmed=true)/self.leave_home(confirmed=false)/'
  # #9196: a match the chat does not hold is waited for, and never read.
  control match-unread pages "the match brought into sight" "the open chat does not hold that one"
  plant match-unread packages/comma_app/src/chat.pion 's/^\( *\)mdl\.act(.*MoreCmd::MessageContext(thread, target).*$/\1()/'
  # #9167: the dock takes in the questions of folded threads too.
  control folded-asked pages "the chat's own question alone in the dock" "ok   the app has the folded question, and the chat's last is on the page" "a third stays there: true"
  plant folded-asked packages/comma_bridge/src/router_threads.pion 's/^  let (msgs, roots) = l\.folded_requests$/  let (held, roots) = l.folded_requests\n  let msgs = held.copy()\n  for a in l.ahead_said {\n    for q in self.ports.core.router_thread_questions(l.target(a.0)) {\n      if q.card.message_id != a.0 { attach(msgs, q.card.message_id, comma_app_state::Part::Card(comma_app_state::Card::Question(q.card.message_id, q.card.prompt, [], comma_app_state::question_plain))) }\n    }\n  }/' \
    packages/comma_app/src/attention.pion '/^  \/\/ 1\. Open or failed/,/^  for m in messages {$/s/^  for m in messages {$/  let all = messages.copy()\n  for m in folded { all.push(m) }\n  for m in all {/'
  # #9050: with no computer, a request waits for one.
  control no-place pages "the request's place" "another person joins by a link"
  plant no-place packages/comma_app/src/inbox.pion 's/^  self\.chosen\.set(Some(if next != "" { \(.*\) } else { .* }))$/  if next != "" { self.chosen.set(Some(\1)) }/'
  # #9096: Home's Add button as if its chat were there.
  control add-always pages "the Add button without a chat" "the server refuses the chat of a group"
  plant add-always packages/comma_app/src/chat.pion 's/let no_add = fn() { off() || !m.takes_files(thread) }/let no_add = fn() { off() }/'
fi
(
  build "$pion" probe || exit 1
  for c in ${control_list[@]+"${control_list[@]}"}; do build "$tmp/${c%%|*}.src" "${c%%|*}" || exit 1; done
) &
builder=$!

# --- The server --------------------------------------------------------------------------------------------------------

t0=$SECONDS
echo "live_e2e: $COMMA_LIVE_IMAGE as $project"
services=(configure minio buckets postgres redis clickhouse mailpit llm-mock gate migrate comma)
# (in the background and waited for, so that a signal is heard at once)
timeout --foreground -k 5 1200 "${compose[@]}" pull -q --policy missing "${services[@]}" >"$tmp/pull.log" 2>&1 &
wait $! || { tail -20 "$tmp/pull.log"; die "an image could not be pulled (in 20 minutes)"; }
t1=$SECONDS
timeout --foreground -k 5 420 "${compose[@]}" up -d --no-build --wait --wait-timeout 240 comma gate >"$tmp/up.log" 2>&1 &
wait $! || {
  tail -n 3 "$tmp/up.log"
  for name in "$project-migrate-1" "$project-comma-1"; do
    echo "== $name"; ask logs --tail 20 "$name" 2>&1 | cut -c1-300 || true
  done
  die "the server did not start"; }
# (the search in a chat, opened as a release does once every server runs it)
ask exec "$project-comma-1" /bin/sh /selfhost/entrypoint.sh rpc 'IO.puts("search: #{inspect(SalixStore.ConversationSearch.open_after_rollout("live_e2e"))}")' >"$tmp/search.log" 2>&1 </dev/null || true
grep -qF 'search: {:ok, :opened}' "$tmp/search.log" || die "the server's search was not opened: $(tail -c 600 "$tmp/search.log" | tr '\r\n' '  ')"
echo "live_e2e: images $((t1 - t0)) s, an empty database to a ready server $((SECONDS - t1)) s"
wait "$builder" || { tail -n 20 "$tmp"/build-*.log | cut -c1-600; die "the client did not build (each in 10 minutes)"; }

# So many at once, the scripted model started anew for each batch.
BATCH=6
fresh_model() {
  local mock=$project-llm-mock-1
  ask kill "$mock" >/dev/null 2>&1 || true
  ask wait "$mock" >/dev/null 2>&1 || true
  local until=$((SECONDS + 60))
  while [ "$SECONDS" -lt "$until" ]; do
    # (again until it answers: right after a kill, Podman's start may say it did and not have, one time in eight; to one
    # that runs, a start is nothing)
    ask start "$mock" >/dev/null 2>&1 || true
    if ask exec "$project-comma-1" curl -s -m 2 -o /dev/null http://llm-mock:23123/; then return 0; fi
    sleep 0.25
  done
  [ "$(ask inspect --format '{{.State.Running}}' "$project-comma-1" 2>/dev/null)" = true ] || die "the server stopped before the probes had ended"
  die "the scripted model did not come back"
}
# (Elixir: what the Group's Router says in a chat, waking no one, in answer to a message or to none)
router_says='say = fn group, chat, to, content -> {:ok, agents} = SalixIM.GroupDirectory.list_group_agents(group); router = Enum.find(agents, &(&1["role"] == "router")); {:ok, sent} = SalixIM.Provider.call_api(router["agent_id"], "internal", "internal.send_message", %{"connect_id" => "internal", "params" => %{"conversation_id" => chat, "reply_to_message_id" => to, "delivery_filter" => %{"participant_ids" => []}, "content" => content}}); sent["message_id"] end; text = fn words -> %{"type" => "text", "text" => words} end; ask = fn words -> %{"type" => "question", "prompt" => words, "choices" => ["Yes", "No"], "skip_behavior" => "dismiss"} end;'
# <binary> <log> <part>: one probe, with an address and a cache of its own; what no client may do to a Task (delete it,
# make it fail), a second workspace of the account's, and what only an Agent says (a long Task's messages; two questions
# in the chat and one in a thread of it), is done on the server when it asks.
probe() {
  mkdir "$tmp/$2.d"
  COMMA_LIVE_API=http://127.0.0.1:$COMMA_LIVE_PORT COMMA_LIVE_MAILPIT=http://127.0.0.1:$COMMA_MAILPIT_PORT \
    COMMA_LIVE_GATE=http://127.0.0.1:$COMMA_LIVE_GATE_PORT COMMA_LIVE_CACHE=$tmp/$2.d/cache.db COMMA_LIVE_PART=$3 timeout --foreground -k 5 600 "$tmp/$1" 2>&1 | while IFS= read -r line; do
    printf '%s\n' "$line"
    if [[ "$line" =~ ^NEED_(DELETE|FAIL|LINES|QUESTIONS)\ ([A-Za-z0-9_-]+)(\ ([A-Za-z0-9_-]+))$ || "$line" =~ ^NEED_(WORKSPACE)\ ([A-Za-z0-9_-]+)$ ]]; then
      local id=${BASH_REMATCH[2]} task="\"${BASH_REMATCH[2]}\", \"${BASH_REMATCH[4]-}\"" does with=
      case "${BASH_REMATCH[1]}" in
        DELETE) does="delete: #{inspect(SalixCluster.TaskSchedules.delete_conversation($task))}" ;;
        FAIL) does="fail: #{inspect(elem(SalixCluster.TaskSchedules.update_conversation($task, %{\"status\" => \"failed\"}), 0))}" ;;
        WORKSPACE) does="workspace: #{inspect(elem(Comma.Workspaces.create_for_user(\"$id\", %{\"name\" => \"Second\"}), 0))}" ;;
        LINES)
          with="$router_says for i <- 1..120, do: say.($task, nil, [text.(\"Line #{i} #{if i == 62, do: \"bluebird\", else: \"end\"}\")]);"
          does="lines: :ok" ;;
        QUESTIONS)
          with="$router_says root = say.($task, nil, [text.(\"Plan the offsite\")]); say.($task, root, [text.(\"Pick one.\"), ask.(\"Which week suits the offsite?\")]); for q <- [\"Send the weekly digest?\", \"Keep the meeting notes?\"], do: say.($task, nil, [text.(\"A thought.\"), ask.(q)]);"
          does="questions: :ok" ;;
      esac
      ask exec "$project-comma-1" /bin/sh /selfhost/entrypoint.sh rpc "$with IO.puts(\"   [server] $does\")" \
        >"$tmp/$2.rpc" 2>&1 </dev/null || true
      grep -F '[server]' "$tmp/$2.rpc" || echo "   [server] that was not carried out: $(grep -vF '[info]' "$tmp/$2.rpc" | tail -c 1500 | tr '\r\n' '  ')"
    fi
  done >"$tmp/$2.log"
}
stopped=0
runs=()
for ((i = 1; i <= repeat; i++)); do runs+=("probe|core-$i|core" "probe|tasks-$i|tasks" "probe|faults-$i|faults" "probe|pages-$i|pages"); done
for c in ${control_list[@]+"${control_list[@]}"}; do
  IFS='|' read -r name part _ <<<"$c"
  runs+=("$name|$name|$part")
done
for ((at = 0; at < ${#runs[@]}; at += BATCH)); do
  fresh_model
  pids=()
  for r in "${runs[@]:at:BATCH}"; do
    # (apart: the server sends a few sign-in mails at once and lets the others queue)
    if [ ${#pids[@]} != 0 ]; then sleep 3; fi
    IFS='|' read -r binary name part <<<"$r"
    probe "$binary" "$name" "$part" &
    pids+=($!)
  done
  for pid in "${pids[@]}"; do wait "$pid" || true; done
  if ! ask exec "$project-comma-1" true 2>/dev/null; then stopped=1; break; fi
done

# --- What came of it ----------------------------------------------------------------------------------------------------

bad=0
told() { echo "== $1"; grep -vE '^ +\[core\]|\[stations/me\]' "$tmp/$1.log" | cut -c1-240 || echo "   (it said nothing)"; }
# A control holds when what its step waits for was done before it, and that step is the only one to fail, for what the
# control broke where that is said: <name> <the step> <what the log says was done> <what the failure says, or nothing>.
must_fail() {
  local fails
  fails=$(grep -E '^\[[0-9]+ ms, \+[0-9]+\] FAIL ' "$tmp/$1.log" || true)
  if grep -qF "$3" "$tmp/$1.log" && [ "$(grep -c . <<<"$fails")" = 1 ] && [[ "$fails" == *"FAIL waiting for $2 "*"$4"* ]]; then
    echo "ok   control $1 failed waiting for $2, and nowhere else"
  else
    bad=1; told "$1"; echo "FAIL control $1 did not fail waiting for $2 alone${4:+, with \"$4\"}"
  fi
}
for r in "${runs[@]}"; do
  IFS='|' read -r binary name _ <<<"$r"
  if [ "$binary" = probe ]; then
    told "$name"
    if [ "$(tail -n 1 "$tmp/$name.log")" != "LIVE E2E PASS" ]; then bad=1; echo "FAIL $name"; fi
  fi
done
for c in ${control_list[@]+"${control_list[@]}"}; do
  IFS='|' read -r name _ where done_first seen <<<"$c"
  must_fail "$name" "$where" "$done_first" "$seen"
done
if [ "$stopped" = 1 ]; then bad=1; echo "FAIL the server stopped before the probes had ended (something else on this machine?): what they said means nothing"; fi
echo "live_e2e: $([ "$bad" = 0 ] && echo PASS || echo FAIL), $((SECONDS - t0)) s in all"
exit "$bad"
