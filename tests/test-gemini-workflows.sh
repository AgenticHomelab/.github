#!/usr/bin/env bash
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SYNC_WF="${REPO_ROOT}/.github/workflows/reusable-gemini-sync.yml"
CLEANUP_WF="${REPO_ROOT}/.github/workflows/reusable-gemini-cleanup.yml"
LEGACY_SCRIPT="${REPO_ROOT}/.github/scripts/gdrive-sync.mjs"

TMP_ROOT="$(mktemp -d)"
trap 'rm -rf "$TMP_ROOT"' EXIT

pass() {
  printf 'PASS: %s\n' "$1"
}

fail() {
  printf 'FAIL: %s\n' "$1" >&2
  exit 1
}

# ---------------------------------------------------------------------------
# 1. Extract step run blocks and validate workflow contracts + bash -n
# ---------------------------------------------------------------------------
python3 - "$SYNC_WF" "$CLEANUP_WF" "$LEGACY_SCRIPT" "$TMP_ROOT" <<'PY'
import pathlib
import re
import sys
import yaml

sync_path = pathlib.Path(sys.argv[1])
cleanup_path = pathlib.Path(sys.argv[2])
legacy_path = pathlib.Path(sys.argv[3])
out_dir = pathlib.Path(sys.argv[4])

assert legacy_path.is_file(), "Legacy .github/scripts/gdrive-sync.mjs must remain intact during phased rollout"

sync_wf = yaml.safe_load(sync_path.read_text(encoding="utf-8"))
cleanup_wf = yaml.safe_load(cleanup_path.read_text(encoding="utf-8"))

def get_on(doc):
    return doc.get("on", doc.get(True))

def check_secrets(doc, name):
    secrets = get_on(doc)["workflow_call"]["secrets"]
    assert "GDRIVE_RCLONE_TOKEN" in secrets, f"{name}: missing GDRIVE_RCLONE_TOKEN secret"
    assert secrets["GDRIVE_RCLONE_TOKEN"].get("required") is True, f"{name}: GDRIVE_RCLONE_TOKEN must be required"
    assert "GDRIVE_FOLDER_ID" in secrets, f"{name}: missing GDRIVE_FOLDER_ID secret"
    assert secrets["GDRIVE_FOLDER_ID"].get("required") is True, f"{name}: GDRIVE_FOLDER_ID must be required"
    assert "GDRIVE_SA_JSON" not in secrets, f"{name}: GDRIVE_SA_JSON must be replaced by GDRIVE_RCLONE_TOKEN"

check_secrets(sync_wf, "sync")
check_secrets(cleanup_wf, "cleanup")

sync_raw = sync_path.read_text(encoding="utf-8")
cleanup_raw = cleanup_path.read_text(encoding="utf-8")

for name, raw in (("sync", sync_raw), ("cleanup", cleanup_raw)):
    for forbidden in ("gdrive-sync.mjs", "googleapis", "AgenticHomelab/.github", "sudo "):
        assert forbidden not in raw, f"{name}: forbidden reference {forbidden!r} found"

# Cleanup must not check out repos or install Node.js
cleanup_steps = cleanup_wf["jobs"]["cleanup"]["steps"]
for step in cleanup_steps:
    uses = step.get("uses", "")
    assert not uses.startswith("actions/checkout"), "cleanup: must not run actions/checkout"
    assert not uses.startswith("actions/setup-node"), "cleanup: must not run actions/setup-node"

# Check pinned rclone version and checksum parity across both workflows
def get_step(steps, step_name):
    for step in steps:
        if step.get("name") == step_name:
            return step
    raise AssertionError(f"Step {step_name!r} not found")

sync_steps = sync_wf["jobs"]["sync"]["steps"]
sync_rclone_step = get_step(sync_steps, "Install checksum-pinned rclone")
cleanup_rclone_step = get_step(cleanup_steps, "Install checksum-pinned rclone")

assert sync_rclone_step["env"]["RCLONE_VERSION"] == cleanup_rclone_step["env"]["RCLONE_VERSION"], \
    "rclone version mismatch between sync and cleanup workflows"
