#!/bin/bash
# nested.sh — a sandbox that runs podman and sandboxes of its own, end to end, with a given build of
# this package on both levels.
#
#   test/integration/nested.sh TARBALL [LOG_DIR]
#
# TARBALL is an `npm pack` of this repo, installed globally on the host beforehand (sandbox on PATH).
# Creates the sandbox `nested` (NESTED=NAME for another name) from the bundled template
# nested-containers in $SANDBOX_DIR (default ~/sandboxes), installs TARBALL inside it over the
# release the template installs, then checks, one line per test (PASS or FAIL):
#   T1-T6   podman inside: info, run, network, exec, build
#   T7      node, npm, python3 (Debian's 3.13) and uv in nested-containers
#   T8-T12  the sandbox command inside: a nested `open-network` sandbox made, entered, its home and USER
#   T34     /tmp is 1777 in both (a tmpfs, from the templates: buildah#6503 can leave it 755)
#   T13-T16 a mitm-proxy and a proxy-client sandbox inside: the client's only way out is the
#           proxy (proxy-network.bats, run inside)
#   T22     also in proxy-network.bats: the proxy's approve through sandbox exec
#   T17-T18 those three are hardened (no capabilities, no new privileges) and still work
#   T19     sandbox inspect on the nested claude, recognised as a sandbox by its label
#   T20     sandbox rm refuses a container that isn't a sandbox, unless --force
#   T29     ... also when its config folder is in SANDBOX_DIR: only the label counts
#   T23     the nested claude's own config (/workspace/.devcontainer) is read-only inside
#   T24-T27 sandboxes from their project's own config (inplace.bats, run inside with bats): --inplace, an
#           agent's git commit of the config refused until trust, trust, export
#   T30-T33 --workspace --policy git-readonly --agent-policy (git-protection.bats, run inside): every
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
# Each test's full output is in LOG_DIR (default ./nested-logs), and on a failure the end of it is
# printed, followed by the state of both levels (containers, their logs, disk).
# Exit status: the number of failed tests; 99 if `nested` couldn't be set up.
# Needs rootless podman and /dev/net/tun on the host. Takes a while: it builds twelve images (the
# six for T24-T27, T30-T33, T35-T37 and T38 mostly from the claude image's cached layers).
set -uo pipefail

here=$(cd "$(dirname "$0")" && pwd -P)
TARBALL=${1:?usage: nested.sh TARBALL [LOG_DIR]}
TARBALL=$(cd "$(dirname "$TARBALL")" && pwd -P)/$(basename "$TARBALL")
LOG=${2:-nested-logs}
mkdir -p "$LOG"
LOG=$(cd "$LOG" && pwd -P)
export SANDBOX_DIR=${SANDBOX_DIR:-$HOME/sandboxes}
N=${NESTED:-nested}
U=$(id -u)
VERSION=$(node -p "require('$here/../../package.json').version")

# The state of both levels, for a failure.
diagnose() {
    echo "--- host: podman ps -a"
    podman ps -a
    echo "--- host: podman logs $N (last 50 lines)"
    podman logs "$N" 2>&1 | tail -n 50
    echo "--- inside $N: podman ps -a, sandbox list, the nested claude's logs, enter log, disk"
    podman exec -u "$U" "$N" bash -lc \
        'podman ps -a; sandbox list; podman logs claude 2>&1 | tail -n 50; cat /tmp/enter.log; df -h / ~' 2>&1
    echo "--- host: df -h"
    df -h /
}

die() {   # MESSAGE LOGFILE: setting up failed
    echo "nested.sh: $1 (log: $2)"
    tail -n 40 "$2" | sed 's/^/      | /'
    diagnose >"$LOG/diagnostics.log" 2>&1
    cat "$LOG/diagnostics.log"
    exit 99
}

# Set up: the sandbox (`sandbox new` writes its seccomp profile), and the package inside.
command -v sandbox >/dev/null || { echo "nested.sh: no sandbox on PATH; npm install -g $TARBALL first"; exit 99; }
# bats and its libraries (devDependencies), copied inside for the tests written in bats.
BATS_LIBS=$here/../../node_modules
[[ -x $BATS_LIBS/bats/bin/bats && -d $BATS_LIBS/bats-support && -d $BATS_LIBS/bats-assert ]] \
    || { echo "nested.sh: no bats in $BATS_LIBS; npm ci first"; exit 99; }
