# helpers.bash — shared by the integration tests written in bats (test/integration/*.bats).
#
# Load it at the top of a .bats file with `load helpers`. It loads bats-support and bats-assert from
# this checkout's node_modules (npm ci installs them, as devDependencies), then BATS_LIB_PATH:
# nested.bats copies them into the nested sandbox and sets BATS_LIB_PATH there.

bats_require_minimum_version 1.5.0   # run ! and run -N

# bats gives BATS_LIB_PATH a default of its own (/usr/lib/bats), so this checkout's comes first.
export BATS_LIB_PATH=$BATS_TEST_DIRNAME/../../node_modules${BATS_LIB_PATH:+:$BATS_LIB_PATH}
bats_load_library bats-support
bats_load_library bats-assert

# LOG_DIR: make LOG (default DEFAULT) and export its full path, for the logs a test writes of its own
# (e.g. a long sandbox enter). bats keeps each test's own output: see --gather-test-outputs-in.
log_dir() {
    LOG=${LOG:-$1}
    mkdir -p "$LOG"
    LOG=$(cd "$LOG" && pwd -P)
    export LOG
}

# inside CONTAINER COMMAND: run COMMAND in a nested sandbox, as this user.
inside() { local c=$1; shift; podman exec -u "$(id -u)" "$c" bash -c "$*"; }

# enter_quietly NAME: sandbox enter with no input (builds and starts the container; the shell exits at
# once). Its output goes to $LOG/T<n>-enter.log (the test's id, the first word of its name); on a
# failure its end is printed and the test fails.
enter_quietly() {
    local f=$LOG/${BATS_TEST_DESCRIPTION%% *}-enter.log
    sandbox enter "$1" </dev/null >"$f" 2>&1 || { tail -n 30 "$f"; return 1; }
}