assert sync_rclone_step["env"]["RCLONE_ARCHIVE_SHA256"] == cleanup_rclone_step["env"]["RCLONE_ARCHIVE_SHA256"], \
    "rclone SHA256 mismatch between sync and cleanup workflows"
assert sync_rclone_step["run"] == cleanup_rclone_step["run"], \
    "rclone install script must match across sync and cleanup workflows"
assert re.fullmatch(r"[0-9a-f]{64}", sync_rclone_step["env"]["RCLONE_ARCHIVE_SHA256"]), \
    "rclone SHA256 must be a 64-character lowercase hex digest"

for name, step in (("sync", sync_rclone_step), ("cleanup", cleanup_rclone_step)):
    run_text = step["run"]
    assert "sha256sum --check" in run_text, f"{name}: rclone install must verify SHA256"
    assert "--proto '=https' --tlsv1.2" in run_text, f"{name}: curl must enforce HTTPS TLS 1.2+"
    assert "${WORK_DIR}/bin" in run_text, f"{name}: rclone must install into temporary WORK_DIR/bin"

# Verify scoped env vars, --config /dev/null, and export -n
sync_upload_run = get_step(sync_steps, "Generate context and upload to Google Drive")["run"]
cleanup_delete_run = get_step(cleanup_steps, "Delete context from Google Drive")["run"]

for name, run_text in (("sync", sync_upload_run), ("cleanup", cleanup_delete_run)):
    assert "export -n GDRIVE_RCLONE_TOKEN GDRIVE_FOLDER_ID" in run_text, f"{name}: missing export -n"
    for required_token in (
        "RCLONE_CONFIG_GDRIVE_TYPE=drive",
        "RCLONE_CONFIG_GDRIVE_SCOPE=drive",
        'RCLONE_CONFIG_GDRIVE_TOKEN="$GDRIVE_RCLONE_TOKEN"',
        'RCLONE_CONFIG_GDRIVE_ROOT_FOLDER_ID="$GDRIVE_FOLDER_ID"',
        "--config /dev/null",
    ):
        assert required_token in run_text, f"{name}: missing {required_token!r}"

assert "export -n GDRIVE_RCLONE_TOKEN GDRIVE_FOLDER_ID" in sync_upload_run
assert sync_upload_run.index("export -n GDRIVE_RCLONE_TOKEN GDRIVE_FOLDER_ID") < sync_upload_run.index('$TOOLS/node_modules/.bin/repomix'), \
    "sync: export -n must appear before repomix invocation"
assert "copyto" in sync_upload_run, "sync: must use rclone copyto"
assert "deletefile" in cleanup_delete_run, "cleanup: must use rclone deletefile"

# Verify sanitize_segment is identical across sync and cleanup
fn_re = re.compile(r"sanitize_segment\(\)\s*\{.*?\n\}", re.DOTALL)
sync_fn = fn_re.search(sync_upload_run)
cleanup_fn = fn_re.search(cleanup_delete_run)
assert sync_fn and cleanup_fn, "Both workflows must inline sanitize_segment()"
assert sync_fn.group(0) == cleanup_fn.group(0), "sanitize_segment() must match across sync and cleanup workflows"

# Extract every run: block for bash -n validation
scripts_dir = out_dir / "extracted-steps"
scripts_dir.mkdir(parents=True, exist_ok=True)
for wf_name, steps in (("sync", sync_steps), ("cleanup", cleanup_steps)):
    for idx, step in enumerate(steps):
        if "run" in step:
            script_path = scripts_dir / f"{wf_name}-{idx:02d}.sh"
            script_path.write_text("#!/usr/bin/env bash\n" + step["run"] + "\n", encoding="utf-8")

