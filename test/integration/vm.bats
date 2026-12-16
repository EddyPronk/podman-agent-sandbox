#!/usr/bin/env bats
# vm.bats — sandbox enter --vm end to end, with krun: every rule of enter --vm, the other commands on a VM
# sandbox, the lock, and the protection inside the VM.
#
#   LOG=LOG_DIR npx bats --gather-test-outputs-in LOG_DIR/tests test/integration/vm.bats
#
# Run on a host with krun (crun built with libkrun) on PATH and /dev/kvm, not in a sandbox. Uses
# $SANDBOX (default: this checkout's bin/sandbox.js) and its own $SANDBOX_DIR (default
# ~/sandboxes-vm-test, made and removed). Attaching needs a terminal, so each session runs in a
# pseudo-terminal (script) fed its input.
#   V1   first enter --vm of a never-started sandbox: container made and stopped, VM made; inside: the
#        guest kernel, your uid, /workspace; a file written there is yours; exit stops the VM
#   V2   a stopped VM is started; Ctrl-] detaches and the VM keeps running; the next enter --vm
#        attaches to the same shell
#   V3   a VM sandbox, running and stopped: plain enter attaches to or starts its VM; exec and enter
#        --container refuse, without starting the container
#   V4   stop kills the VM at once; stop again says nothing is running
#   V5   x and x-vm side by side: enter --vm x refuses the foreign x-vm; rm x leaves it alone; x's VM
#        isn't a sandbox x-vm (rm --force refuses)
#   V6   enter --vm refuses an existing container (running and stopped); --from-existing makes the VM
#        from it; after rm, enter --vm makes both afresh
#   V7   two enter --vm at once on a new sandbox: one waits for the other (the lock); one VM
#   V8   mitm-proxy refused by enter --vm and new --vm, nothing made
#   V9   a --workspace sandbox (a git repo, --hide of a file and a folder) in a VM: .git/hooks and
#        .git/config read-only, hidden paths empty, as the user and as guest root if the image has sudo;
#        .git can't be moved, and is writable; a repo added after the VM was made: enter --vm refuses
#   V14  --policy git-readonly in a VM: every .git read-only, and the folders above a nested repo
#        (bound onto themselves in the container the VM is made from) can't be moved; writing works
#   V10  an open-network sandbox in a VM: Claude Code runs
#   V11  nested-containers (custom seccomp profile on the VM's host process): the VM starts, or the
#        failure removes it (R5). It passes either way, and a `# NOTE` line says which; it fails only
#        if the failed VM is left behind, and is skipped if the container can't be made
#   V12  rm removes the VM and the container, the kept volume listed once
#   V13  new --vm: plain enter makes the VM; after rm it stays a VM sandbox (list --all says so,
#        exec refuses, plain enter makes the VM again); after rm, enter --container makes it a container
# The tests run in order and build on each other: V2-V4 and V12 use V1's sandbox. Each test may take
# up to BATS_TEST_TIMEOUT seconds (default 1200). Removes what it made at the end. The session logs
# are in LOG (default ./vm-test-logs).

load helpers

BATS_TEST_TIMEOUT=${BATS_TEST_TIMEOUT:-1200}

sb() { $SB "$@"; }

# vm NAME INPUT [OPTIONS]: sandbox enter --vm [OPTIONS] NAME in a pseudo-terminal, fed INPUT (printf %b).
vm() { local name=$1 input=$2; shift 2; printf "%b" "$input" | timeout 600 script -qefc "$SB enter --vm $* $name" /dev/null; }
# plain NAME INPUT [OPTIONS]: the same with sandbox enter [OPTIONS] NAME (no --vm).
plain() { local name=$1 input=$2; shift 2; printf "%b" "$input" | timeout 600 script -qefc "$SB enter $* $name" /dev/null; }
# vmd NAME INPUT: the same, then detach (Ctrl-], sandbox's detach key) once attached, as a person
# would: not with INPUT, since what is typed before podman attach puts the terminal in raw mode goes
# through the terminal's line discipline. The input stays open a little after, until the session ended.
vmd() {
    local name=$1 input=$2
    { printf '%b' "$input"
      until [ "$(state "$name-vm")" = running ]; do sleep 0.5; done
      sleep 5; printf '\x1d'; sleep 3
    } | timeout 120 script -qefc "$SB enter --vm $name" /dev/null
}
# state NAME: podman's state of container NAME, or "absent".
state() { podman container inspect --format '{{.State.Status}}' "$1" 2>/dev/null || echo absent; }

