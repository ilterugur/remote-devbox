#!/usr/bin/env bash
set -euo pipefail

repo_root=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
gate=${1:-"$repo_root/scripts/devbox-heavy-command.sh"}

fail() {
  echo "heavy command gate: FAIL: $*" >&2
  exit 1
}

[[ -x "$gate" ]] || fail "missing executable $gate"

if ! command -v flock >/dev/null 2>&1; then
  echo "heavy command gate: SKIP (flock is unavailable on this platform)"
  exit 0
fi

tmp=$(mktemp -d)
trap 'rm -rf -- "$tmp"' EXIT
mkdir -p "$tmp/gate-bin" "$tmp/real-bin" "$tmp/runtime"
chmod 700 "$tmp/runtime"

for command_name in bun node; do
  ln -s "$gate" "$tmp/gate-bin/$command_name"
done

cat >"$tmp/real-bin/fake-command" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail

state_dir=${DEVBOX_GATE_TEST_STATE:?}

if [[ -n "${DEVBOX_GATE_CAPTURE_ARGS:-}" ]]; then
  printf '%s\n' "$@" >"$DEVBOX_GATE_CAPTURE_ARGS"
fi
exec 8>>"$state_dir/counter.lock"
flock 8
active=$(cat "$state_dir/active" 2>/dev/null || echo 0)
active=$((active + 1))
printf '%s\n' "$active" >"$state_dir/active"
maximum=$(cat "$state_dir/maximum" 2>/dev/null || echo 0)
if (( active > maximum )); then
  printf '%s\n' "$active" >"$state_dir/maximum"
fi
flock -u 8

# Close every descriptor this subshell inherited on a slot file, the way a Node/Bun
# subprocess launcher closes non-stdio descriptors in its children.
close_slot_fds() {
  local fd
  for fd in /proc/$BASHPID/fd/*; do
    [[ "$(readlink "$fd" 2>/dev/null)" == */agent-devbox/heavy-job*.lock ]] || continue
    eval "exec ${fd##*/}>&-"
  done
}

if [[ " $* " == *" build:nested-stripped "* ]]; then
  # Turbo's strict environment drops every DEVBOX_* variable. The nested command still
  # belongs to the same bounded scope and must not queue behind it.
  (
    close_slot_fds
    env -u DEVBOX_HEAVY_JOB_MEMORY_MAX -u DEVBOX_HEAVY_JOB_CATEGORIES \
      bun ./scripts/generate-declarations.ts
  )
elif [[ " $* " == *" build:nested "* ]]; then
  # The child lost the descriptor but its parent still holds the slot, so a nested
  # shim must recognise that ancestor instead of deadlocking.
  (
    close_slot_fds
    bun ./scripts/generate-declarations.ts
  )
else
  sleep "${DEVBOX_GATE_TEST_SLEEP:-0.35}"
fi

flock 8
active=$(cat "$state_dir/active")
printf '%s\n' "$((active - 1))" >"$state_dir/active"
flock -u 8

[[ " $* " != *" build:fail "* ]] || exit 42
EOF
chmod 755 "$tmp/real-bin/fake-command"
ln -s fake-command "$tmp/real-bin/bun"
ln -s fake-command "$tmp/real-bin/node"

# A real Bun for the parsing checks further down, skipping gate shims and mise's.
real_bun=${DEVBOX_GATE_TEST_REAL_BUN:-}
if [[ -z "$real_bun" ]]; then
  while IFS= read -r candidate; do
    candidate=$(readlink -f "$candidate")
    [[ "${candidate##*/}" == bun ]] || continue
    real_bun=$candidate
    break
  done < <(type -a -P bun)
fi

export PATH="$tmp/gate-bin:$tmp/real-bin:/usr/bin:/bin"
export XDG_RUNTIME_DIR="$tmp/runtime"
export DEVBOX_GATE_TEST_STATE="$tmp"
# A provisioned box has its own slot counts, budgets and kill guard. None of them may
# reach the suite: with more than one slot, the serialisation checks cannot hold.
unset "${!DEVBOX_HEAVY_JOB_@}" DEVBOX_BUN_KILL_GUARD GOMEMLIMIT
export DEVBOX_HEAVY_GATE_SLOTS_FILE="$tmp/no-slots"