# Write extracted workflow scripts and sanitize helper for behavioral tests
(out_dir / "install-rclone-step.sh").write_text("#!/usr/bin/env bash\n" + sync_rclone_step["run"] + "\n", encoding="utf-8")
(out_dir / "sync-step.sh").write_text("#!/usr/bin/env bash\n" + sync_upload_run + "\n", encoding="utf-8")
(out_dir / "cleanup-step.sh").write_text("#!/usr/bin/env bash\n" + cleanup_delete_run + "\n", encoding="utf-8")
(out_dir / "sanitize-fn.sh").write_text(
    "#!/usr/bin/env bash\nset -euo pipefail\nshopt -s globasciiranges\nexport LC_ALL=C.UTF-8\n"
    + sync_fn.group(0)
    + '\nsanitize_segment "$1"\n',
    encoding="utf-8",
)
PY
pass "Workflow YAML contracts and legacy gdrive-sync.mjs retention verified"

bash -n "${BASH_SOURCE[0]}"
for step_script in "${TMP_ROOT}/extracted-steps/"*.sh; do
  bash -n "$step_script"
done
pass "bash -n passed on test suite and all extracted workflow step scripts"

# ---------------------------------------------------------------------------
# 2. Sanitization parity against .github/scripts/gdrive-sync.mjs
# ---------------------------------------------------------------------------
chmod +x "${TMP_ROOT}/sanitize-fn.sh"

node - "$LEGACY_SCRIPT" "${TMP_ROOT}/sanitize-fn.sh" <<'JS'
const fs = require('node:fs');
const { execFileSync } = require('node:child_process');

const legacySource = fs.readFileSync(process.argv[2], 'utf8');
const bashSanitizer = process.argv[3];

const match = legacySource.match(/function sanitizeSegment\(value\)\s*\{[\s\S]*?\n\}/);
if (!match) {
  throw new Error('Could not locate sanitizeSegment in gdrive-sync.mjs');
}
const sanitizeSegment = new Function(`${match[0]}; return sanitizeSegment;`)();

const segments = [
  'main',
  'develop',
  'homelab-secrets',
  'oci-control-server',
  'talos-cluster',
  'truenas-infra',
  'release/v1.2.3_rc-1',
  'feat/foo/bar',
  'fix/a--b',
  'a//b',
  'dots..and...slashes///',
  'renovate/actions-checkout-7.x',
  'dependabot/npm_and_yarn/pkg-1.0.0',
  'feat/a b+c@1:2=3',
  'feat/äöü',
  'feat/café-naïve',
  'foo$bar`baz',
  'a*b?c[d]e',
  '-leading',
  'trailing/',
  '/leading',
  'with\\backslash',
  "quote'and\"double",
  'amp&semi;pipe|lt<gt>',
];

for (const seg of segments) {
  const jsOut = sanitizeSegment(seg);
  const shOut = execFileSync(bashSanitizer, [seg], { encoding: 'utf8' });
  if (jsOut !== shOut) {
    throw new Error(`Segment parity mismatch for ${JSON.stringify(seg)}: js=${JSON.stringify(jsOut)} bash=${JSON.stringify(shOut)}`);
  }
}

const pairs = [
  ['homelab-secrets', 'main'],
  ['talos-cluster', 'feat/cnpg/recovery_v1.2'],
  ['oci-control-server', 'fix/a b@c:d'],
  ['truenas-infra', 'feat/café/test'],
];

for (const [repo, branch] of pairs) {
  const jsFile = `${sanitizeSegment(repo)}--${sanitizeSegment(branch)}.md`;
  const shRepo = execFileSync(bashSanitizer, [repo], { encoding: 'utf8' });
  const shBranch = execFileSync(bashSanitizer, [branch], { encoding: 'utf8' });
  const shFile = `${shRepo}--${shBranch}.md`;
  if (jsFile !== shFile) {
    throw new Error(`Filename parity mismatch: js=${jsFile} bash=${shFile}`);
  }
}
JS
pass "Sanitization parity matches .github/scripts/gdrive-sync.mjs across all edge cases"

# ---------------------------------------------------------------------------
# 3. Behavioral offline execution tests with mock repomix and mock rclone
# ---------------------------------------------------------------------------
MOCK_DIR="${TMP_ROOT}/mock"
mkdir -p "${MOCK_DIR}/tools/node_modules/.bin" "${MOCK_DIR}/bin" "${MOCK_DIR}/source"