# After `run` of a session that printed K=$(uname -r): it ran in the VM (the guest kernel), or in a
# container (the host's).
assert_guest_kernel() { assert_output --regexp 'K=[0-9]'; refute_output --partial "K=$HOST_KERNEL"; }
assert_host_kernel() { assert_output --partial "K=$HOST_KERNEL"; }

NAMES=(v1 v6 v7 vp vp2 vw vg vc vcc vx vx-vm v13)

cleanup() {   # best effort: what isn't there can't be removed (bats runs this with errexit on)
    local n
    for n in "${NAMES[@]}"; do
        sb rm --force "$n" >/dev/null 2>&1 || true
        podman rm -f "$n" "$n-vm" >/dev/null 2>&1 || true
        podman volume rm "$n-home" >/dev/null 2>&1 || true
        # The images the Dev Containers CLI built for it (1-2 GB each for claude and nested-containers).
        podman images --format '{{.Repository}}' | grep -E "^localhost/vsc-$n-[0-9a-f]{64}$" \
            | xargs -r podman rmi >/dev/null 2>&1 || true
    done
    rm -rf "$SANDBOX_DIR" "$WS" "$WG"
}

setup_file() {
    [ ! -e /run/.containerenv ] || fail "run vm.bats on the host (it needs /dev/kvm), not in a container"
    { command -v krun >/dev/null && krun --version | grep -q LIBKRUN; } || fail "vm.bats needs krun with libkrun on PATH"
    { [ -r /dev/kvm ] && [ -w /dev/kvm ]; } || fail "vm.bats needs /dev/kvm"
    local repo; repo=$(cd "$BATS_TEST_DIRNAME/../.." && pwd -P)
    export SB=${SANDBOX:-node $repo/bin/sandbox.js}
    export SANDBOX_DIR=${SANDBOX_DIR:-$HOME/sandboxes-vm-test}
    export WS=$SANDBOX_DIR-project WG=$SANDBOX_DIR-gro-project
    export HOST_KERNEL; HOST_KERNEL=$(uname -r)
    log_dir "$PWD/vm-test-logs"
    cleanup
    mkdir -p "$SANDBOX_DIR"
}

teardown() {
    stop_timeout_countdown
}

teardown_file() {
    cleanup
}

@test "V1 first enter --vm: container made and stopped, VM made; guest kernel, your uid; exit stops it" {
    sb new v1 --template offline
    run vm v1 "echo K=\$(uname -r) U=\$(id -u) P=\$(pwd); echo from-vm > /workspace/m\nexit\n"
    assert_success
    assert_guest_kernel
    assert_output --partial "U=$(id -u) P=/workspace"
    assert_equal "$(stat -c %u "$SANDBOX_DIR/v1/m")" "$(id -u)"
    assert_equal "$(state v1)" exited
    assert_equal "$(podman container inspect --format '{{index .Config.Labels "podman-agent-sandbox.vm-of"}}' v1-vm)" v1
    assert_equal "$(state v1-vm)" exited
}

@test "V2 a stopped VM is started; Ctrl-] detaches; the next enter attaches to the same shell" {
    vmd v1 "export MARK=kept\necho PID=\$\$\n" >"$LOG/V2-first.log"
    assert_equal "$(state v1-vm)" running
    run vmd v1 "echo MARK=\$MARK PID=\$\$\n"
    assert_success
    assert_output --partial "MARK=kept"
}

@test "V3 a VM sandbox: plain enter attaches to or starts its VM; exec and enter --container refuse" {
    local s
    for s in running stopped; do
        if [ $s = running ]; then vmd v1 "" >"$LOG/V3-start.log"; else sb stop v1; fi
        run plain v1 "echo K=\$(uname -r)\nexit\n"
        assert_success
        assert_guest_kernel
        run sb exec v1 true
        assert_failure
        assert_output --regexp "exec can.t run commands in it"
        run sb enter --container v1 </dev/null
        assert_failure
        assert_output --partial "sandbox rm v1"
        assert_equal "$(state v1)" exited
    done
}

@test "V4 stop kills the VM at once; stop again says nothing is running" {
    vmd v1 "" >"$LOG/V4-attach.log"
    assert_equal "$(state v1-vm)" running
    local start took
    start=$(date +%s%N)
    sb stop v1
    took=$((($(date +%s%N) - start) / 1000000))
    ((took < 3000)) || fail "stop took $took ms"
    assert_equal "$(state v1-vm)" exited
    run sb stop v1
    assert_output --regexp "isn.t running: nothing to stop"
}

