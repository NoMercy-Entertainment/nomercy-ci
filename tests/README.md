# Tests

Regression tests for the CI scripts. Each test copies the repo to a temp directory and runs the real script there. Proxmox (`pct`, `qm`, `pvesh`), `ssh`, `scp`, `curl` and `sleep` are replaced by stubs, so nothing touches a host, a guest or GitHub.

**Run them in a container, never on the Proxmox host.** Some scripts under test write to `/tmp` paths that a live pool also uses, such as `/tmp/nomercy-runner-pool.pid`.

## Running a test

Every test takes the repo directory as its only argument. It prints one `PASS:` or `FAIL:` line per check and a `failures: N` line at the end. The exit code is 0 only when every check passed.

From the repo root:

```sh
# most tests: bash 5 with jq, rsync and git
docker run --rm -v "$PWD:/repo" bash:5 sh -c \
  'apk add -q jq rsync git && bash /repo/tests/test_runner_lifecycle.sh /repo'

# tests that need GNU grep (run_matrix.sh uses grep -P)
docker run --rm -v "$PWD:/repo" ubuntu:24.04 bash /repo/tests/test_matrix.sh /repo
```

On Git Bash for Windows, prefix the command with `MSYS_NO_PATHCONV=1`, and use `$(pwd -W)` instead of `$PWD`.

## What each test needs

| Test | Needs |
| --- | --- |
| `test_runner_templates.sh` | bash |
| `test_runner_pool.sh` | bash, `timeout`, `pkill`. Run the container with `--init`, so the killed pool leaves no zombies. |
| `test_host_sync.sh` | rsync and git; `<repo-dir>` must be a git clone (a `git worktree` checkout points outside the container) |
| `test_freebsd_import.sh` | root and `mknod`: run the container with `--privileged` |
| `test_matrix.sh`, `test_matrix_*.sh` | GNU grep: use `ubuntu:24.04` |
| `test_runner_lifecycle.sh`, `test_create_runner_*.sh` | jq |
| `test_nvenc_probe.ps1` | Windows PowerShell and `cmd.exe`, on Windows: `powershell -ExecutionPolicy Bypass -File tests\test_nvenc_probe.ps1 .` |

## Adding a test

- Write the test so it fails on the code before the fix and passes after it. Check both before you commit.
- Keep `shellcheck` free of new findings.
