#!/usr/bin/env bash
# Runs Gradle on CI. On Linux, if memory or disk runs low, it prints the largest
# processes and stops the build, so the job fails with a log instead of the
# runner losing contact with GitHub and taking the log with it.
set -euo pipefail

min_memory_mb=2048
min_disk_mb=2048

report() {
  free -m
  df -h .
  echo "Threads: $(ps -eLo pid --no-headers | wc -l)"
  ps -eo pid,rss,nlwp,etime,args --sort=-rss | head -15 | cut -c1-200
}

# The SDK comes whole from .github/actions/setup-android: a package Gradle
# would download mid-build (minutes from Google, on every run) fails instead.
daemon=--no-daemon
if [[ ${CI_GRADLE_DAEMON:-} == 1 ]]; then daemon=--daemon; fi
gradle_args=("$daemon" --max-workers=2 --console=plain --build-cache -Pandroid.builder.sdkDownload=false)

# Digit limits keep Bash arithmetic and Gradle's int parsing from overflowing.
is_small_count() { [[ "$1" =~ ^[1-9][0-9]{0,8}$ ]]; }
is_bytes() { [[ "$1" =~ ^[1-9][0-9]{0,17}$ ]]; }
is_pos_int() { [[ "$1" =~ ^[1-9][0-9]*$ ]]; }

# The watch reads Linux's /proc; elsewhere (the macOS Tartelet VMs) Gradle
# runs unwatched. The 2 workers above are for the 2-core Linux containers:
# a macOS VM with at least 4 cores and 12 GB runs 4 workers and the projects
# in parallel. CI_GRADLE_MAX_WORKERS sets the count, at most the core count.
if [[ "$(uname)" != Linux ]]; then
  ncpu="$(sysctl -n hw.ncpu 2>/dev/null || true)"
  is_small_count "$ncpu" || ncpu=2
  memsize="$(sysctl -n hw.memsize 2>/dev/null || true)"
  is_bytes "$memsize" || memsize=0
  mem_gb=$((memsize / 1073741824))
  workers=2
  if ((mem_gb >= 12 && ncpu >= 4)); then workers=4; fi
  if is_small_count "${CI_GRADLE_MAX_WORKERS:-}"; then
    workers=$CI_GRADLE_MAX_WORKERS
  elif is_pos_int "${CI_GRADLE_MAX_WORKERS:-}"; then
    workers=$ncpu
  fi
  if ((workers > ncpu)); then workers=$ncpu; fi
  parallel=false
  gradle_args=("${gradle_args[@]/#--max-workers=2/--max-workers=$workers}")
  if ((workers > 2)); then
    parallel=true
    gradle_args+=(--parallel)
  fi
  echo "[ci-gradle] darwin: ncpu=${ncpu} mem=${mem_gb}GB max-workers=${workers} parallel=${parallel}"
  exec ./gradlew "${gradle_args[@]}" "$@"
fi

setsid ./gradlew "${gradle_args[@]}" "$@" &
gradle=$!
seconds=0
while kill -0 "$gradle" 2>/dev/null; do
  sleep 2
  seconds=$((seconds + 2))
  memory=$(awk '/^MemAvailable:/ { print int($2 / 1024) }' /proc/meminfo)
  # In a container the cgroup limit, not the host's free memory, is what
  # runs out. Its inactive page cache is reclaimable, as in MemAvailable.
  if [[ -r /sys/fs/cgroup/memory.max && "$(< /sys/fs/cgroup/memory.max)" != max ]]; then
    inactive=$(awk '/^inactive_file / { print $2 }' /sys/fs/cgroup/memory.stat)
    limit=$((($(< /sys/fs/cgroup/memory.max) - $(< /sys/fs/cgroup/memory.current) + inactive) / 1048576))
    if ((limit < memory)); then memory=$limit; fi
  fi
  disk=$(df -Pm . | awk 'NR == 2 { print $4 }')
  if ((seconds % 60 == 0)); then
    echo "[ci-gradle] ${seconds}s: ${memory} MB memory and ${disk} MB disk available"
  fi
  if ((memory < min_memory_mb || disk < min_disk_mb)); then
    echo "::error::Stopping Gradle: ${memory} MB memory and ${disk} MB disk available."
    report
    # Gradle, its test workers and the Kotlin daemon are this job's only Java processes.
    kill -KILL -- "-$gradle" 2>/dev/null || true
    pkill -KILL java || true
    exit 1
  fi
done
wait "$gradle"