if [[ ! -d $SANDBOX_DIR/$N ]]; then
    mkdir -p "$SANDBOX_DIR"
    sandbox new "$N" --template nested-containers >"$LOG/new.log" 2>&1 || die "sandbox new failed" "$LOG/new.log"
fi
# enter with no input: builds and starts the container, the shell exits at once, the container stays.
# Its postCreateCommand installs the released sandbox of this version (if there is one).
sandbox enter "$N" </dev/null >"$LOG/up.log" 2>&1 || die "sandbox enter $N failed" "$LOG/up.log"
# The build under test, where install.sh puts it (npm's prefix, or ~/.local if that isn't writable,
# for this install only), so it replaces the release instead of sitting next to it.
{ podman cp "$TARBALL" "$N:/tmp/podman-agent-sandbox.tgz" \
    && podman cp "$here/proxy-network.bats" "$N:/tmp/proxy-network.bats" \
    && podman cp "$here/git-protection.bats" "$N:/tmp/git-protection.bats" \
    && podman exec -u "$U" "$N" bash -c 'rm -rf /tmp/integration /tmp/bats-lib; mkdir /tmp/integration /tmp/bats-lib' \
    && podman cp "$here/inplace.bats" "$N:/tmp/integration/inplace.bats" \
    && podman cp "$here/helpers.bash" "$N:/tmp/integration/helpers.bash" \
    && podman cp "$BATS_LIBS/bats" "$N:/tmp/bats-lib/" \
    && podman cp "$BATS_LIBS/bats-support" "$N:/tmp/bats-lib/" \
    && podman cp "$BATS_LIBS/bats-assert" "$N:/tmp/bats-lib/" \
    && podman exec -u "$U" "$N" bash -lc \
        'prefix=$(npm config get prefix); if [ ! -w "$prefix/lib/node_modules" ]; then prefix=~/.local; fi
         npm install -g --prefix "$prefix" --no-fund --no-audit /tmp/podman-agent-sandbox.tgz'
} >"$LOG/install.log" 2>&1 || die "installing $TARBALL inside $N failed" "$LOG/install.log"

failed=0
run() {   # NAME COMMAND: run COMMAND inside, in a login shell like `sandbox enter`, and report
    local name=$1 file="$LOG/${1%% *}.log"; shift
    if podman exec -u "$U" "$N" bash -lc "$*" >"$file" 2>&1; then
        printf 'PASS  %s\n' "$name"
    else
        printf 'FAIL  %s\n' "$name"
        tail -n 30 "$file" | sed 's/^/      | /'
        failed=$((failed + 1))
    fi
}

run "T1 podman is installed"                 'podman --version'
run "T2 podman info works (rootless setup)"  'podman info --format "{{.Host.Security.Rootless}} {{.Store.GraphDriverName}}" | tee /dev/stderr | grep -q ^true'
run "T3 run a container"                     'podman run --rm docker.io/library/alpine:latest echo hello-from-inner'
run "T4 the inner container has network"    'podman run --rm docker.io/library/alpine:latest wget -q -O /dev/null http://example.com'
run "T5 exec into a running container"      'podman rm -f t5 >/dev/null 2>&1; podman run -d --name t5 docker.io/library/alpine:latest sleep 60 >/dev/null && podman exec t5 echo exec-ok; s=$?; podman rm -f t5 >/dev/null; exit $s'
run "T6 build an image"                      'd=$(mktemp -d) && printf "FROM docker.io/library/alpine:latest\nRUN echo built > /built\n" > $d/Containerfile && podman build -q -t t6 $d && podman run --rm t6 cat /built; s=$?; rm -r $d; podman rmi -f t6 >/dev/null 2>&1; exit $s'
run "T7 node, npm, python3 and uv are installed" 'node --version && npm --version && python3 --version && uv --version && readlink -f "$(command -v python3)" | grep -qx /usr/bin/python3.13'
run "T8 sandbox is this build ($VERSION)"     "sandbox --version | grep '^sandbox $VERSION ' || exit 1
    pkg=\$(dirname \$(readlink -f \$(command -v sandbox)))/..; t=\$(mktemp -d); tar -xzf /tmp/podman-agent-sandbox.tgz -C \$t
    diff -r \$t/package/dist \$pkg/dist && diff -r \$t/package/templates \$pkg/templates && echo \"same code as the tarball (\$(readlink -f \$pkg))\""