reset_counter() {
  printf '0\n' >"$tmp/active"
  printf '0\n' >"$tmp/maximum"
}

reset_counter
export DEVBOX_HEAVY_JOB_WARN_AFTER_SEC=0
bun run build >"$tmp/heavy-a.out" 2>"$tmp/heavy-a.err" &
heavy_a=$!
node node_modules/typescript/bin/tsc >"$tmp/heavy-b.out" 2>"$tmp/heavy-b.err" &
heavy_b=$!
wait "$heavy_a"
wait "$heavy_b"
[[ $(cat "$tmp/maximum") == 1 ]] || fail "heavy commands overlapped"
grep -q "waiting for the shared heavy-job slot" "$tmp/heavy-a.err" "$tmp/heavy-b.err" \
  || fail "queued command did not explain why it was waiting"

reset_counter
export DEVBOX_HEAVY_JOB_CATEGORIES=build,typecheck,generate
bun run test &
category_a=$!
bun run test &
category_b=$!
wait "$category_a"
wait "$category_b"
[[ $(cat "$tmp/maximum") == 2 ]] || fail "disabled test category was serialized"
unset DEVBOX_HEAVY_JOB_CATEGORIES

reset_counter
export DEVBOX_HEAVY_JOB_CATEGORIES=
bun run build &
empty_categories_a=$!
bun run build &
empty_categories_b=$!
wait "$empty_categories_a"
wait "$empty_categories_b"
[[ $(cat "$tmp/maximum") == 2 ]] || fail "an explicitly empty category set fell back to all categories"
unset DEVBOX_HEAVY_JOB_CATEGORIES

reset_counter
export DEVBOX_GATE_TEST_SLEEP=2
bun run build &
timeout_holder=$!
for _ in $(seq 1 50); do
  [[ $(cat "$tmp/active") == 1 ]] && break
  sleep 0.02
done
[[ $(cat "$tmp/active") == 1 ]] || fail "timeout holder did not acquire the slot"
set +e
DEVBOX_HEAVY_JOB_WAIT_TIMEOUT_SEC=1 DEVBOX_HEAVY_JOB_WARN_AFTER_SEC=0 \
  bun run build >"$tmp/timeout.out" 2>"$tmp/timeout.err"
timeout_status=$?
set -e
[[ $timeout_status -eq 75 ]] || fail "wait timeout did not exit 75 (got $timeout_status)"
grep -q "timed out waiting for the shared heavy-job slot" "$tmp/timeout.err" \
  || fail "wait timeout did not explain the failure"
wait "$timeout_holder"
unset DEVBOX_GATE_TEST_SLEEP

reset_counter
bun --version &
light_a=$!
node --version &
light_b=$!
wait "$light_a"
wait "$light_b"
[[ $(cat "$tmp/maximum") == 2 ]] || fail "light commands were serialized"

# Bun reads the two-word `--preload <file>` as "what follows is a script name": `bun run
# lint` printed usage and exited 0 without running the check, and `bun install` failed
# with `Script not found`. The one-word `--preload=<file>` keeps the subcommand, except
# for the package-manager and `x` subcommands, which reject the flag altogether.
ln -s fake-command "$tmp/real-bin/bunx"
ln -s "$gate" "$tmp/gate-bin/bunx"
guard_path="$tmp/process-kill-guard.ts"
touch "$guard_path"

# Prints the arguments the real tool received.
tool_argv() {
  rm -f "$tmp/guard.args"
  DEVBOX_BUN_KILL_GUARD="$guard_path" DEVBOX_GATE_CAPTURE_ARGS="$tmp/guard.args" \
    DEVBOX_GATE_TEST_SLEEP=0 "$@"
  paste -sd' ' "$tmp/guard.args"
}