cat > "${MOCK_DIR}/tools/node_modules/.bin/repomix" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
# Fail if any Drive credential leaked into repomix environment
for forbidden in GDRIVE_RCLONE_TOKEN GDRIVE_FOLDER_ID RCLONE_CONFIG_GDRIVE_TOKEN RCLONE_CONFIG_GDRIVE_ROOT_FOLDER_ID; do
  if [[ -n "${!forbidden+x}" ]]; then
    echo "SECRET LEAKED TO REPOMIX: ${forbidden}" >&2
    exit 99
  fi
done
output=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --output)
      output="$2"
      shift 2
      ;;
    --ignore)
      printf '%s\n' "$2" >> "${MOCK_LOG_DIR}/repomix-ignores.log"
      shift 2
      ;;
    *)
      shift
      ;;
  esac
done
printf '# mock context\n' > "$output"
EOF
chmod +x "${MOCK_DIR}/tools/node_modules/.bin/repomix"

cat > "${MOCK_DIR}/bin/rclone" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
printf 'ARGS=%s\n' "$*" >> "${MOCK_LOG_DIR}/rclone-calls.log"
printf 'TYPE=%s SCOPE=%s TOKEN=%s ROOT=%s\n' \
  "${RCLONE_CONFIG_GDRIVE_TYPE:-}" \
  "${RCLONE_CONFIG_GDRIVE_SCOPE:-}" \
  "${RCLONE_CONFIG_GDRIVE_TOKEN:-}" \
  "${RCLONE_CONFIG_GDRIVE_ROOT_FOLDER_ID:-}" >> "${MOCK_LOG_DIR}/rclone-env.log"
if [[ -n "${MOCK_RCLONE_EXIT:-}" ]]; then
  exit "${MOCK_RCLONE_EXIT}"
fi
EOF
chmod +x "${MOCK_DIR}/bin/rclone"

# 3a. Sync single branch with whitespace-padded secrets and repomix_ignore
LOG_DIR="${TMP_ROOT}/log-sync-single"
mkdir -p "$LOG_DIR"
(
  cd "${MOCK_DIR}/source"
  MOCK_LOG_DIR="$LOG_DIR" \
  HOME="${MOCK_DIR}" \
  TOOLS="${MOCK_DIR}/tools" \
  RCLONE_BIN="${MOCK_DIR}/bin/rclone" \
  GDRIVE_RCLONE_TOKEN=$'  {"access_token":"dummy-token"}  \n' \
  GDRIVE_FOLDER_ID=$'  dummy-folder-id \n' \
  REPO_NAME="talos-cluster" \
  BRANCH_NAME="feat/rclone/test" \
  REPOMIX_IGNORE="docs/*.md" \
  SYNC_ALL_BRANCHES="false" \
  SKIP_RENOVATE="true" \
  INPUT_FILE="${MOCK_DIR}/repo-context.md" \
    bash "${TMP_ROOT}/sync-step.sh" >/dev/null
)
grep -Fxq "ARGS=--config /dev/null copyto --checksum -- ${MOCK_DIR}/repo-context.md gdrive:talos-cluster--feat-rclone-test.md" "${LOG_DIR}/rclone-calls.log" \
  || fail "sync single-branch rclone args mismatch"
grep -Fxq 'TYPE=drive SCOPE=drive TOKEN={"access_token":"dummy-token"} ROOT=dummy-folder-id' "${LOG_DIR}/rclone-env.log" \
  || fail "sync single-branch rclone env mismatch"
grep -Fxq "docs/*.md" "${LOG_DIR}/repomix-ignores.log" \
  || fail "sync single-branch repomix ignore mismatch"
pass "Sync single-branch execution, secret isolation from repomix, and scoped rclone env verified"