run "T9 sandbox new + enter a claude"        '[ -d "${SANDBOX_DIR:-$HOME/sandboxes}/claude" ] || sandbox new claude --template open-network; sandbox enter claude </dev/null >/tmp/enter.log 2>&1 || { tail -n 40 /tmp/enter.log; exit 1; }; podman ps --format "{{.Names}} {{.State}}" | grep "^claude running"'
run "T10 claude runs in the nested claude"   'podman exec claude bash -lc "claude --version"'
run "T34 /tmp is world-writable and sticky (1777) in nested and in the nested claude" 'a=$(stat -c %a /tmp); b=$(podman exec claude stat -c %a /tmp); echo "nested: $a, claude: $b"; [ "$a" = 1777 ] && [ "$b" = 1777 ]'
run "T11 nested claude's home is its volume" 'u=$(id -un); d=$(podman container inspect claude --format "{{range .Mounts}}{{if eq .Name \"claude-home\"}}{{.Destination}}{{end}}{{end}}"); echo "home volume at [$d], expected /home/$u"; [ "$d" = "/home/$u" ]'
run "T12 USER, LOGNAME in a sandbox enter shell" 'got=$(echo "echo \"[\$USER][\$LOGNAME]\"" | sandbox enter claude 2>/dev/null | tail -n 1); u=$(id -un); echo "got $got, expected [$u][$u]"; [ "$got" = "[$u][$u]" ]'

# T13-T16 and T22 run inside, as one script: their PASS/FAIL lines are printed as they are.
podman exec -u "$U" "$N" bash -lc 'bash /tmp/proxy-network.bats ~/proxy-network-logs' >"$LOG/proxy-network.log" 2>&1
pn=$?
grep -E '^(PASS|FAIL|      \|)' "$LOG/proxy-network.log"
if ((pn >= 99)) || ! grep -q '^failed: ' "$LOG/proxy-network.log"; then
    echo "FAIL  T13-T16, T22 did not run (exit $pn)"; tail -n 30 "$LOG/proxy-network.log" | sed 's/^/      | /'; pn=1
fi
failed=$((failed + pn))

# The hardened templates (claude, mitm-proxy, proxy-client), on the containers made above.
run "T17 claude, proxy, work: no capabilities, no new privileges" 'f=; for c in claude proxy work; do s=$(podman exec $c grep -E "^(CapBnd|NoNewPrivs):" /proc/self/status | tr -s "\t\n" "  "); echo "$c: [$s]"; [ "$s" = "CapBnd: 0000000000000000 NoNewPrivs: 1 " ] || f=1; done; [ -z "$f" ]'
run "T18 everyday work in the hardened claude" 'podman exec claude bash -lc "set -e; touch ~/.p /workspace/.p; rm ~/.p /workspace/.p; test -f ~/.bashrc; d=\$(mktemp -d); cd \$d; git init -q; git -c user.name=t -c user.email=t@t commit -q --allow-empty -m x; npm install --silent --no-audit --no-fund is-number >/dev/null; echo everyday-ok"'
run "T19 sandbox inspect: the podman run command, and no warnings for the claude" 'out=$(sandbox inspect claude) || exit 1; echo "$out"; echo "$out" | grep -q "^# claude is a sandbox (label podman-agent-sandbox=" && echo "$out" | grep -q "^podman run" && echo "$out" | grep -q "^capabilities  *none" && ! echo "$out" | grep -q "^warning:"'
run "T20 sandbox rm refuses a container that isn't a sandbox; --force removes it" 'podman rm -f t20 >/dev/null 2>&1; podman create --name t20 docker.io/library/alpine:latest true >/dev/null || exit 1; sandbox rm t20; s=$?; podman container exists t20 || { echo "t20 was removed without --force"; exit 1; }; [ $s -ne 0 ] && sandbox rm --force t20 && ! podman container exists t20'
run "T29 sandbox rm refuses an unlabelled container whose config is in SANDBOX_DIR (as VS Code's hopeful_hugle)" 'd=${SANDBOX_DIR:-$HOME/sandboxes}/t29; mkdir -p $d/.devcontainer && echo "{}" > $d/.devcontainer/devcontainer.json; podman rm -f t29 >/dev/null 2>&1; podman create --name t29 --label devcontainer.local_folder=$d docker.io/library/alpine:latest true >/dev/null || exit 1
    out=$(sandbox rm t29 2>&1); s=$?; echo "$out"; podman container exists t29 || { echo "t29 was removed without --force"; exit 1; }
    [ $s -ne 0 ] && echo "$out" | grep -q "made before 0.6.0" && sandbox rm --force t29 && ! podman container exists t29; s=$?; rm -r $d; exit $s'