for line in 'run lint' 'lint' 'script.ts' 'run install' 'script.ts add' 'test' \
  'build ./index.ts' 'exec ls' '--bun run lint' '--cwd=app run lint' '-e 1' '--version'; do
  read -ra words <<<"$line"
  got=$(tool_argv bun "${words[@]}")
  [[ "$got" == "--preload=$guard_path $line" ]] \
    || fail "bun $line did not preload the signal guard in one word: $got"
done

for line in 'install' 'i' 'ci' 'add zod' 'a zod' 'remove zod' 'rm zod' 'r zod' \
  'uninstall zod' 'update' 'up' 'audit' 'outdated' 'dedupe' 'prune' 'list' 'why zod' \
  'info zod' 'pm ls' 'whoami' 'patch zod' 'patch-commit dir' 'link' 'unlink' 'publish' \
  'x tsc' '--bun x tsc' '--silent install' '--cwd=app add zod'; do
  read -ra words <<<"$line"
  got=$(tool_argv bun "${words[@]}")
  [[ "$got" == "$line" ]] || fail "bun $line must run without the preload flag: $got"
done

got=$(tool_argv bunx tsc --noEmit)
[[ "$got" == 'tsc --noEmit' ]] || fail "bunx received a preload flag: $got"

# The fake tool cannot know how Bun parses its own command line, so ask the real one.
# The script leaves a file behind: Bun's usage text lists the script's source, so
# matching on output would pass for a script that never ran.
if [[ -n "$real_bun" ]]; then
  mkdir -p "$tmp/real-bun-bin" "$tmp/bun-project" "$tmp/bun-home"
  ln -s "$real_bun" "$tmp/real-bun-bin/bun"
  printf '{"name":"probe","scripts":{"lint":"touch lint-ran"}}\n' >"$tmp/bun-project/package.json"
  printf 'process.kill(-1, 0);\n' >"$tmp/bun-project/signal-all.ts"
  gated_real_bun() (
    cd "$tmp/bun-project"
    HOME="$tmp/bun-home" PATH="$tmp/gate-bin:$tmp/real-bun-bin:/usr/bin:/bin" \
      DEVBOX_BUN_KILL_GUARD="$repo_root/scripts/devbox-process-kill-guard.ts" \
      timeout 20 bun "$@" 2>&1
  )
  for line in 'run lint' 'lint' '--bun run lint' "--cwd=$tmp/bun-project run lint"; do
    read -ra words <<<"$line"
    rm -f "$tmp/bun-project/lint-ran"
    out=$(gated_real_bun "${words[@]}") || fail "real bun $line failed: $out"
    [[ -e "$tmp/bun-project/lint-ran" ]] || fail "real bun $line never ran the script: $out"
  done
  out=$(gated_real_bun install) || fail "real bun install failed behind the gate: $out"
  # Signal 0 only probes permission, so an unguarded run is harmless as well as a failure.
  for line in 'signal-all.ts' 'run signal-all.ts' '-e process.kill(-1,0)'; do
    read -ra words <<<"$line"
    out=$(gated_real_bun "${words[@]}") && fail "real bun $line ran without the signal guard"
    [[ "$out" == *"Refusing to signal every process"* ]] \
      || fail "real bun $line failed for another reason: $out"
  done
else
  echo "heavy command gate: SKIP real bun parsing (no bun outside the shims)"
fi

# A direct `tsc` is the heaviest thing an agent runs and the only one mise does not
# shadow on PATH, so it is the one command that always reached the gate. It was also
# the one the gate declined: its case arm set a status the function then discarded by
# ending in `return 1`, so every direct tsc ran unqueued.
reset_counter
ln -s fake-command "$tmp/real-bin/tsc"
ln -s "$gate" "$tmp/gate-bin/tsc"
export DEVBOX_GATE_TEST_SLEEP=0.35
tsc --noEmit &
serial_a=$!
tsc --noEmit &
serial_b=$!
wait "$serial_a"
wait "$serial_b"
unset DEVBOX_GATE_TEST_SLEEP
[[ $(cat "$tmp/maximum") == 1 ]] || fail "two direct tsc runs overlapped"