@test "V5 x and x-vm side by side: the foreign x-vm refused as a VM name, left alone by rm x" {
    sb new vx --template offline
    sb new vx-vm --template offline
    sb exec vx-vm true
    run vm vx "exit\n"
    assert_failure
    assert_output --partial "the name vx-vm is taken by another container"
    sb rm vx >/dev/null 2>&1 || true
    assert_equal "$(state vx-vm)" running
    sb rm vx-vm
    rm -rf "$SANDBOX_DIR/vx-vm"
    # Now x gets its VM, and that VM is no sandbox x-vm.
    vm vx "exit\n" >"$LOG/V5-vm.log" 2>&1
    assert_equal "$(state vx-vm)" exited
    run sb rm --force vx-vm
    assert_failure
    assert_output --partial "vx-vm is the VM of vx"
    assert_equal "$(state vx-vm)" exited
}

@test "V6 enter --vm refuses an existing container; --from-existing; after rm, afresh" {
    sb new v6 --template offline
    sb exec v6 true
    run vm v6 "exit\n"
    assert_failure
    assert_output --partial "runs as a normal container, not a VM"
    sb stop v6
    run vm v6 "exit\n"
    assert_failure
    assert_output --partial "already exists as a container, made"
    assert_equal "$(state v6-vm)" absent
    run vm v6 "echo K=\$(uname -r)\nexit\n" --from-existing
    assert_success
    assert_output --regexp 'K=[0-9]'
    assert_equal "$(state v6-vm)" exited
    sb rm v6
    vm v6 "exit\n" >"$LOG/V6-fresh.log" 2>&1
    assert_equal "$(state v6)" exited
    assert_equal "$(state v6-vm)" exited
}

@test "V7 two enter --vm at once: one waits for the other; one VM" {
    sb new v7 --template offline
    local a b
    (vmd v7 "echo A\n" >"$LOG/V7-a.log" 2>&1) & a=$!
    (vmd v7 "echo B\n" >"$LOG/V7-b.log" 2>&1) & b=$!
    # Only these two: a plain `wait` also waits for bats' own BATS_TEST_TIMEOUT countdown.
    wait "$a" "$b" || true   # as before: the checks below say whether they worked
    cat "$LOG/V7-a.log" "$LOG/V7-b.log"
    grep -q "waiting for another sandbox command on v7" "$LOG/V7-a.log" "$LOG/V7-b.log" \
        || fail "neither session waited for the other"
    assert_equal "$(podman ps -a --filter label=podman-agent-sandbox.vm-of=v7 --format '{{.ID}}' | wc -l)" 1
    sb stop v7
}

@test "V8 mitm-proxy refused by enter --vm and new --vm, nothing made" {
    sb new vp --template mitm-proxy
    run vm vp "exit\n"
    assert_failure
    assert_output --regexp "vp can.t run as a VM"
    assert_equal "$(state vp)" absent
    assert_equal "$(state vp-vm)" absent
    run sb new vp2 --template mitm-proxy --vm
    assert_failure
    assert_output --regexp "vp2 can.t run as a VM"
    assert [ ! -e "$SANDBOX_DIR/vp2" ]
    assert [ ! -e "$SANDBOX_DIR/.state/vp2.json" ]
}

# V9 and V14 type a probe into the VM's shell, and the terminal echoes it back into the output: the
# markers it prints are split in the probe (WR''ITABLE), so only what the shell printed matches.
@test "V9 a --workspace sandbox in a VM: .git read-only, hidden paths empty; a repo added later refused" {
    rm -rf "$WS"
    mkdir -p "$WS/secrets"
    git -C "$WS" init -q
    echo token >"$WS/.env"
    echo key >"$WS/secrets/key"
    sb new vw --template offline --workspace "$WS" --hide .env --hide secrets
    local probe="cd $WS; touch .git/hooks/x 2>/dev/null && echo HOOKS-WR''ITABLE; echo x >> .git/config 2>/dev/null && echo CONFIG-WR''ITABLE"
    probe="$probe; echo ENV=[\$(cat .env)] SECRETS=[\$(ls secrets)]"
    probe="$probe; mv .git .git.old 2>/dev/null && echo MOV''ED:.git; touch .git/probe && rm .git/probe && echo GIT-WRITE''-OK"
    probe="$probe; if command -v sudo >/dev/null; then sudo -n sh -c \"touch .git/hooks/y && echo ROOT-HOOKS-WR\"\"ITABLE; cat .env\" 2>&1 | sed s/^/root:/; else echo NO-''SUDO; fi"
    run vm vw "$probe\nexit\n"
    assert_success
    refute_output --regexp 'WRITABLE|MOVED'
    assert_output --partial GIT-WRITE-OK
    assert [ -d "$WS/.git" ]
    assert [ ! -e "$WS/.git.old" ]
    assert_output --partial "ENV=[] SECRETS=[]"
    assert_equal "$(cat "$WS/.env")" token
    assert [ ! -e "$WS/.git/hooks/x" ]
    if [[ $output == *NO-SUDO* ]]; then echo "# note: no sudo in the image; guest root not tried" >&3; fi
    mkdir -p "$WS/sub"
    git -C "$WS/sub" init -q
    run vm vw "exit\n"
    assert_failure
    assert_output --partial "protected inside vw, and git on the host"
}