run "T23 the nested claude's own config is read-only inside, its workspace writable" 'podman exec claude sh -c "touch /workspace/.devcontainer/t23" 2>&1 && { echo "/workspace/.devcontainer is writable"; exit 1; }; podman exec claude sh -c "touch /workspace/t23 && rm /workspace/t23"'
# T24-T27 run inside, with bats (inplace.bats). Its TAP lines are printed as PASS and FAIL lines, a
# failure's details under it; each test's output is in ~/inplace-logs/tests inside.
podman exec -u "$U" "$N" bash -lc 'rm -rf ~/inplace-logs/tests; mkdir -p ~/inplace-logs   # bats makes tests/, not its parent
    BATS_LIB_PATH=/tmp/bats-lib LOG=~/inplace-logs /tmp/bats-lib/bats/bin/bats --tap \
        --gather-test-outputs-in ~/inplace-logs/tests /tmp/integration/inplace.bats' >"$LOG/inplace.log" 2>&1
ip=$?
sed -nE 's/^ok [0-9]+ /PASS  /p; s/^not ok [0-9]+ /FAIL  /p; s/^# /      | /p' "$LOG/inplace.log"
nf=$(grep -c '^not ok ' "$LOG/inplace.log")
if ! grep -q '^1\.\.' "$LOG/inplace.log" || ((ip != 0 && nf == 0)); then
    echo "FAIL  T24-T27 did not run (exit $ip)"; tail -n 30 "$LOG/inplace.log" | sed 's/^/      | /'; nf=1
fi
failed=$((failed + nf))
# T30-T33 and T35-T37 run inside, as one script, like T24-T27.
podman exec -u "$U" "$N" bash -lc 'bash /tmp/git-protection.bats ~/git-protection-logs' >"$LOG/git-protection.log" 2>&1
gr=$?
grep -E '^(PASS|FAIL|      \|)' "$LOG/git-protection.log"
if ((gr >= 99)) || ! grep -q '^failed: ' "$LOG/git-protection.log"; then
    echo "FAIL  T30-T37 did not run (exit $gr)"; tail -n 30 "$LOG/git-protection.log" | sed 's/^/      | /'; gr=1
fi
failed=$((failed + gr))

run "T38 enter --root after new: adds root-shell, root installs a package, the user stays without capabilities; refused for a container made without it" 'd=${SANDBOX_DIR:-$HOME/sandboxes}
    for n in rt rt2; do sandbox rm $n >/dev/null 2>&1; podman volume rm -f $n-home >/dev/null 2>&1; rm -rf "$d/$n"; done
    sandbox new rt --template open-network >/dev/null || exit 1
    out=$(printf "id -u\npwd\napt-get update -qq >/dev/null 2>&1 && apt-get install -y -qq --no-install-recommends jq >/dev/null 2>&1 && echo JQ-INSTALLED\ncp /usr/bin/id /usr/local/bin/suid-id && chmod 4755 /usr/local/bin/suid-id\n" | sandbox enter --root rt 2>/tmp/enter-rt.log); s=$?
    echo "$out"; grep "root-shell" /tmp/enter-rt.log; [ $s -eq 0 ] || tail -n 40 /tmp/enter-rt.log
    ins=$(sandbox inspect rt); echo "$ins" | grep -E "^(policies|capabilities|note|warning)"
    [ $s -eq 0 ] && echo "$out" | grep -qx 0 && echo "$out" | grep -qx /root && echo "$out" | grep -q JQ-INSTALLED \
    && grep -q -- "\"--cap-drop=all\"" "$d/rt/.devcontainer/devcontainer.json" \
    && echo "$ins" | grep -q "^policies  *root-shell" && echo "$ins" | grep -q "^capabilities  *5 in the bounding set" \
    && ! echo "$ins" | grep -q "^warning: .*capabilities" \
    && sandbox exec rt sh -c "jq --version && grep -q \"^CapEff:[[:space:]]*0000000000000000\" /proc/self/status && [ \$(id -u) != 0 ] && [ \$(/usr/local/bin/suid-id -u) != 0 ]" \
    && sandbox new rt2 --template open-network >/dev/null && sandbox exec rt2 true >/dev/null 2>&1 \
    && { echo id | sandbox enter --root rt2 2>&1 | grep "made without the root-shell policy"; } && ! grep -q root-shell "$d/rt2/.devcontainer/devcontainer.json"
    s=$?; for n in rt rt2; do sandbox rm $n >/dev/null 2>&1; podman volume rm -f $n-home >/dev/null 2>&1; rm -rf "$d/$n"; done; exit $s'