reset_counter
timeout 3 bun run build:nested
[[ $(cat "$tmp/active") == 0 ]] || fail "nested heavy command leaked active state"

set +e
bun run build:fail
failure_status=$?
set -e
[[ $failure_status -eq 42 ]] || fail "child exit status was not preserved"
timeout 3 bun run build

# Slots come from a root-owned roster read at every invocation, so a running fleet sees a
# change without restarting. Two slots let two builds overlap and hold the third back.
export DEVBOX_HEAVY_GATE_SLOTS_FILE="$tmp/slots"
printf 'someone-else 9\n%s 2\n' "$(id -un)" >"$DEVBOX_HEAVY_GATE_SLOTS_FILE"
reset_counter
export DEVBOX_GATE_TEST_SLEEP=1.5
bun run build &
pool_a=$!
bun run build &
pool_b=$!
bun run build &
pool_c=$!
wait "$pool_a" "$pool_b" "$pool_c"
unset DEVBOX_GATE_TEST_SLEEP
[[ $(cat "$tmp/maximum") == 2 ]] || fail "two slots did not run exactly two builds at once (max $(cat "$tmp/maximum"))"

# An unlisted user, or a malformed count, falls back to the single slot.
printf '%s two\n' "$(id -un)" >"$DEVBOX_HEAVY_GATE_SLOTS_FILE"
reset_counter
bun run build &
malformed_a=$!
bun run build &
malformed_b=$!
wait "$malformed_a" "$malformed_b"
[[ $(cat "$tmp/maximum") == 1 ]] || fail "a malformed slot count did not fall back to one slot"
export DEVBOX_HEAVY_GATE_SLOTS_FILE="$tmp/no-slots"

# Agents wrap scripts in a hand-written `flock` on the gate's lock. The gated command
# inside must run under that held slot: with one slot, queueing for another deadlocks.
reset_counter
mkdir -p "$tmp/runtime/agent-devbox"
timeout 5 flock "$tmp/runtime/agent-devbox/heavy-job.lock" bun run build \
  || fail "a gated command under a hand-written flock on the slot deadlocked"

# cargo: compiling and testing are heavy, `cargo run` starts servers and must never
# hold a slot for the server's lifetime.
ln -s fake-command "$tmp/real-bin/cargo"
ln -s "$gate" "$tmp/gate-bin/cargo"
reset_counter
cargo +stable build --release &
cargo_a=$!
cargo -C crates/engine test &
cargo_b=$!
wait "$cargo_a" "$cargo_b"
[[ $(cat "$tmp/maximum") == 1 ]] || fail "cargo build and cargo test overlapped"
reset_counter
cargo run &
cargo_run_a=$!
cargo run &
cargo_run_b=$!
wait "$cargo_run_a" "$cargo_run_b"
[[ $(cat "$tmp/maximum") == 2 ]] || fail "cargo run was serialized"

# A language server or a watcher never exits, so a slot it takes is never given back:
# enough idle `tsc --lsp --stdio` processes hold every slot and stop every other job.
for command_name in npm turbo; do
  ln -s fake-command "$tmp/real-bin/$command_name"
  ln -s "$gate" "$tmp/gate-bin/$command_name"
done

# Occupies the only slot from a process that is not an ancestor of the gated commands.
hold_slot() {
  local lock="$tmp/runtime/agent-devbox/heavy-job.lock"
  (
    exec 9>>"$lock"
    flock 9
    exec sleep 60
  ) &
  slot_holder=$!
  while flock -n "$lock" true; do sleep 0.02; done
}

release_slot() {
  kill "$slot_holder"
  wait "$slot_holder" 2>/dev/null || true
}

must_not_queue() {
  DEVBOX_GATE_TEST_SLEEP=0 DEVBOX_HEAVY_JOB_WAIT_TIMEOUT_SEC=1 "$@" >/dev/null 2>&1 \
    || fail "a long-running command queued for a slot: $*"
}

