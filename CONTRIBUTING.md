# Contributing

## Setup

Needs what the README's Prerequisites list (rootless Podman, Node.js 20.12 or newer).

```sh
git clone https://github.com/EddyPronk/podman-agent-sandbox.git ~/development/podman-agent-sandbox
cd ~/development/podman-agent-sandbox
npm install
npm test
```

## Running a development version

Run the checked-out code directly. An alias keeps it apart from the installed `sandbox`:

```sh
alias sandbox-dev='node ~/development/podman-agent-sandbox/bin/sandbox.js'
sandbox-dev --version
sandbox-dev new try --template open-network
```

- **It runs whatever branch is checked out,** with the repo's own `node_modules`.
- **It runs the build in `dist/`, not `src/`.** Run `npm run build` after each change, or keep
  `npx tsc --watch` running in another terminal. `--watch` doesn't remove the output of a file
  deleted from `src/`; `npm run build` does.
- **It uses the same `SANDBOX_DIR` as the installed `sandbox`.** Give test sandboxes a folder of their
  own: `SANDBOX_DIR=~/sandboxes-dev sandbox-dev new …`.
- **It reports the version in `package.json`,** which is the release it was branched from. Use the
  name, not `--version`, to tell the two apart.
- **Don't use `npm link` or `npm install -g .` for this.** Both replace the installed `sandbox` until
  you install the release again with the README's one-liner.

## Trying an unreleased version as your `sandbox`

To use a branch as your everyday `sandbox` before it's released, build the package from a commit,
not from the working tree: what isn't committed (an agent's edits, say) stays out.

```sh
COMMIT=$(git rev-parse --short HEAD)    # or any commit you reviewed
W=$(mktemp -d)
git archive "$COMMIT" | tar -x -C "$W"  # the commit's files only: no edits, untracked files, node_modules or dist/
(cd "$W" && npm ci && npm pack --pack-destination ~)   # npm pack builds dist/ (prepack)
rm -rf "$W"
npm install -g --ignore-scripts ~/podman-agent-sandbox-X.Y.Z.tgz
```

- **This replaces the installed `sandbox`,** as `npm install -g .` would. The README's one-liner puts
  the release back.
- **`--ignore-scripts`:** the package needs no install scripts, so none of its dependencies' run.
- **`enter` and `exec` may refuse a sandbox made with another build,** when the protections it should
  have changed in between. Make it again: `sandbox rm NAME`, move its folder aside, `sandbox new`.
- **A `nested-containers` sandbox warns when it's made, and that's expected.** Its
  `postCreateCommand` installs the same `sandbox` version inside, from the GitHub release, and an
  unreleased version has none. You get npm's `E404` for
  `…/releases/download/vX.Y.Z/podman-agent-sandbox-X.Y.Z.tgz`, then:

  ```
  sandbox: warning: could not install sandbox X.Y.Z inside (not released?); install it there by hand
  ```

  The sandbox itself is made (`"outcome":"success"`). Install the same tarball inside. Put it where
  the sandbox can read it: in the project, which a `--workspace` sandbox mounts at the same path
  (other sandboxes, at `/workspace`).

  ```sh
  sandbox exec NAME sh -lc 'npm install -g --ignore-scripts --prefix ~/.local /path/in/project/podman-agent-sandbox-X.Y.Z.tgz'
  ```

  `~/.local/bin` is on the login shell's PATH inside, so `sandbox enter` finds it. A plain `sh -c`
  doesn't load that PATH.

## Tests

