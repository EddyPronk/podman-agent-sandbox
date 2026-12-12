#!/usr/bin/env bats
# inplace.bats — sandboxes that use their project's own config (sandbox new --inplace, sandbox export),
# end to end, in a sandbox that runs containers of its own (nested-containers).
#
#   LOG=LOG_DIR bats --gather-test-outputs-in LOG_DIR/tests test/integration/inplace.bats
#
# Run INSIDE that sandbox (nested.bats copies it in, with bats, and runs it there), with `sandbox` on
# PATH. Makes the sandboxes `ip` and `ex` in $SANDBOX_DIR (default ~/sandboxes) around two new git
# projects in the home folder, then checks:
#   T24  new --inplace --template open-network: the config is written into the project, with the marker;
#        inside, the project's .devcontainer and git hooks are read-only, the workspace writable,
#        and inspect has no warnings
#   T25  the agent commits a changed config through git (the read-only mount doesn't stop that),
#        and `git reset --hard` outside brings it into the project: exec refuses, and so does
#        enter after rm, without making a container; the trusted copy is unchanged
#   T26  trust --yes takes the change; the container made after it has it
#   T27  export: a --workspace open-network sandbox edited by hand, exported into its project: no paths of
#        this machine in it; made again from it, the edit is there and the config is read-only
# The tests run in order and build on each other: T25 and T26 need T24's sandbox. Removes what it
# made at the end. The enter logs are in LOG (default ~/inplace-logs).

load helpers

clean() {   # best effort: what isn't there can't be removed (bats runs this with errexit on)
    local c
    for c in ip ex; do
        sandbox rm "$c" >/dev/null 2>&1 || true
        podman volume rm "$c-home" >/dev/null 2>&1 || true
        rm -rf "${D:?}/$c"
    done
    rm -rf "$IP" "$EX"
}

setup_file() {
    export D=${SANDBOX_DIR:-$HOME/sandboxes} IP=$HOME/inplace-project EX=$HOME/export-project
    log_dir "$HOME/inplace-logs"
    clean
}

teardown_file() {
    clean
}

@test "T24 new --inplace --template open-network: written into the project; config and hooks read-only inside" {
    mkdir -p "$IP"; git -C "$IP" init -q
    sandbox new ip --workspace "$IP" --inplace --template open-network
    grep -q '"podman-agent-sandbox"' "$IP/.devcontainer/devcontainer.json"
    enter_quietly ip
    inside ip "cd $IP; touch .devcontainer/x 2>/dev/null && { echo config writable; exit 1; }
        touch .git/hooks/x 2>/dev/null && { echo hooks writable; exit 1; }
        touch w && rm w && echo inside-ok"
    run -0 sandbox inspect ip
    refute_line --regexp '^warning:'
}

@test "T25 an agent's git commit of a changed config, reset in outside: exec and enter refuse" {
    local f=.devcontainer/devcontainer.json blob
    # Inside, the agent writes the changed file into git objects and commits it (the file itself is read-only).
    blob=$(sed 's/"NVM_SYMLINK_CURRENT": "false"/"NVM_SYMLINK_CURRENT": "false", "AGENT": "was-here"/' "$IP/$f" \
        | podman exec -i -u "$(id -u)" ip git -C "$IP" hash-object -w --stdin)
    inside ip "cd $IP && git update-index --add --cacheinfo 100644,$blob,$f \
        && git -c user.name=agent -c user.email=agent@example.invalid commit -q -m agent-config && echo committed"
    git -C "$IP" reset -q --hard
    grep -q was-here "$IP/$f" || fail "the reset did not bring it in"

    run sandbox exec ip true
    assert_failure
    assert_output --partial "changed since you trusted it"

    sandbox rm ip >/dev/null
    run sandbox enter ip </dev/null
    assert_failure
    assert_output --partial "sandbox trust ip"
    refute podman container exists ip

    run grep was-here "$D/ip/.devcontainer/devcontainer.json" "$D/ip/trusted/devcontainer.json"
    assert_failure 1
}

@test "T26 trust --yes takes the change; the container made after it has it" {
    sandbox trust ip --yes
    enter_quietly ip
    run -0 podman exec ip printenv AGENT
    assert_output was-here
}

@test "T27 export: an edited --workspace sandbox into its project; made again from it" {
    mkdir -p "$EX"; git -C "$EX" init -q
    sandbox new ex --template open-network --workspace "$EX"
    node -e 'const fs = require("fs"); const f = process.argv[1]; const c = JSON.parse(fs.readFileSync(f, "utf8"));
        c.containerEnv.EDIT = "kept"; fs.writeFileSync(f, JSON.stringify(c, null, 2))' "$D/ex/.devcontainer/devcontainer.json"
    sandbox export ex

    run grep -n "$HOME" "$EX/.devcontainer/devcontainer.json"
    assert_failure 1   # no paths of this machine

    enter_quietly ex
    run -0 podman exec ex printenv EDIT
    assert_output kept
    inside ex "touch $EX/.devcontainer/x 2>/dev/null && { echo config writable; exit 1; }; echo read-only"
    run -0 sandbox inspect ex
    refute_line --regexp '^warning:'
}