must_queue() {
  local status=0
  DEVBOX_GATE_TEST_SLEEP=0 DEVBOX_HEAVY_JOB_WAIT_TIMEOUT_SEC=1 "$@" >/dev/null 2>&1 || status=$?
  [[ $status -eq 75 ]] || fail "a finite heavy command ran beside the pool: $* (status $status)"
}

reset_counter
hold_slot
must_not_queue tsc --lsp --stdio
must_not_queue bunx tsc --lsp --stdio
must_not_queue node node_modules/typescript/lib/tsc.js --stdio
must_not_queue tsc --noEmit --watch
must_not_queue tsc -w
must_not_queue bun tsc -w
must_not_queue bun test --watch
must_not_queue bun run typecheck --watch
must_not_queue bun run typecheck:watch
must_not_queue bun run build:watch:api
must_not_queue turbo watch build
must_not_queue bunx turbo watch build
must_queue tsc --noEmit
must_queue tsc --noEmit --watch=false
# `-w` is a workspace to npm and `watch` a file filter to bun test, not watch mode.
must_queue npm run build -w api
must_queue bun test watch
# A repository's test driver starts its workers through process.execPath, past this shim, so
# the driver itself has to hold the slot. Other scripts of the same kind stay light.
for driver in test.ts test.mts test-native-chunks.ts run-api-test-lanes.ts verify.ts; do
  must_queue bun "scripts/$driver"
done
must_not_queue bun scripts/latest.ts
must_not_queue bun scripts/verify-links.ts
release_slot

# Several idle language servers, then a build.
reset_counter
servers=()
for _ in 1 2 3 4; do
  DEVBOX_GATE_TEST_SLEEP=3 tsc --lsp --stdio &
  servers+=("$!")
done
for _ in $(seq 1 100); do
  [[ $(cat "$tmp/active") == 4 ]] && break
  sleep 0.02
done
[[ $(cat "$tmp/active") == 4 ]] || fail "language servers did not all start"
DEVBOX_GATE_TEST_SLEEP=0 DEVBOX_HEAVY_JOB_WAIT_TIMEOUT_SEC=1 bun run build \
  || fail "idle language servers blocked a build"
wait "${servers[@]}"

# A queued command says who holds each slot and since when.
reset_counter
DEVBOX_GATE_TEST_SLEEP=2 bun run build &
reported_holder=$!
for _ in $(seq 1 100); do
  [[ $(cat "$tmp/active") == 1 ]] && break
  sleep 0.02
done
[[ $(cat "$tmp/active") == 1 ]] || fail "reported holder did not acquire the slot"
DEVBOX_GATE_TEST_SLEEP=0 DEVBOX_HEAVY_JOB_WARN_AFTER_SEC=0 bun run build 2>"$tmp/holder.err"
grep -Eq "slot 0 held since [0-9]{4}-[0-9]{2}-[0-9]{2} [0-9]{2}:[0-9]{2}:[0-9]{2} by pid $reported_holder: " \
  "$tmp/holder.err" || fail "queued command did not name the holder: $(<"$tmp/holder.err")"
grep -Fq "bun run build (in $PWD)" "$tmp/holder.err" \
  || fail "holder report lacks the command and directory: $(<"$tmp/holder.err")"
wait "$reported_holder"

# A hand-written flock records nothing; the previous job's record must not be blamed.
hold_slot
DEVBOX_HEAVY_JOB_WAIT_TIMEOUT_SEC=1 DEVBOX_HEAVY_JOB_WARN_AFTER_SEC=0 \
  bun run build >/dev/null 2>"$tmp/holder.err" || true
grep -Fq "slot 0 held by a process the gate did not record" "$tmp/holder.err" \
  || fail "a stale holder record was reported: $(<"$tmp/holder.err")"
release_slot