# 3b. Sync skips renovate/* when SKIP_RENOVATE=true
LOG_DIR="${TMP_ROOT}/log-sync-skip-renovate"
mkdir -p "$LOG_DIR"
(
  cd "${MOCK_DIR}/source"
  MOCK_LOG_DIR="$LOG_DIR" \
  HOME="${MOCK_DIR}" \
  TOOLS="${MOCK_DIR}/tools" \
  RCLONE_BIN="${MOCK_DIR}/bin/rclone" \
  GDRIVE_RCLONE_TOKEN='{"access_token":"dummy"}' \
  GDRIVE_FOLDER_ID='dummy-folder' \
  REPO_NAME="talos-cluster" \
  BRANCH_NAME="renovate/node-26.x" \
  REPOMIX_IGNORE="" \
  SYNC_ALL_BRANCHES="false" \
  SKIP_RENOVATE="true" \
  INPUT_FILE="${MOCK_DIR}/repo-context.md" \
    bash "${TMP_ROOT}/sync-step.sh" >/dev/null
)
[[ ! -f "${LOG_DIR}/rclone-calls.log" ]] || fail "sync should skip renovate/* branch when SKIP_RENOVATE=true"
pass "Sync skips renovate/* branches when SKIP_RENOVATE=true"

# 3b-ii. Sync uploads renovate/* when SKIP_RENOVATE=false
LOG_DIR="${TMP_ROOT}/log-sync-include-renovate"
mkdir -p "$LOG_DIR"
(
  cd "${MOCK_DIR}/source"
  MOCK_LOG_DIR="$LOG_DIR" \
  HOME="${MOCK_DIR}" \
  TOOLS="${MOCK_DIR}/tools" \
  RCLONE_BIN="${MOCK_DIR}/bin/rclone" \
  GDRIVE_RCLONE_TOKEN='{"access_token":"dummy"}' \
  GDRIVE_FOLDER_ID='dummy-folder' \
  REPO_NAME="talos-cluster" \
  BRANCH_NAME="renovate/node-26.x" \
  REPOMIX_IGNORE="" \
  SYNC_ALL_BRANCHES="false" \
  SKIP_RENOVATE="false" \
  INPUT_FILE="${MOCK_DIR}/repo-context.md" \
    bash "${TMP_ROOT}/sync-step.sh" >/dev/null
)
grep -Fxq "ARGS=--config /dev/null copyto --checksum -- ${MOCK_DIR}/repo-context.md gdrive:talos-cluster--renovate-node-26.x.md" "${LOG_DIR}/rclone-calls.log" \
  || fail "sync should upload renovate/* branch when SKIP_RENOVATE=false"
pass "Sync uploads renovate/* branches when SKIP_RENOVATE=false"

# 3c. Sync all remote branches (local synthetic git repo)
GIT_ORIGIN="${TMP_ROOT}/origin.git"
GIT_WORK="${TMP_ROOT}/work-clone"
git init --bare -q "$GIT_ORIGIN"
git init -q -b main "$GIT_WORK"
git -C "$GIT_WORK" config user.email "test@example.invalid"
git -C "$GIT_WORK" config user.name "Test"
printf 'hello\n' > "${GIT_WORK}/README.md"
git -C "$GIT_WORK" add README.md
git -C "$GIT_WORK" commit -q -m "init"
git -C "$GIT_WORK" remote add origin "$GIT_ORIGIN"
git -C "$GIT_WORK" push -q origin main
git -C "$GIT_WORK" checkout -q -b "feat/nested/branch"
git -C "$GIT_WORK" commit -q --allow-empty -m "feat"
git -C "$GIT_WORK" push -q origin "feat/nested/branch"
git -C "$GIT_WORK" checkout -q -b "renovate/test-1.x"
git -C "$GIT_WORK" commit -q --allow-empty -m "renovate"
git -C "$GIT_WORK" push -q origin "renovate/test-1.x"
git -C "$GIT_WORK" fetch -q origin

