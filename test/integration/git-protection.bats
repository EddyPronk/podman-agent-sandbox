#!/usr/bin/env bats
# git-protection.bats — sandbox new --workspace's git protection, end to end, with --policy
# git-readonly --agent-policy and without it (the default), in a sandbox that runs containers of its
# own (nested-containers).
#
#   LOG=LOG_DIR bats --gather-test-outputs-in LOG_DIR/tests test/integration/git-protection.bats
#
# Run INSIDE that sandbox (nested.bats copies it in, with bats, and runs it there), with `sandbox` on
# PATH (SB=... for another command, e.g. SB="node ~/podman-agent-sandbox/bin/sandbox.js"). Makes the
# sandbox `gro` (git-readonly) and `gdf` (the default) in $SANDBOX_DIR (default ~/sandboxes), each
# around a new project in the home folder with a repo at its top and one in libs/nested, then checks:
#   T30  new: the config lists the policy; every .git read-only, the folders above the nested one
#        (libs, libs/nested) bound onto themselves; the agent's managed policy at /etc/claude-code
#   T31  inside: git status and log work, commit and branch are refused; mv .git, mv libs/nested and
#        mv libs are refused (a mount point can't be renamed), writing in libs/nested works
#   T32  this side replaces libs/nested/.git while it runs: inside it's writable, inspect warns,
#        exec refuses it as lost; put back and restarted, exec works
#   T33  a repo made later (added/.git): exec refuses it, and says why each path is listed
#   T35  new without a policy: each .git's hooks and config read-only, each .git and the folders above
#        the nested one bound onto themselves (read-write)
#   T36  inside: git commits and branches; mv .git (both), mv libs/nested and mv libs are refused; a
#        hook or git config can't be written
#   T37  the agent leaves a rebase in progress with an exec line: exec and inspect warn about it,
#        with the line; gone, they don't
# The tests run in order and build on each other: T31-T33 need T30's sandbox, T36 and T37 T35's.
# Removes what it made at the end. The enter logs are in LOG (default ~/git-protection-logs).

load helpers

# The sandbox command under test: $SB, split into words (it may be `node .../sandbox.js`).
# shellcheck disable=SC2086
sb() { $SB "$@"; }

clean() {   # best effort: what isn't there can't be removed (bats runs this with errexit on)
    local n
    for n in "$N" "$N2"; do
        sb rm "$n" >/dev/null 2>&1 || true
        podman volume rm "$n-home" >/dev/null 2>&1 || true
        rm -rf "${D:?}/$n"
    done
    rm -rf "$WS" "$WS2" "$POLICY"
}

# REPO: git init, with one empty commit.
init_repo() { git -C "$1" init -q && git -C "$1" -c user.name=t -c user.email=t@t commit -q --allow-empty -m init; }