- **Unit tests:** `npm test` (Node's test runner). They build no images and start no containers.
- **TypeScript tests** (`test/*.test.ts`, new ones may be written so): `npm test` builds them first
  (`tsc -p test`, into `test-build/`), against `dist/` and its `.d.ts` files. They import
  `../dist/x.js`, like the JavaScript tests. They run from `test-build/`, so a file in
  `test/fixtures/` or `test/fake-podman/` is `new URL('../test/fixtures/…', import.meta.url)`. A type
  a test relies on is checked when it builds: `test/json.test.ts` doesn't build if a check stops
  narrowing.
- **Integration tests** in `test/integration/` need rootless Podman. They build images, so they take
  minutes:
  - `nested.bats` makes a `nested-containers` sandbox, installs the `npm pack` tarball in it, and runs
    T1–T38 there: `TARBALL=FILE LOG=LOG_DIR npx bats --gather-test-outputs-in LOG_DIR/tests
    test/integration/nested.bats` (`LOG_DIR` must exist). Inside, it runs `proxy-network.bats`,
    `inplace.bats` and `git-protection.bats`, each as one test, their results printed under it. The
    `podman` workflow runs it on GitHub. It needs `npm ci` first: it copies bats from `node_modules`
    into the sandbox.
  - `vm.bats` tests `sandbox enter --vm` (V1–V14) on a host with krun and `/dev/kvm` (see its header
    and [docs/microvm.md](docs/microvm.md)): `LOG=LOG_DIR npx bats --gather-test-outputs-in
    LOG_DIR/tests test/integration/vm.bats`, after `npm ci` and `npm run build`. The `podman`
    workflow runs it in its `podman-vm` job. V11 passes whether the VM starts or not, and says which
    on a `# NOTE` line.
  - The suites are written in [bats](https://github.com/bats-core/bats-core); bats, bats-support and
    bats-assert are devDependencies. `krun-check.sh` (which libraries krun needs) and
    `vscode-forwarding.sh` (needs a desktop VS Code) stay plain scripts. A suite loads
    `helpers.bash`, keeps the test's id first in its name (`@test "T24 …"`), and cleans up in
    `setup_file` and `teardown_file`. Test bodies run with errexit on, so a command that may fail
    needs `|| true`, and a check that a command fails is `run` plus `assert_failure`, not `!`. `fail`
    only returns 1: in a helper, write `fail "…" || return`, or the helper goes on when it runs
    without errexit (under `run`). Wait for a background job by its PID: with `BATS_TEST_TIMEOUT`
    set, a plain `wait` also waits for bats' timeout, and hangs until it fires. A suite that sets
    `BATS_TEST_TIMEOUT` calls `stop_timeout_countdown` in `teardown`: bats 1.13.0 leaves the
    countdown running after a failed test, and waits for it. The tests in a suite build on each other
    in order, so `--filter` on one of them alone may fail.
  - On GitHub, each `podman` job writes a summary of its suite (`tap-summary.sh`, from the TAP bats
    prints): every test, the inner suites' tests under theirs, `NOTE` lines, and a failure's output
    folded. Its uploaded logs have the TAP (`tap.txt`), a JUnit `report.xml`, and each test's output
    in `tests/`.
  - `proxy-network.bats` can also run on its own, against a running proxy and client:
    `PROXY=NAME CLIENT=NAME npx bats test/integration/proxy-network.bats`. T22 adds a line to the proxy's
    allowlist, and removes it again.
  - `vscode-forwarding.sh` needs a desktop VS Code attached to a running sandbox. No workflow runs it;
    run it by hand with `VSCODE_SANDBOX=NAME` (see its header).

## Pull requests

- Work on a branch from `main`, and open a pull request.
- CI (`.github/workflows/ci.yml`) runs the unit tests on Node 20.12, 22 and 24, and checks the
  `npm pack` tarball.
- The `podman` workflow runs the integration tests when templates, integration tests or the code
  behind `new`, `enter` and `exec` change.
- Releases are tagged `vX.Y.Z` on `main` after the merge. The tag must match `version` in
  `package.json`.
- The PR that sets a new `version` adds its section to `CHANGELOG.md`, headed
  `## X.Y.Z (Unreleased)`, with the date filled in once it's released. Write it for users: what they
  can do now, or what got safer, and what to do about sandboxes made earlier. CI refuses a version
  without a section, and the release's notes are that section, followed by the merged PRs.