LOG_DIR="${TMP_ROOT}/log-sync-all"
mkdir -p "$LOG_DIR"
(
  cd "$GIT_WORK"
  MOCK_LOG_DIR="$LOG_DIR" \
  HOME="${MOCK_DIR}" \
  TOOLS="${MOCK_DIR}/tools" \
  RCLONE_BIN="${MOCK_DIR}/bin/rclone" \
  GDRIVE_RCLONE_TOKEN='{"access_token":"dummy"}' \
  GDRIVE_FOLDER_ID='dummy-folder' \
  REPO_NAME="homelab-secrets" \
  BRANCH_NAME="main" \
  REPOMIX_IGNORE="" \
  SYNC_ALL_BRANCHES="true" \
  SKIP_RENOVATE="true" \
  INPUT_FILE="${MOCK_DIR}/repo-context.md" \
    bash "${TMP_ROOT}/sync-step.sh" >/dev/null
)
[[ "$(wc -l < "${LOG_DIR}/rclone-calls.log")" -eq 2 ]] || fail "sync_all_branches should upload exactly 2 non-renovate branches"
grep -Fxq "ARGS=--config /dev/null copyto --checksum -- ${MOCK_DIR}/repo-context.md gdrive:homelab-secrets--main.md" "${LOG_DIR}/rclone-calls.log" \
  || fail "sync_all_branches missing main upload"
grep -Fxq "ARGS=--config /dev/null copyto --checksum -- ${MOCK_DIR}/repo-context.md gdrive:homelab-secrets--feat-nested-branch.md" "${LOG_DIR}/rclone-calls.log" \
  || fail "sync_all_branches missing feat/nested/branch upload"
pass "Sync all-branches backfill skips renovate/* and sanitizes branch filenames"

# 3d. Sync fails cleanly on blank secret without leaking values
set +e
err_out="$(
  cd "${MOCK_DIR}/source"
  MOCK_LOG_DIR="$LOG_DIR" \
  HOME="${MOCK_DIR}" \
  TOOLS="${MOCK_DIR}/tools" \
  RCLONE_BIN="${MOCK_DIR}/bin/rclone" \
  GDRIVE_RCLONE_TOKEN="   " \
  GDRIVE_FOLDER_ID="dummy-folder" \
  REPO_NAME="talos-cluster" \
  BRANCH_NAME="main" \
  REPOMIX_IGNORE="" \
  SYNC_ALL_BRANCHES="false" \
  SKIP_RENOVATE="true" \
  INPUT_FILE="${MOCK_DIR}/repo-context.md" \
    bash "${TMP_ROOT}/sync-step.sh" 2>&1
)"
rc=$?
set -e
[[ "$rc" -ne 0 ]] || fail "sync must fail on empty GDRIVE_RCLONE_TOKEN"
[[ "$err_out" == *"Missing required secret: GDRIVE_RCLONE_TOKEN"* ]] || fail "unexpected error output: $err_out"
pass "Sync rejects empty required secret cleanly"

# 3e. Cleanup exit 0 (deleted)
LOG_DIR="${TMP_ROOT}/log-cleanup-ok"
mkdir -p "$LOG_DIR"
out="$(
  MOCK_LOG_DIR="$LOG_DIR" \
  HOME="${MOCK_DIR}" \
  RCLONE_BIN="${MOCK_DIR}/bin/rclone" \
  GDRIVE_RCLONE_TOKEN='{"access_token":"dummy-token"}' \
  GDRIVE_FOLDER_ID='dummy-folder-id' \
  REPO_NAME="oci-control-server" \
  BRANCH_NAME="fix/some/branch" \
    bash "${TMP_ROOT}/cleanup-step.sh"
)"
grep -Fxq "ARGS=--config /dev/null deletefile --retries 1 -- gdrive:oci-control-server--fix-some-branch.md" "${LOG_DIR}/rclone-calls.log" \
  || fail "cleanup rclone args mismatch"
grep -Fxq 'TYPE=drive SCOPE=drive TOKEN={"access_token":"dummy-token"} ROOT=dummy-folder-id' "${LOG_DIR}/rclone-env.log" \
  || fail "cleanup rclone env mismatch"
