#!/usr/bin/env bats
# proxy-network.bats — the bundled mitm-proxy and proxy-client templates in a sandbox that runs
# containers of its own (nested-containers): the client's only way out is the proxy.
#
#   LOG=LOG_DIR bats --gather-test-outputs-in LOG_DIR/tests test/integration/proxy-network.bats
#
# Run INSIDE that sandbox (nested.bats copies it in, with bats, and runs it there), with `sandbox` on
# PATH. Makes the sandboxes `proxy` (mitm-proxy) and `work` (proxy-client) in $SANDBOX_DIR (default
# ~/sandboxes) unless they exist (PROXY=NAME and CLIENT=NAME for other names), then checks:
#   T13     the proxy runs and listens on 8899
#   T14     the client runs, on agent-proxy-net only
#   T15a/b  an allowlisted host is answered by the upstream; another is refused with 403 at CONNECT
#   T16a-c  the client has no default route, other names don't resolve, no direct connection
#   T22a/b  the proxy's approve, through sandbox exec: a refused host is listed, nothing is added
#           without a terminal; at one, y adds it and the client gets through
# The tests run in order and build on each other: the others need T13's proxy and T14's client.
# Both are left running (nested.bats checks them in T17). The enter logs are in LOG (default
# ~/proxy-network-logs). Needs the network: the proxy image builds from GitHub, and T15a and T22b
# reach api.anthropic.com and example.org.

load helpers

setup_file() {
    export P=${PROXY:-proxy} W=${CLIENT:-work} D=${SANDBOX_DIR:-$HOME/sandboxes}
    export A=$D/$P/allowlist.txt
    log_dir "$HOME/proxy-network-logs"
}

# In the client, as this user, with the container's environment (proxy variables, CA bundle).
inw() { podman exec -u "$(id -u)" "$W" bash -c "$*"; }

# The client tests check its network; without a running client every check below would "pass"
# (podman exec fails, which looks like no route and no name), so they first insist on one.
client_up() {
    [ "$(podman container inspect -f '{{.State.Running}}' "$W" 2>/dev/null)" = true ] \
        || fail "client $W is not running"
}

# CODE: an HTTP status from the upstream: three digits, not 000 (no answer) or 403 (refused).
assert_answered() {
    [[ $1 =~ ^[0-9]{3}$ ]] && [ "$1" != 000 ] && [ "$1" != 403 ] || fail "no answer from the upstream: [$1]"
}

@test "T13 mitm-proxy sandbox runs, listening on 8899" {
    [ -d "$D/$P" ] || sandbox new "$P" --template mitm-proxy
    enter_quietly "$P"
    run podman ps --format '{{.Names}} {{.State}}'
    assert_line "$P running"
    local _
    for _ in $(seq 20); do
        podman exec "$P" bash -c 'exec 3<>/dev/tcp/127.0.0.1/8899' 2>/dev/null && return 0
        sleep 1
    done
    fail "nothing listening on 8899 in $P after 20 s"
}

@test "T14 proxy-client sandbox runs, on agent-proxy-net only" {
    [ -d "$D/$W" ] || sandbox new "$W" --template proxy-client
    enter_quietly "$W"
    run podman ps --format '{{.Names}} {{.State}}'
    assert_line "$W running"
    run podman container inspect "$W" --format '{{range $k, $v := .NetworkSettings.Networks}}{{$k}} {{end}}'
    assert_output "agent-proxy-net "
}

@test "T15a allowlisted host answered by the upstream" {
    client_up
    run inw 'curl -s -o /dev/null -w %{http_code} --max-time 20 https://api.anthropic.com/'
    assert_answered "$output"
}

@test "T15b unlisted host refused at CONNECT with 403" {
    client_up
    # An existing proxy sandbox is reused, allowlist and all: one where example.com was approved
    # since would let it through.
    if podman exec "$P" grep -q '^example\.com' /workspace/allowlist.txt; then
        fail "example.com is on $P's allowlist (approved earlier?): remove it to test refusals"
    fi
    run inw 'curl -sv -o /dev/null --max-time 20 https://example.com/ 2>&1'
    assert_output --regexp '< HTTP/1\.[01] 403'
}

@test "T16a the client has no default route" {
    client_up
    local r r6
    r=$(inw 'tail -n +2 /proc/net/route | cut -f1,2 | grep 00000000 || true')
    r6=$(inw 'cat /proc/net/ipv6_route' | grep -E '^0{32} 00 ' | grep -vw lo || true)
    [ -z "$r" ] && [ -z "$r6" ] || fail "v4 default: [$r] v6 default: [$r6]"
}

@test "T16b other names do not resolve" {
    client_up
    run inw 'getent hosts example.com'
    assert_failure 2   # not found
}

@test "T16c no direct connection without the proxy" {
    client_up
    run inw 'curl -s -o /dev/null -w %{http_code} --noproxy "*" --max-time 10 https://1.1.1.1/'
    assert_output 000
}

# T22: allowing a refused host with the proxy's approve, through sandbox exec. example.org, not
# example.com: T15b needs that refused, and the proxy sandbox may be reused by a later run, so T22a
# takes out a line left from before, and T22b takes its own out again.
@test "T22a approve: lists a refused host; with no terminal it adds nothing" {
    client_up
    sed -i '/^example\.org/d' "$A"
    run inw 'curl -s -o /dev/null --max-time 20 https://example.org/'
    assert_failure   # refused before approval
    run sandbox exec "$P" approve --list
    assert_line --regexp '^  example\.org:443 '
    run sandbox exec "$P" approve <<<y
    assert_output --partial "No terminal: nothing added"
    run grep '^example\.org' "$A"
    assert_failure 1
}

@test "T22b approve at a terminal: y adds it, and the client gets through" {
    client_up
    # On a copy of the log with only example.org: T15b refused example.com moments earlier, often
    # in the same second, so in the full log either could be asked first.
    sandbox exec "$P" sh -c 'grep -F example.org "$AGENT_MITM_PROXY_DATA/denied.jsonl" >/tmp/t22-denied.jsonl'
    printf 'y\n' | script -qec "sandbox exec $P approve --denied-log /tmp/t22-denied.jsonl" /dev/null | tr -d '\r'
    local added=0 code
    grep '^example\.org:443 .*# approved with approve, ' "$A" || added=1
    code=$(inw 'curl -s -o /dev/null -w %{http_code} --max-time 20 https://example.org/' || true)
    sed -i '/^example\.org/d' "$A"
    [ "$added" -eq 0 ] || fail "example.org:443 was not added to $A"
    assert_answered "$code"
}
