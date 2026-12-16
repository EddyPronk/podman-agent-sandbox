#!/usr/bin/env bats
# nested.bats — a sandbox that runs podman and sandboxes of its own, end to end, with a given build of
# this package on both levels.
#
#   mkdir -p LOG_DIR
#   TARBALL=FILE LOG=LOG_DIR npx bats --gather-test-outputs-in LOG_DIR/tests test/integration/nested.bats
#
# TARBALL is an `npm pack` of this repo, installed globally on the host beforehand (sandbox on PATH);
# run `npm ci` first (bats is copied inside from node_modules). Creates the sandbox `nested`
# (NESTED=NAME for another name) from the bundled template nested-containers in $SANDBOX_DIR
# (default ~/sandboxes), installs TARBALL inside it over the release the template installs, then
# checks:
#   T1-T6   podman inside: info, run, network, exec, build
#   T7      node, npm, python3 (Debian's 3.13) and uv in nested-containers
#   T8-T12  the sandbox command inside: a nested `open-network` sandbox made, entered, its home and USER
#   T34     /tmp is 1777 in both (a tmpfs, from the templates: buildah#6503 can leave it 755)
#   T13-T16 a mitm-proxy and a proxy-client sandbox inside: the client's only way out is the
#           proxy (proxy-network.bats, run inside with bats)
#   T22     also in proxy-network.bats: the proxy's approve through sandbox exec
#   T17-T18 those three are hardened (no capabilities, no new privileges) and still work
#   T19     sandbox inspect on the nested claude, recognised as a sandbox by its label
#   T20     sandbox rm refuses a container that isn't a sandbox, unless --force
#   T29     ... also when its config folder is in SANDBOX_DIR: only the label counts
#   T23     the nested claude's own config (/workspace/.devcontainer) is read-only inside
#   T24-T27 sandboxes from their project's own config (inplace.bats, run inside with bats): --inplace, an
#           agent's git commit of the config refused until trust, trust, export
#   T30-T33 --workspace --policy git-readonly --agent-policy (git-protection.bats, run inside with bats): every
#           .git read-only and the folders above it bound onto themselves, git only reads, nothing
#           can be moved; a .git replaced from outside while it runs, and a repo made later, refused
#   T35-T37 --workspace without a policy (git-protection.bats): hooks and config read-only, each .git
#           and the folders above bound onto themselves, git commits but nothing can be moved; a
#           rebase left in progress with an exec line is warned about
#   T38     sandbox enter --root right after new: the root-shell policy added (runArgs as
#           written), root (in /root, with what apt needs) installs a package, inspect shows the
#           policy and 5 capabilities, the user has none and a setuid id gives it nothing; refused
#           for a container made without the policy
#   T21     an open-network sandbox on Ubuntu 26.04 (--image): its ubuntu user (UID 1000) renamed
#           to yours, so keep-id works; removed again afterwards, with unused images, to save disk
#   T28     an offline sandbox around a project, on a Python image: sandbox exec runs make in the
#           project folder; only loopback, no name lookup, no connection, hardened; removed again.
#           Interfaces from /proc/net/dev: nested, /sys/class/net shows the outer sandbox's
# A suite run inside is one test here, its own tests' results printed under it (as `# PASS` and
# `# FAIL` lines). The tests run in order and build on each other: most use T9's claude, T17 the
# proxy and client from proxy-network.bats. If `nested` can't be set up, setup_file fails, printing
# the state of both levels (containers, their logs, disk); it's in LOG_DIR/diagnostics.log too.
# Logs of the setup and of each suite inside are in LOG_DIR (default ./nested-logs).
# Needs rootless podman and /dev/net/tun on the host. Takes a while: it builds twelve images (the
# six for T24-T27, T30-T33, T35-T37 and T38 mostly from the claude image's cached layers).

load helpers

# A test that hangs (T38's apt-get stalled for the job's whole hour on ubuntu-24.04) fails after
# this many seconds, with its output kept; the inner suites run as one test each, so it covers them too.
BATS_TEST_TIMEOUT=${BATS_TEST_TIMEOUT:-900}

# nested COMMAND [ARG ...]: run COMMAND inside, as this user, in a login shell like `sandbox enter`
# (its PATH has the sandbox installed under test). The arguments are passed as they are.
nested() { podman exec -u "$U" "$N" bash -lc '"$@"' bash "$@"; }

# nested_script [ARG ...] <<'EOF' ... EOF: run the script on stdin inside, like nested; ARGs are its
# $1 .... The script is passed as an argument, so what it runs doesn't read the rest of it as input.
nested_script() { local script; script=$(cat); podman exec -u "$U" "$N" bash -lc "$script" nested_script "$@"; }