run "T21 open-network on Ubuntu 26.04 (--image): your user and home, claude, hardened" 'u=$(id -un); [ -d "${SANDBOX_DIR:-$HOME/sandboxes}/u26" ] || sandbox new u26 --template open-network --image docker.io/library/ubuntu:26.04 || exit 1
    sandbox enter u26 </dev/null >/tmp/enter-u26.log 2>&1 || { tail -n 40 /tmp/enter-u26.log; exit 1; }
    podman exec -e U="$u" u26 bash -lc "set -e; grep VERSION_ID /etc/os-release | grep -q 26.04; echo \"\$(id -un) \$HOME\"; [ \"\$(id -un)\" = \"\$U\" ]; [ \"\$HOME\" = /home/\$U ]
        touch ~/.p; rm ~/.p; test -f ~/.bashrc; claude --version
        grep -E \"^(CapBnd|NoNewPrivs):\" /proc/self/status | tr -s \"\t\n\" \"  \" | grep -qx \"CapBnd: 0000000000000000 NoNewPrivs: 1 \"; echo u26-ok"
    s=$?; sandbox rm u26 >/dev/null 2>&1; podman volume rm u26-home >/dev/null 2>&1; podman image prune -af >/dev/null 2>&1; exit $s'

run "T28 offline around a project (--image python): sandbox exec in the project, only loopback, hardened" 'p=$HOME/t28; rm -rf "$p"; mkdir "$p" && git -C "$p" init -q && printf "test:\n\tpwd\n\tpython3 --version\n" >"$p/Makefile" || exit 1
    [ -d "${SANDBOX_DIR:-$HOME/sandboxes}/t28" ] || sandbox new t28 --template offline --workspace "$p" --image docker.io/library/python:3.13-slim-trixie || exit 1
    out=$(sandbox exec t28 make test 2>/tmp/enter-t28.log); s=$?; echo "$out"; [ $s -eq 0 ] || tail -n 40 /tmp/enter-t28.log
    [ $s -eq 0 ] && echo "$out" | grep -qx "$p" && echo "$out" | grep -q "^Python 3\.13" \
    && sandbox exec t28 bash -c "cat /proc/net/dev; [ \"\$(tail -n +3 /proc/net/dev | cut -d: -f1 | tr -d \" \")\" = lo ] || exit 1
        getent hosts example.com && { echo name lookup works; exit 1; }
        timeout 5 bash -c \"exec 3<>/dev/tcp/1.1.1.1/443\" && { echo connection works; exit 1; }
        grep -E \"^(CapBnd|NoNewPrivs):\" /proc/self/status | tr -s \"\t\n\" \"  \" | grep -qx \"CapBnd: 0000000000000000 NoNewPrivs: 1 \" && echo t28-ok"
    s=$?; sandbox rm t28 >/dev/null 2>&1; podman volume rm t28-home >/dev/null 2>&1; rm -rf "$p" "${SANDBOX_DIR:-$HOME/sandboxes}/t28"; podman image prune -af >/dev/null 2>&1; exit $s'

echo "failed: $failed"
if ((failed)); then
    diagnose >"$LOG/diagnostics.log" 2>&1
    cat "$LOG/diagnostics.log"
fi
exit "$failed"
