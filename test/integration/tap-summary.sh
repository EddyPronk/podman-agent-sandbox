#!/bin/bash
# tap-summary.sh — Markdown for a GitHub job summary from a bats TAP log (bats --tap).
#
#   test/integration/tap-summary.sh TITLE TAP_FILE >> "$GITHUB_STEP_SUMMARY"
#
# One line per test (✅ passed, ❌ failed, ⏭️ skipped). Under a test: the `# PASS` / `# FAIL` lines of a
# suite nested.bats runs inside, and `# NOTE` lines (bats prints these before the test's own line, so
# they go under the next test); under a failed test, what bats printed about the failure, folded in
# a four-backtick fence, so a ``` in it stays text.
# A log with no plan line (1..N) says the suite didn't run.
set -euo pipefail
title=$1 tap=$2

if ! grep -q '^1\.\.' "$tap" 2>/dev/null; then
    printf '### ❌ %s: did not run\n\n' "$title"
    if [ -f "$tap" ]; then printf '```\n'; tail -n 30 "$tap"; printf '```\n\n'; fi
    exit 0
fi

awk -v title="$title" '
function close_fold() { if (fold) { body[n] = body[n] "  ````\n  </details>\n"; fold = 0 } }
function test_line(mark, text) { close_fold(); n++; body[n] = "- " mark " " text "\n" pend; pend = "" }
/^1\.\./ { sub(/^1\.\./, ""); planned = $0 + 0; next }
/^(ok|not ok) [0-9]+ / {
    failed = /^not ok/
    s = $0; sub(/^(not )?ok [0-9]+ /, "", s)
    t = ""; if (match(s, / # in [0-9]+ ms$/)) { t = " (" substr(s, RSTART + 6, RLENGTH - 9) " ms)"; s = substr(s, 1, RSTART - 1) }
    if (match(s, / # skip/)) {
        why = substr(s, RSTART + 7); sub(/^ /, "", why); s = substr(s, 1, RSTART - 1)
        skipped++; test_line("⏭️", s " — skipped" (why != "" ? ": " why : ""))
    } else if (failed) {
        nfailed++; test_line("❌", s t)
        body[n] = body[n] "  <details><summary>output</summary>\n\n  ````\n"; fold = 1
    } else { passed++; test_line("✅", s t) }
    next
}
/^# PASS  / { close_fold(); sub(/^# PASS  /, ""); pend = pend "  - ✅ " $0 "\n"; next }
/^# FAIL  / { close_fold(); sub(/^# FAIL  /, ""); pend = pend "  - ❌ " $0 "\n"; next }
/^# (NOTE|note):/ { close_fold(); sub(/^# /, ""); pend = pend "  - ℹ️ " $0 "\n"; next }
/^#/ && fold {   # a terminal session (vm.bats) leaves colour and title escapes and carriage returns
    sub(/^# ?/, ""); gsub(/\033\[[0-9;?]*[A-Za-z]|\033\][^\007]*\007|\r|[\001-\010\016-\037]/, "")
    body[n] = body[n] "  " $0 "\n"; next
}
END {
    close_fold()
    ran = passed + nfailed + skipped
    printf "### %s %s: %d passed, %d failed, %d skipped", (nfailed || ran < planned) ? "❌" : "✅", title, passed, nfailed, skipped
    if (ran < planned) printf " (%d of %d ran)", ran, planned
    printf "\n\n"
    for (i = 1; i <= n; i++) printf "%s", body[i]
    printf "%s\n", pend
}
' "$tap"