# nested_rm NAME ...: remove these nested sandboxes, their home volumes and their config folders,
# as far as they are there.
nested_rm() {
    nested_script "$@" <<'EOF'
for n; do
    sandbox rm "$n" >/dev/null 2>&1; podman volume rm -f "$n-home" >/dev/null 2>&1
    rm -rf "${SANDBOX_DIR:-$HOME/sandboxes}/$n"
done
EOF
}

# The state of both levels, for a failure.
diagnose() {
    echo "--- host: podman ps -a"
    podman ps -a
    echo "--- host: podman logs $N (last 50 lines)"
    podman logs "$N" 2>&1 | tail -n 50
    echo "--- inside $N: podman ps -a, sandbox list, the nested claude's logs, enter log, disk"
    nested_script <<'EOF' 2>&1
podman ps -a; sandbox list; podman logs claude 2>&1 | tail -n 50; cat /tmp/enter.log; df -h / ~
EOF
    echo "--- host: df -h"
    df -h /
}

setup_failed() {   # MESSAGE LOGFILE: setting up failed; prints the end of LOGFILE and the diagnostics
    echo "$1 (log: $2)"
    tail -n 40 "$2" | sed 's/^/      | /'
    (set +e; diagnose) >"$LOG/diagnostics.log" 2>&1   # all of it, whatever fails
    cat "$LOG/diagnostics.log"
    fail "$1"
}

# Set up: the sandbox (`sandbox new` writes its seccomp profile), and the package inside.
setup_file() {
    [ -n "${TARBALL:-}" ] || fail "TARBALL=FILE: an npm pack of this repo"
    TARBALL=$(cd "$(dirname "$TARBALL")" && pwd -P)/$(basename "$TARBALL")
    log_dir "$PWD/nested-logs"
    export TARBALL SANDBOX_DIR=${SANDBOX_DIR:-$HOME/sandboxes} N=${NESTED:-nested} U
    U=$(id -u)
    local here=$BATS_TEST_DIRNAME libs=$BATS_TEST_DIRNAME/../../node_modules
    VERSION=$(node -p "require('$here/../../package.json').version")
    export VERSION
    command -v sandbox >/dev/null || fail "no sandbox on PATH; npm install -g $TARBALL first"
    # bats and its libraries (devDependencies), copied inside for the suites run there.
    [[ -x $libs/bats/bin/bats && -d $libs/bats-support && -d $libs/bats-assert ]] || fail "no bats in $libs; npm ci first"

    if [[ ! -d $SANDBOX_DIR/$N ]]; then
        mkdir -p "$SANDBOX_DIR"
        sandbox new "$N" --template nested-containers >"$LOG/new.log" 2>&1 || setup_failed "sandbox new failed" "$LOG/new.log"
    fi
    # enter with no input: builds and starts the container, the shell exits at once, the container
    # stays. Its postCreateCommand installs the released sandbox of this version (if there is one).
    sandbox enter "$N" </dev/null >"$LOG/up.log" 2>&1 || setup_failed "sandbox enter $N failed" "$LOG/up.log"
    # The build under test, where install.sh puts it (npm's prefix, or ~/.local if that isn't
    # writable, for this install only), so it replaces the release instead of sitting next to it.
    { podman cp "$TARBALL" "$N:/tmp/podman-agent-sandbox.tgz" \
        && podman exec -u "$U" "$N" bash -c 'rm -rf /tmp/integration /tmp/bats-lib; mkdir /tmp/integration /tmp/bats-lib' \
        && podman cp "$here/helpers.bash" "$N:/tmp/integration/helpers.bash" \
        && podman cp "$here/proxy-network.bats" "$N:/tmp/integration/proxy-network.bats" \
        && podman cp "$here/inplace.bats" "$N:/tmp/integration/inplace.bats" \
        && podman cp "$here/git-protection.bats" "$N:/tmp/integration/git-protection.bats" \
        && podman cp "$libs/bats" "$N:/tmp/bats-lib/" \
        && podman cp "$libs/bats-support" "$N:/tmp/bats-lib/" \
        && podman cp "$libs/bats-assert" "$N:/tmp/bats-lib/" \
        && nested_script <<'EOF'
prefix=$(npm config get prefix); if [ ! -w "$prefix/lib/node_modules" ]; then prefix=~/.local; fi
npm install -g --prefix "$prefix" --no-fund --no-audit /tmp/podman-agent-sandbox.tgz
EOF
    } >"$LOG/install.log" 2>&1 || setup_failed "installing $TARBALL inside $N failed" "$LOG/install.log"

    # Where things are inside: its user, home and SANDBOX_DIR.
    NU=$(nested id -un) NHOME=$(nested printenv HOME) NSD=$(nested bash -c 'echo "${SANDBOX_DIR:-$HOME/sandboxes}"')
    export NU NHOME NSD
}