# The lock bounds how many heavy jobs run; it never bounded how large one gets. These
# cover the ceiling that does: a scope of the job's own, so a runaway compiler dies
# alone instead of throttling the agent host that serves every session.
reset_counter
cat >"$tmp/real-bin/scope-probe" <<'EOF'
#!/usr/bin/env bash
own_cgroup=$(cut -d: -f3 /proc/self/cgroup)
printf '%s\n' "$own_cgroup"
printf 'GOMEMLIMIT=%s\n' "${GOMEMLIMIT-unset}"
# Read the ceiling from inside, while the scope is still alive: --collect removes the
# unit the moment this process exits, so the caller cannot read it afterwards.
printf 'MEMMAX=%s\n' "$(cat "/sys/fs/cgroup${own_cgroup}/memory.max" 2>/dev/null || echo unknown)"
printf 'PID=%s\n' "$$"
sleep "${DEVBOX_GATE_TEST_SLEEP:-0}"
[[ " $* " != *" probe:fail "* ]] || exit 42
EOF
chmod 755 "$tmp/real-bin/scope-probe"
ln -s scope-probe "$tmp/real-bin/next"
ln -s "$gate" "$tmp/gate-bin/next"

# The harness points XDG_RUNTIME_DIR at a private directory so the lock stays hermetic,
# which also hides the user bus systemd-run needs. Link the real socket in rather than
# giving the lock back to the box: an ssh session's own cgroup is already a *.scope, so
# the ambient cgroup is captured here to compare against instead of matching on ".scope".
real_runtime=${DEVBOX_GATE_TEST_REAL_RUNTIME:-/run/user/$(id -u)}
mkdir -p "$tmp/runtime/systemd"
for sock in bus systemd/private; do
  [[ -S "$real_runtime/$sock" && ! -e "$tmp/runtime/$sock" ]] &&
    ln -s "$real_runtime/$sock" "$tmp/runtime/$sock"
done
ambient_cgroup=$(cut -d: -f3 /proc/self/cgroup)