# A test that goes on past a failed check, to put things back, adds to the array errs, then ends
# with check_errs.
check_errs() { ((${#errs[@]} == 0)) || fail "$(printf '%s\n' "${errs[@]}")"; }

setup_file() {
    export SB=${SB:-sandbox} D=${SANDBOX_DIR:-$HOME/sandboxes}
    export N=gro WS=$HOME/git-readonly-project POLICY=$HOME/git-readonly-policy
    export N2=gdf WS2=$HOME/git-default-project
    log_dir "$HOME/git-protection-logs"
    clean
    mkdir -p "$WS/libs/nested" "$WS2/libs/nested" "$POLICY"
    init_repo "$WS"
    git -C "$WS/libs/nested" init -q
    init_repo "$WS2"
    init_repo "$WS2/libs/nested"
    echo "A policy for the test." > "$POLICY/CLAUDE.md"
    echo '{"permissions": {"deny": ["Bash(git push:*)"]}}' > "$POLICY/managed-settings.json"
}

teardown_file() {
    clean
}

@test "T30 new --policy git-readonly --agent-policy: every .git read-only, the folders above bound onto themselves" {
    run sb new "$N" --template open-network --workspace "$WS" --policy git-readonly --agent-policy "$POLICY"
    assert_success
    assert_output --partial "2 git repos' .git (policy git-readonly)"
    local c=$D/$N/.devcontainer/devcontainer.json m
    jq -e '.customizations["podman-agent-sandbox"].policies == ["git-readonly"]' "$c"
    for m in "$WS/.git,target=$WS/.git,readonly" "$WS/libs/nested/.git,target=$WS/libs/nested/.git,readonly" \
        "$WS/libs,target=$WS/libs\"" "$WS/libs/nested,target=$WS/libs/nested\""; do
        grep -qF "source=$m" "$c" || fail "no mount source=$m"
    done
    enter_quietly "$N"
    sb exec "$N" bash -c 'test -f /etc/claude-code/CLAUDE.md && test -f /etc/claude-code/managed-settings.json'
}

@test "T31 inside: git only reads; .git and the folders above it can't be moved; writing works" {
    sb exec "$N" bash -c '
        set -e; cd "$1"
        git status --short; git log --oneline
        git -c user.name=t -c user.email=t@t commit -q --allow-empty -m x && { echo "git commit worked"; exit 1; }
        git branch b2 && { echo "git branch worked"; exit 1; }
        touch .git/x && { echo ".git is writable"; exit 1; }
        touch libs/nested/.git/x && { echo "libs/nested/.git is writable"; exit 1; }
        (echo /tmp > .git/commondir) && { echo ".git/commondir is writable"; exit 1; }
        for p in .git libs/nested libs; do
            out=$(mv "$p" "$p.old" 2>&1) && { echo "mv $p worked"; exit 1; }
            echo "$out"; echo "$out" | grep -q busy
        done
        echo x > libs/nested/f && rm libs/nested/f
        test -d libs/nested/.git && ! test -e libs.old && ! test -e libs/nested.old' _ "$WS"
}

@test "T32 this side replaces libs/nested/.git while it runs: inspect warns, exec refuses it as lost; put back, it runs" {
    local g=$WS/libs/nested/.git out errs=()
    mv "$g" "$g.this-side"
    cp -a "$g.this-side" "$g"
    podman exec "$N" bash -c "touch $g/probe && rm $g/probe" || errs+=("the new .git is not writable inside: nothing lost?")
    out=$(sb inspect "$N") || true
    grep -F "mount at $g, but it isn't there inside" <<<"$out" || errs+=("inspect gives no warning")
    if out=$(sb exec "$N" true 2>&1); then errs+=("exec ran"); fi
    echo "$out"
    grep -qF "$g (writable)" <<<"$out" && grep -q "Lost while $N ran" <<<"$out" \
        && ! grep -q "Make the sandbox again" <<<"$out" || errs+=("exec doesn't refuse it as lost")
    # Put back, whatever happened.
    rm -rf "$g"
    mv "$g.this-side" "$g"
    podman restart "$N" >/dev/null
    sb exec "$N" true
    check_errs
}

@test "T33 a repo made later is refused, with why each path is listed" {
    git -C "$WS" init -q added
    run sb exec "$N" true
    assert_failure
    assert_output --partial "$WS/added/.git (writable)"
    assert_output --partial "$WS/added (could be moved away with the .git in it)"
    assert_output --partial "Make the sandbox again"
}

@test "T35 new without a policy: hooks and config read-only, each .git and the folders above bound onto themselves" {
    sb new "$N2" --template open-network --workspace "$WS2"
    local c=$D/$N2/.devcontainer/devcontainer.json r m
    jq -e '(.customizations["podman-agent-sandbox"].policies // []) == []' "$c"
    for r in "$WS2" "$WS2/libs/nested"; do
        for m in "$r/.git/hooks,target=$r/.git/hooks,readonly" "$r/.git/config,target=$r/.git/config,readonly" "$r/.git,target=$r/.git\""; do
            grep -qF "source=$m" "$c" || fail "no mount source=$m"
        done
    done
    for m in "$WS2/libs,target=$WS2/libs\"" "$WS2/libs/nested,target=$WS2/libs/nested\""; do
        grep -qF "source=$m" "$c" || fail "no mount source=$m"
    done
    enter_quietly "$N2"
}

@test "T36 inside: git commits and branches; .git and the folders above it can't be moved; hooks and config can't be written" {
    sb exec "$N2" bash -c '
        set -e; cd "$1"; G="git -c user.name=t -c user.email=t@t"
        echo a > a && git add a && $G commit -q -m a && git branch b1 && git switch -q -c b2 && git checkout -q -
        (cd libs/nested && echo n > n && git add n && $G commit -q -m n)
        for p in .git libs/nested/.git libs/nested libs; do
            out=$(mv "$p" "$p.old" 2>&1) && { echo "mv $p worked"; exit 1; }
            echo "$out"; echo "$out" | grep -q busy
        done
        (echo x > .git/hooks/pre-commit) 2>/dev/null && { echo "a hook was written"; exit 1; }
        git config core.fsmonitor x 2>/dev/null && { echo "git config was written"; exit 1; }
        test -d .git && test -d libs/nested/.git && ! test -e libs.old && ! test -e .git.old' _ "$WS2"
    run git -C "$WS2" log --oneline
    assert_equal "${#lines[@]}" 2   # init, and a
}

@test "T37 a rebase left in progress with an exec line: exec and inspect warn, with the line" {
    local out errs=()
    sb exec "$N2" bash -c 'mkdir "$1/.git/rebase-merge" && printf "pick 0000000 a\nexec touch /tmp/pwned\n" > "$1/.git/rebase-merge/git-rebase-todo"' _ "$WS2"
    out=$(sb exec "$N2" true 2>&1) || errs+=("exec refused (it should only warn)")
    echo "$out"
    grep -qF "$WS2 has a rebase in progress" <<<"$out" && grep -qF "    exec touch /tmp/pwned" <<<"$out" \
        || errs+=("exec doesn't warn, with the line")
    sb inspect "$N2" | grep -F "has a rebase in progress" || errs+=("inspect gives no warning")
    # Gone: no more warnings.
    rm -r "$WS2/.git/rebase-merge"
    out=$(sb exec "$N2" true 2>&1) || errs+=("exec failed once the rebase was gone")
    if grep -q "rebase in progress" <<<"$out"; then errs+=("exec still warns once it's gone"); fi
    check_errs
}