# A test that makes something big removes it here, so that a failure doesn't leave it for the
# tests after it (disk is short on a runner).
teardown() {
    stop_timeout_countdown
    case $BATS_TEST_DESCRIPTION in
        T29*) nested podman rm -f t29 >/dev/null 2>&1; nested rm -rf "$NSD/t29" ;;
        T38*) nested_rm rt rt2 ;;
        T21*) nested_rm u26; nested podman image prune -af >/dev/null 2>&1 ;;
        T28*) nested_rm t28; nested rm -rf "$NHOME/t28"; nested podman image prune -af >/dev/null 2>&1 ;;
    esac
    return 0
}

# bats_inside SUITE: run SUITE.bats inside with bats. Its tests' results are printed under this
# test's line, as `# PASS` and `# FAIL` lines, a failure's details under it; the whole run is in
# LOG_DIR/SUITE.log, and each test's output in ~/SUITE-logs/tests inside. Fails if any of them did,
# or if the suite didn't run.
bats_inside() {
    local suite=$1 out=$LOG/$1.log s=0 nf
    podman exec -u "$U" "$N" bash -lc "rm -rf ~/$suite-logs/tests; mkdir -p ~/$suite-logs   # bats makes tests/, not its parent
        BATS_LIB_PATH=/tmp/bats-lib LOG=~/$suite-logs /tmp/bats-lib/bats/bin/bats --tap \\
            --gather-test-outputs-in ~/$suite-logs/tests /tmp/integration/$suite.bats" >"$out" 2>&1 || s=$?
    # (t: a line is turned once; `# PASS` must not be taken for a detail line.)
    sed -nE 's/^ok [0-9]+ /# PASS  /p; t; s/^not ok [0-9]+ /# FAIL  /p; t; s/^# /#       | /p' "$out" >&3
    nf=$(grep -c '^not ok ' "$out" || true)
    if ! grep -q '^1\.\.' "$out" || ((s != 0 && nf == 0)); then
        tail -n 30 "$out"
        fail "$suite.bats did not run (exit $s)" || return
    fi
    ((nf == 0)) || fail "$nf of $suite.bats's tests failed (log: $out)" || return
}

# CONTAINER: its bounding set and no-new-privileges, as one line to compare with HARDENED.
hardened_status() { nested podman exec "$1" grep -E '^(CapBnd|NoNewPrivs):' /proc/self/status | tr -s '\t\n' '  '; }
HARDENED="CapBnd: 0000000000000000 NoNewPrivs: 1 "

@test "T1 podman is installed" {
    nested podman --version
}

@test "T2 podman info works (rootless setup)" {
    run nested podman info --format '{{.Host.Security.Rootless}} {{.Store.GraphDriverName}}'
    assert_success
    assert_output --regexp '^true '
}

@test "T3 run a container" {
    run nested podman run --rm docker.io/library/alpine:latest echo hello-from-inner
    assert_success
    assert_line hello-from-inner
}

@test "T4 the inner container has network" {
    nested podman run --rm docker.io/library/alpine:latest wget -q -O /dev/null http://example.com
}

@test "T5 exec into a running container" {
    nested_script <<'EOF'
podman rm -f t5 >/dev/null 2>&1
podman run -d --name t5 docker.io/library/alpine:latest sleep 60 >/dev/null && podman exec t5 echo exec-ok; s=$?
podman rm -f t5 >/dev/null; exit $s
EOF
}

@test "T6 build an image" {
    nested_script <<'EOF'
d=$(mktemp -d) && printf 'FROM docker.io/library/alpine:latest\nRUN echo built > /built\n' > "$d/Containerfile" \
    && podman build -q -t t6 "$d" && podman run --rm t6 cat /built; s=$?
rm -r "$d"; podman rmi -f t6 >/dev/null 2>&1; exit $s
EOF
}

@test "T7 node, npm, python3 and uv are installed" {
    nested_script <<'EOF'
set -e
node --version; npm --version; python3 --version; uv --version
readlink -f "$(command -v python3)" | grep -qx /usr/bin/python3.13
EOF
}