if command -v systemd-run >/dev/null 2>&1 &&
   systemd-run --user --scope --quiet --collect /bin/true >/dev/null 2>&1; then
  scope_out=$(DEVBOX_HEAVY_JOB_MEMORY_MAX=1G next build 2>/dev/null)
  scope_cgroup=$(printf '%s\n' "$scope_out" | head -1)
  [[ "$scope_cgroup" != "$ambient_cgroup" ]] \
    || fail "gated job stayed in the ambient cgroup: $scope_cgroup"
  [[ "$scope_cgroup" == *.scope ]] \
    || fail "gated job did not run inside its own scope: $scope_cgroup"
  # Every scope sits under the one slice whose MemoryMax is the shared wall.
  [[ "$scope_cgroup" == */devbox_heavy.slice/*.scope ]] \
    || fail "gated job did not land under the shared heavy-job slice: $scope_cgroup"
  [[ "$scope_out" == *"GOMEMLIMIT=1GiB"* ]] \
    || fail "gated job did not receive GOMEMLIMIT in Go's spelling: $scope_out"

  # A scope that does not actually carry the ceiling is theatre.
  [[ "$scope_out" == *"MEMMAX=1073741824"* ]] \
    || fail "scope carried no ceiling: $scope_out"
  category_scope_out=$(
    DEVBOX_HEAVY_JOB_MEMORY_MAX=1G \
    DEVBOX_HEAVY_JOB_MEMORY_MAX_BUILD=2G \
    next build 2>/dev/null
  )
  [[ "$category_scope_out" == *"MEMMAX=2147483648"* ]] \
    || fail "build scope ignored its category ceiling: $category_scope_out"
  [[ "$category_scope_out" == *"GOMEMLIMIT=2GiB"* ]] \
    || fail "build scope ignored its category Go hint: $category_scope_out"

  # systemd-run exits 1 when it cannot reach a user manager, so the status can never be
  # read as "the scope failed to start". The child's own status must arrive intact.
  set +e
  DEVBOX_HEAVY_JOB_MEMORY_MAX=1G next build probe:fail >/dev/null 2>&1
  scoped_failure=$?
  set -e
  [[ $scoped_failure -eq 42 ]] \
    || fail "scoped child exit status was not preserved (got $scoped_failure)"

  # The slot is held by an inherited descriptor. Wrapping the job in a scope must not
  # break the reentrancy that lets a nested heavy command through.
  reset_counter
  DEVBOX_HEAVY_JOB_MEMORY_MAX=1G timeout 5 bun run build:nested
  [[ $(cat "$tmp/active") == 0 ]] || fail "scoped nested heavy command leaked active state"

  # Turbo also strips every DEVBOX_* ownership variable in strict mode. Scope identity
  # must be enough to recognize the nested work without weakening cross-scope locking.
  reset_counter
  DEVBOX_HEAVY_JOB_MEMORY_MAX=1G timeout 5 bun run build:nested-stripped
  [[ $(cat "$tmp/active") == 0 ]] || fail "scope-local nested command leaked active state"

  # The hole that took the host down three times on 2026-08-31: a fleet whose ancestor
  # daemon was started outside the user's systemd manager inherits no budget, and an
  # unbounded `bun tsc` then reached 33G. An absent budget must still land in a scope
  # that carries the default ceiling.
  reset_counter
  scope_out=$(next build 2>/dev/null) || fail "gate did not run with a defaulted ceiling"
  [[ "$(printf '%s\n' "$scope_out" | head -1)" == *.scope ]] \
    || fail "unbudgeted heavy job ran unscoped: $scope_out"
  [[ "$scope_out" == *"MEMMAX=8589934592"* ]] \
    || fail "defaulted scope carried no 8G ceiling: $scope_out"
  [[ "$scope_out" == *"GOMEMLIMIT=8GiB"* ]] \
    || fail "defaulted scope carried no Go hint: $scope_out"

  # A long-running process takes no slot, so its scope is the only bound left on it:
  # the same per-job ceiling, under the same shared slice. It also keeps the caller's
  # PID, so an editor that signals its language server reaches the server itself.
  hold_slot
  DEVBOX_HEAVY_JOB_MEMORY_MAX=1G DEVBOX_HEAVY_JOB_WAIT_TIMEOUT_SEC=1 \
    next build --watch >"$tmp/watch.out" 2>/dev/null &
  watch_pid=$!
  wait "$watch_pid" || fail "a scoped watcher queued for a slot"
  scope_out=$(<"$tmp/watch.out")
  [[ "$(head -1 <<<"$scope_out")" == */devbox_heavy.slice/*.scope ]] \
    || fail "watcher ran outside the shared heavy-job slice: $scope_out"
  [[ "$scope_out" == *"MEMMAX=1073741824"* && "$scope_out" == *"GOMEMLIMIT=1GiB"* ]] \
    || fail "watcher scope carried no ceiling: $scope_out"
  [[ "$scope_out" == *"PID=$watch_pid"$'\n'* || "$scope_out" == *"PID=$watch_pid" ]] \
    || fail "a wrapper stayed between the caller and the watcher: $watch_pid vs $scope_out"

  # A watcher holds no slot, so the finite builds it starts must still queue for one.
  reset_counter
  DEVBOX_HEAVY_JOB_MEMORY_MAX=1G must_queue bun run build:nested --watch
  [[ $(cat "$tmp/maximum") == 1 ]] || fail "the watcher itself never started"
  release_slot

  # The holder record survives the scope: the slot stays with the recorded process.
  DEVBOX_HEAVY_JOB_MEMORY_MAX=1G DEVBOX_GATE_TEST_SLEEP=2 next build >/dev/null 2>&1 &
  scoped_holder=$!
  while flock -n "$tmp/runtime/agent-devbox/heavy-job.lock" true; do sleep 0.02; done
  DEVBOX_HEAVY_JOB_MEMORY_MAX=1G DEVBOX_HEAVY_JOB_WARN_AFTER_SEC=0 \
    next build >/dev/null 2>"$tmp/holder.err"
  grep -q "by pid $scoped_holder: next build" "$tmp/holder.err" \
    || fail "scoped holder was not reported: $(<"$tmp/holder.err")"
  wait "$scoped_holder"

  echo "heavy command gate: scope containment OK"
else
  echo "heavy command gate: SKIP scope containment (no reachable systemd user manager)"
fi

# Fail open: an unreachable user manager must still run the command, just unscoped.
# A runtime dir the gate can still take its lock in, but with no manager socket in it —
# pointing XDG_RUNTIME_DIR at an unwritable path would break the lock, not the bus.
mkdir -p "$tmp/nobus"
scope_out=$(
  XDG_RUNTIME_DIR="$tmp/nobus" DBUS_SESSION_BUS_ADDRESS= \
    DEVBOX_HEAVY_JOB_MEMORY_MAX=1G next build 2>/dev/null
) || fail "gate did not fail open without a reachable user manager"
[[ "$(printf '%s\n' "$scope_out" | head -1)" == "$ambient_cgroup" ]] \
  || fail "expected an unscoped run without a user manager, got $scope_out"

# The same failure with the variable ABSENT rather than pointing somewhere empty. This
# is the shape that bit us: measured 2026-09-05, the gate guessed /run/user/$(id -u),
# found the logged-in user's real manager socket there, attempted a scope, and
# systemd-run aborted with "$XDG_RUNTIME_DIR not defined" — so a build started from a
# stripped environment ran nowhere at all. A guess about the runtime dir must never
# become a scope attempt.
if [[ -w "/run/user/$(id -u)" ]]; then
  # Without the variable the gate locks in the real runtime directory, where a live job
  # may hold a slot. Offer more slots than the box uses so this never queues behind one.
  printf '%s 64\n' "$(id -un)" >"$tmp/spare-slots"
  export DEVBOX_HEAVY_GATE_SLOTS_FILE="$tmp/spare-slots"
  scope_out=$(
    env -u XDG_RUNTIME_DIR DBUS_SESSION_BUS_ADDRESS= \
      DEVBOX_HEAVY_JOB_MEMORY_MAX=1G next build 2>/dev/null
  ) || fail "gate did not fail open with XDG_RUNTIME_DIR unset"
  [[ "$(printf '%s\n' "$scope_out" | head -1)" == "$ambient_cgroup" ]] \
    || fail "expected an unscoped run with XDG_RUNTIME_DIR unset, got $scope_out"

  # And the caller's status still has to survive: an agent reads a build's exit code to
  # decide what to do next, so the gate may never substitute its own. Here `build` is
  # what makes the command heavy and `probe:fail` is what makes the fake tool exit 42.
  set +e
  env -u XDG_RUNTIME_DIR DEVBOX_HEAVY_JOB_MEMORY_MAX=1G next build probe:fail >/dev/null 2>&1
  unset_status=$?
  set -e
  [[ "$unset_status" == 42 ]] \
    || fail "child exit status was rewritten with XDG_RUNTIME_DIR unset: $unset_status"
  export DEVBOX_HEAVY_GATE_SLOTS_FILE="$tmp/no-slots"
else
  echo "heavy command gate: SKIP unset-runtime-dir case (no writable /run/user/$(id -u))"
fi

# `infinity` is the explicit opt-out: the caller asked for no ceiling, so no scope and
# no GOMEMLIMIT invented either.
scope_out=$(DEVBOX_HEAVY_JOB_MEMORY_MAX=infinity next build 2>/dev/null) \
  || fail "gate did not run with the ceiling opted out"
[[ "$(printf '%s\n' "$scope_out" | head -1)" == "$ambient_cgroup" ]] \
  || fail "opted-out job was scoped anyway: $scope_out"
[[ "$scope_out" == *"GOMEMLIMIT=unset"* ]] \
  || fail "gate invented a GOMEMLIMIT with the ceiling opted out: $scope_out"

echo "heavy command gate: PASS"