@test "V14 --policy git-readonly in a VM: every .git read-only, the folders above a nested repo can't be moved" {
    rm -rf "$WG"
    mkdir -p "$WG/libs/nested"
    git -C "$WG" init -q
    git -C "$WG/libs/nested" init -q
    sb new vg --template offline --workspace "$WG" --policy git-readonly
    local probe="cd $WG; for p in .git/x libs/nested/.git/x; do touch \$p 2>/dev/null && echo WR''ITABLE:\$p; done"
    probe="$probe; for p in libs libs/nested .git; do mv \$p \$p.old 2>/dev/null && echo MOV''ED:\$p; done"
    probe="$probe; echo x > libs/nested/f && rm libs/nested/f && echo WRITE''-OK"
    run vm vg "$probe\nexit\n"
    assert_success
    refute_output --regexp 'WRITABLE|MOVED'
    assert_output --partial WRITE-OK
    assert [ -d "$WG/libs/nested/.git" ]
    assert [ ! -e "$WG/libs.old" ]
    assert [ ! -e "$WG/.git/x" ]
    assert [ ! -e "$WG/libs/nested/.git/x" ]
}

@test "V10 an open-network sandbox in a VM: Claude Code runs" {
    sb new vc --template open-network
    run vm vc "echo K=\$(uname -r); claude --version\nexit\n"
    assert_success
    assert_guest_kernel
    grep -qi "claude code" <<<"$output" || fail "no Claude Code version"
}

# V11 reports what happens rather than passing or failing on it: the docs claim neither yet.
@test "V11 nested-containers: the VM starts, or its failure removes it (NOTE says which)" {
    sb new vcc --template nested-containers >"$LOG/V11.log" 2>&1 \
        || skip "its container could not be made (see $LOG/V11.log)"
    run vm vcc "echo K=\$(uname -r)\nexit\n"
    echo "$output" >>"$LOG/V11.log"
    if ((status == 0)); then
        echo "# NOTE: the VM starts with the custom seccomp profile ($(grep -o 'K=[0-9][^ ]*' <<<"$output" | head -1 | tr -d '\r'))" >&3
    elif [ "$(state vcc)" = absent ]; then
        skip "its container could not be made (see $LOG/V11.log)"
    elif [ "$(state vcc-vm)" = absent ]; then
        echo "# NOTE: the VM fails; it was removed (R5): $(grep -m1 'sandbox:' <<<"$output" | tr -d '\r')" >&3
    else
        fail "the VM failed and was left behind ($(state vcc-vm))"
    fi
}

@test "V12 rm removes the VM and the container, the kept volume listed once" {
    run sb rm v1
    assert_success
    assert_output --regexp "removed v1.s VM"
    assert_line "removed v1"
    assert_equal "$(grep -c "kept volume v1-home" <<<"$output")" 1
    assert_equal "$(state v1)" absent
    assert_equal "$(state v1-vm)" absent
}

@test "V13 new --vm: plain enter makes the VM; a VM sandbox after rm; --container makes it a container" {
    sb new v13 --template offline --vm
    run plain v13 "echo K=\$(uname -r)\nexit\n"
    assert_success
    assert_guest_kernel
    assert_equal "$(state v13-vm)" exited
    run sb rm v13
    assert_success
    assert_output --partial "v13 stays a VM sandbox"
    run sb list --all
    assert_line --regexp '^v13 +VM '
    run sb exec v13 true
    assert_failure
    assert_output --partial "v13 is a VM sandbox"
    plain v13 "exit\n" >"$LOG/V13-again.log"
    assert_equal "$(state v13-vm)" exited
    sb rm v13 >/dev/null
    run plain v13 "echo K=\$(uname -r)\nexit\n" --container
    assert_success
    assert_host_kernel
    assert_equal "$(state v13)" running
    assert_equal "$(state v13-vm)" absent
    sb exec v13 true
    assert [ ! -e "$SANDBOX_DIR/.state/v13.json" ]
}