@test "T8 sandbox is this build" {
    nested_script "$VERSION" <<'EOF'
set -e
sandbox --version | grep "^sandbox $1 "
pkg=$(dirname "$(readlink -f "$(command -v sandbox)")")/..
t=$(mktemp -d); tar -xzf /tmp/podman-agent-sandbox.tgz -C "$t"
diff -r "$t/package/dist" "$pkg/dist"; diff -r "$t/package/templates" "$pkg/templates"
echo "same code as the tarball ($(readlink -f "$pkg"))"
EOF
}

@test "T9 sandbox new + enter a claude" {
    nested_script <<'EOF'
set -e
[ -d "${SANDBOX_DIR:-$HOME/sandboxes}/claude" ] || sandbox new claude --template open-network
sandbox enter claude </dev/null >/tmp/enter.log 2>&1 || { tail -n 40 /tmp/enter.log; exit 1; }
podman ps --format '{{.Names}} {{.State}}' | grep '^claude running'
EOF
}

@test "T10 claude runs in the nested claude" {
    nested podman exec claude bash -lc 'claude --version'
}

@test "T34 /tmp is world-writable and sticky (1777) in nested and in the nested claude" {
    local a b
    a=$(nested stat -c %a /tmp)
    b=$(nested podman exec claude stat -c %a /tmp)
    [ "$a" = 1777 ] && [ "$b" = 1777 ] || fail "nested: $a, claude: $b"
}

@test "T11 nested claude's home is its volume" {
    run nested podman container inspect claude --format '{{range .Mounts}}{{if eq .Name "claude-home"}}{{.Destination}}{{end}}{{end}}'
    assert_success
    assert_output "/home/$NU"
}

@test "T12 USER, LOGNAME in a sandbox enter shell" {
    run nested_script <<'EOF'
echo 'echo "[$USER][$LOGNAME]"' | sandbox enter claude 2>/dev/null | tail -n 1
EOF
    assert_output "[$NU][$NU]"
}

# The proxy and client that proxy-network.bats makes stay for T17.
@test "T13-T16, T22 proxy-network.bats, inside" {
    bats_inside proxy-network
}

# The hardened templates (claude, mitm-proxy, proxy-client), on the containers made above.
@test "T17 claude, proxy, work: no capabilities, no new privileges" {
    local c s bad=
    for c in claude proxy work; do
        s=$(hardened_status "$c")
        echo "$c: [$s]"
        [ "$s" = "$HARDENED" ] || bad+="$c "
    done
    [ -z "$bad" ] || fail "not hardened: $bad"
}

@test "T18 everyday work in the hardened claude" {
    nested podman exec claude bash -lc 'set -e
        touch ~/.p /workspace/.p; rm ~/.p /workspace/.p; test -f ~/.bashrc
        d=$(mktemp -d); cd "$d"; git init -q; git -c user.name=t -c user.email=t@t commit -q --allow-empty -m x
        npm install --silent --no-audit --no-fund is-number >/dev/null; echo everyday-ok'
}

@test "T19 sandbox inspect: the podman run command, and no warnings for the claude" {
    run nested sandbox inspect claude
    assert_success
    assert_line --regexp '^# claude is a sandbox \(label podman-agent-sandbox='
    assert_line --regexp '^podman run'
    assert_line --regexp '^capabilities +none'
    refute_line --regexp '^warning:'
}

@test "T20 sandbox rm refuses a container that isn't a sandbox; --force removes it" {
    nested podman rm -f t20 >/dev/null 2>&1 || true
    nested podman create --name t20 docker.io/library/alpine:latest true >/dev/null
    run nested sandbox rm t20
    assert_failure
    nested podman container exists t20 || fail "t20 was removed without --force"
    nested sandbox rm --force t20
    refute nested podman container exists t20
}

@test "T29 sandbox rm refuses an unlabelled container whose config is in SANDBOX_DIR (as VS Code's hopeful_hugle)" {
    nested_script "$NSD/t29" <<'EOF'
mkdir -p "$1/.devcontainer" && echo '{}' > "$1/.devcontainer/devcontainer.json"
podman rm -f t29 >/dev/null 2>&1
podman create --name t29 --label "devcontainer.local_folder=$1" docker.io/library/alpine:latest true >/dev/null
EOF
    run nested sandbox rm t29
    assert_failure
    assert_output --partial "made before 0.6.0"
    nested podman container exists t29 || fail "t29 was removed without --force"
    nested sandbox rm --force t29
    refute nested podman container exists t29
}

@test "T23 the nested claude's own config is read-only inside, its workspace writable" {
    run nested podman exec claude touch /workspace/.devcontainer/t23
    assert_failure   # read-only
    nested podman exec claude sh -c 'touch /workspace/t23 && rm /workspace/t23'
}