[[ "$out" == *"Deleted Google Drive file: oci-control-server--fix-some-branch.md"* ]] || fail "unexpected cleanup stdout: $out"
pass "Cleanup deletefile success (exit 0) verified"

# 3f. Cleanup exit 4 (absent file ignored)
LOG_DIR="${TMP_ROOT}/log-cleanup-absent"
mkdir -p "$LOG_DIR"
out="$(
  MOCK_LOG_DIR="$LOG_DIR" \
  MOCK_RCLONE_EXIT=4 \
  HOME="${MOCK_DIR}" \
  RCLONE_BIN="${MOCK_DIR}/bin/rclone" \
  GDRIVE_RCLONE_TOKEN='{"access_token":"dummy-token"}' \
  GDRIVE_FOLDER_ID='dummy-folder-id' \
  REPO_NAME="oci-control-server" \
  BRANCH_NAME="fix/missing-branch" \
    bash "${TMP_ROOT}/cleanup-step.sh"
)"
[[ "$out" == *"Google Drive file already absent: oci-control-server--fix-missing-branch.md"* ]] || fail "unexpected absent stdout: $out"
pass "Cleanup ignores absent file (rclone exit 4)"

# 3g. Cleanup propagates non-4 errors (e.g. exit 1 auth failure, exit 3 missing root dir)
for code in 1 3 7; do
  LOG_DIR="${TMP_ROOT}/log-cleanup-err-${code}"
  mkdir -p "$LOG_DIR"
  set +e
  MOCK_LOG_DIR="$LOG_DIR" \
  MOCK_RCLONE_EXIT="$code" \
  HOME="${MOCK_DIR}" \
  RCLONE_BIN="${MOCK_DIR}/bin/rclone" \
  GDRIVE_RCLONE_TOKEN='{"access_token":"dummy-token"}' \
  GDRIVE_FOLDER_ID='dummy-folder-id' \
  REPO_NAME="oci-control-server" \
  BRANCH_NAME="fix/error-branch" \
    bash "${TMP_ROOT}/cleanup-step.sh" >/dev/null 2>&1
  rc=$?
  set -e
  [[ "$rc" -eq "$code" ]] || fail "cleanup should propagate exit code ${code}, got ${rc}"
done
pass "Cleanup propagates non-4 rclone errors (exit codes 1, 3, 7)"

# 3h. Offline verification of the checksum-pinned rclone install step
INSTALL_FIXTURE="${TMP_ROOT}/install-fixture"
mkdir -p "${INSTALL_FIXTURE}/mock-path" "${INSTALL_FIXTURE}/work-ok/bin" "${INSTALL_FIXTURE}/work-bad/bin"
python3 - "${INSTALL_FIXTURE}/fake-rclone.zip" <<'PY'
import sys, zipfile
with zipfile.ZipFile(sys.argv[1], "w") as zf:
    zf.writestr("rclone-v9.9.9-linux-amd64/rclone", "#!/usr/bin/env bash\necho fake-rclone-ok\n")
PY
FAKE_SHA256="$(sha256sum "${INSTALL_FIXTURE}/fake-rclone.zip" | awk '{print $1}')"

cat > "${INSTALL_FIXTURE}/mock-path/curl" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
out=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --output)
      out="$2"
      shift 2
      ;;
    *)
      shift
      ;;
  esac
done
cp "$FAKE_RCLONE_ZIP" "$out"
EOF
chmod +x "${INSTALL_FIXTURE}/mock-path/curl"

PATH="${INSTALL_FIXTURE}/mock-path:${PATH}" \
FAKE_RCLONE_ZIP="${INSTALL_FIXTURE}/fake-rclone.zip" \
WORK_DIR="${INSTALL_FIXTURE}/work-ok" \
RCLONE_VERSION="v9.9.9" \
RCLONE_ARCHIVE_SHA256="$FAKE_SHA256" \
  bash "${TMP_ROOT}/install-rclone-step.sh"