@test "T24-T27 inplace.bats, inside" {
    bats_inside inplace
}

@test "T30-T33, T35-T37 git-protection.bats, inside" {
    bats_inside git-protection
}

@test "T38 enter --root after new: adds root-shell, root installs a package, the user stays without capabilities; refused for a container made without it" {
    nested_rm rt rt2
    nested sandbox new rt --template open-network >/dev/null
    run nested_script <<'EOF'
printf 'id -u\npwd\napt-get update -qq >/dev/null 2>&1 && apt-get install -y -qq --no-install-recommends jq >/dev/null 2>&1 && echo JQ-INSTALLED\ncp /usr/bin/id /usr/local/bin/suid-id && chmod 4755 /usr/local/bin/suid-id\n' \
    | sandbox enter --root rt 2>/tmp/enter-rt.log; s=$?
grep root-shell /tmp/enter-rt.log; [ $s -eq 0 ] || tail -n 40 /tmp/enter-rt.log; exit $s
EOF
    assert_success
    assert_line 0       # id -u
    assert_line /root   # pwd
    assert_line JQ-INSTALLED
    nested grep -q -- '"--cap-drop=all"' "$NSD/rt/.devcontainer/devcontainer.json"   # runArgs as written

    run nested sandbox inspect rt
    assert_line --regexp '^policies +root-shell'
    assert_line --regexp '^capabilities +5 in the bounding set'
    refute_line --regexp '^warning: .*capabilities'
    nested sandbox exec rt sh -c 'jq --version && grep -q "^CapEff:[[:space:]]*0000000000000000" /proc/self/status \
        && [ "$(id -u)" != 0 ] && [ "$(/usr/local/bin/suid-id -u)" != 0 ]'

    nested sandbox new rt2 --template open-network >/dev/null
    nested sandbox exec rt2 true >/dev/null 2>&1
    run nested_script <<'EOF'
echo id | sandbox enter --root rt2 2>&1
EOF
    assert_output --partial "made without the root-shell policy"
    run nested grep -q root-shell "$NSD/rt2/.devcontainer/devcontainer.json"
    assert_failure 1
}

@test "T21 open-network on Ubuntu 26.04 (--image): your user and home, claude, hardened" {
    nested test -d "$NSD/u26" || nested sandbox new u26 --template open-network --image docker.io/library/ubuntu:26.04
    nested_script <<'EOF'
sandbox enter u26 </dev/null >/tmp/enter-u26.log 2>&1 || { tail -n 40 /tmp/enter-u26.log; exit 1; }
EOF
    nested podman exec -e "U=$NU" -e "HARDENED=$HARDENED" u26 bash -lc 'set -e
        grep VERSION_ID /etc/os-release | grep -q 26.04
        echo "$(id -un) $HOME"; [ "$(id -un)" = "$U" ]; [ "$HOME" = "/home/$U" ]
        touch ~/.p; rm ~/.p; test -f ~/.bashrc; claude --version
        grep -E "^(CapBnd|NoNewPrivs):" /proc/self/status | tr -s "\t\n" "  " | grep -qxF "$HARDENED"
        echo u26-ok'
}

@test "T28 offline around a project (--image python): sandbox exec in the project, only loopback, hardened" {
    local p=$NHOME/t28
    nested_script "$p" <<'EOF'
set -e
rm -rf "$1"; mkdir "$1"; git -C "$1" init -q
printf 'test:\n\tpwd\n\tpython3 --version\n' > "$1/Makefile"
EOF
    nested test -d "$NSD/t28" \
        || nested sandbox new t28 --template offline --workspace "$p" --image docker.io/library/python:3.13-slim-trixie
    run nested_script <<'EOF'
sandbox exec t28 make test 2>/tmp/enter-t28.log; s=$?
[ $s -eq 0 ] || tail -n 40 /tmp/enter-t28.log; exit $s
EOF
    assert_success
    assert_line "$p"
    assert_line --regexp '^Python 3\.13'
    nested sandbox exec t28 env "HARDENED=$HARDENED" bash -c 'cat /proc/net/dev
        [ "$(tail -n +3 /proc/net/dev | cut -d: -f1 | tr -d " ")" = lo ] || exit 1
        getent hosts example.com && { echo name lookup works; exit 1; }
        timeout 5 bash -c "exec 3<>/dev/tcp/1.1.1.1/443" && { echo connection works; exit 1; }
        grep -E "^(CapBnd|NoNewPrivs):" /proc/self/status | tr -s "\t\n" "  " | grep -qxF "$HARDENED" && echo t28-ok'
}