[[ -x "${INSTALL_FIXTURE}/work-ok/bin/rclone" ]] || fail "install step did not extract executable rclone binary"
[[ ! -e "${INSTALL_FIXTURE}/work-ok/rclone-v9.9.9-linux-amd64.zip" ]] || fail "install step did not remove archive after extraction"
[[ "$("${INSTALL_FIXTURE}/work-ok/bin/rclone")" == "fake-rclone-ok" ]] || fail "extracted rclone binary did not execute"

set +e
PATH="${INSTALL_FIXTURE}/mock-path:${PATH}" \
FAKE_RCLONE_ZIP="${INSTALL_FIXTURE}/fake-rclone.zip" \
WORK_DIR="${INSTALL_FIXTURE}/work-bad" \
RCLONE_VERSION="v9.9.9" \
RCLONE_ARCHIVE_SHA256="0000000000000000000000000000000000000000000000000000000000000000" \
  bash "${TMP_ROOT}/install-rclone-step.sh" >/dev/null 2>&1
rc=$?
set -e
[[ "$rc" -ne 0 ]] || fail "install step must fail when SHA256 mismatches"
[[ ! -e "${INSTALL_FIXTURE}/work-bad/bin/rclone" ]] || fail "install step must not extract binary on SHA256 mismatch"
pass "Install step SHA256 verification (valid pass + tampered fail) verified offline"

# ---------------------------------------------------------------------------
# 4. Local-backend real rclone smoke test (strictly offline, no Google Drive)
# ---------------------------------------------------------------------------
if command -v rclone >/dev/null 2>&1; then
  LOCAL_REMOTE="${TMP_ROOT}/local-remote"
  mkdir -p "$LOCAL_REMOTE"
  printf 'v1\n' > "${TMP_ROOT}/ctx.md"
  touch -d '2026-01-01 00:00:00Z' "${TMP_ROOT}/ctx.md"

  RCLONE_CONFIG_LOCALTEST_TYPE=local \
    rclone --config /dev/null copyto --checksum -- "${TMP_ROOT}/ctx.md" "localtest:${LOCAL_REMOTE}/repo--main.md"
  [[ "$(cat "${LOCAL_REMOTE}/repo--main.md")" == "v1" ]] || fail "local rclone copyto create failed"

  # Same byte length and mtime, different content -> --checksum must update
  printf 'v2\n' > "${TMP_ROOT}/ctx.md"
  touch -d '2026-01-01 00:00:00Z' "${TMP_ROOT}/ctx.md"
  RCLONE_CONFIG_LOCALTEST_TYPE=local \
    rclone --config /dev/null copyto --checksum -- "${TMP_ROOT}/ctx.md" "localtest:${LOCAL_REMOTE}/repo--main.md"
  [[ "$(cat "${LOCAL_REMOTE}/repo--main.md")" == "v2" ]] || fail "local rclone copyto --checksum update failed"

  RCLONE_CONFIG_LOCALTEST_TYPE=local \
    rclone --config /dev/null deletefile --retries 1 -- "localtest:${LOCAL_REMOTE}/repo--main.md"
  [[ ! -e "${LOCAL_REMOTE}/repo--main.md" ]] || fail "local rclone deletefile did not remove file"

  set +e
  RCLONE_CONFIG_LOCALTEST_TYPE=local \
    rclone --config /dev/null deletefile --retries 1 -- "localtest:${LOCAL_REMOTE}/repo--main.md" 2>/dev/null
  rc=$?
  set -e
  [[ "$rc" -eq 4 ]] || fail "local rclone deletefile absent file expected exit 4, got ${rc}"
  pass "Local-backend rclone copyto --checksum and deletefile (exit 0 / exit 4) verified"
fi

# ---------------------------------------------------------------------------
# 5. actionlint and git diff --check
# ---------------------------------------------------------------------------
if command -v actionlint >/dev/null 2>&1; then
  (cd "$REPO_ROOT" && actionlint)
  pass "actionlint passed"
fi

if git -C "$REPO_ROOT" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
  git -C "$REPO_ROOT" diff --check
  pass "git diff --check passed"
fi

echo "ALL OFFLINE CHECKS PASSED"
