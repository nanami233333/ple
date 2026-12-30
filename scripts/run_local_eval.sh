#!/usr/bin/env bash
set -euo pipefail

# Turnkey local evaluation runner for pi-helium-guard on PLEBench.
# Lives in nanami233333/ple so nanami233333/pi-helium-guard's harness.tree stays clean.

PLE_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
HARNESS_DIR="${HARNESS_DIR:-$(cd "$PLE_ROOT/.." && pwd)/pi-helium-guard}"
HARNESS_REPO_URL="${HARNESS_REPO_URL:-https://github.com/nanami233333/pi-helium-guard.git}"
ENV_FILE="${ENV_FILE:-$PLE_ROOT/local.env}"
RUNS_DIR="$PLE_ROOT/runs"
REPORTS_DIR="$PLE_ROOT/eval_reports"
PROXY_PORT="${MODEL_PROXY_PORT:-4000}"
PROXY_URL="http://127.0.0.1:${PROXY_PORT}"
PROXY_PID_FILE="$RUNS_DIR/model_proxy.pid"
PROXY_LOG_FILE="$RUNS_DIR/model_proxy.log"
DEFAULT_PROJECT="gen-lang-client-0022982255"
PILOT_TASKS="roof-deck-design,foundation-strategy,fire-test-validation-memo,solar-witness-test-package"
BENCH_TASKS="${BENCH_TASKS:-$PILOT_TASKS}"
HARBOR_VERSION="0.20.0"

export PATH="$HOME/.local/bin:$PATH"

log() {
  printf '[run_local_eval] %s\n' "$*"
}

warn() {
  printf '[run_local_eval] WARNING: %s\n' "$*" >&2
}

die() {
  printf '[run_local_eval] ERROR: %s\n' "$*" >&2
  exit 1
}

require_cmd() {
  local cmd="$1"
  command -v "$cmd" >/dev/null 2>&1 || die "Missing required command: $cmd"
}

gce_metadata_adc_ok() {
  python3 - <<'PY' >/dev/null 2>&1
import urllib.request
req = urllib.request.Request(
    "http://metadata.google.internal/computeMetadata/v1/instance/service-accounts/default/token",
    headers={"Metadata-Flavor": "Google"},
)
with urllib.request.urlopen(req, timeout=2) as resp:
    assert resp.status == 200
PY
}

check_prereqs() {
  for cmd in docker uv git python3; do
    require_cmd "$cmd"
  done
  if ! gce_metadata_adc_ok; then
    require_cmd gcloud
  fi
  docker info >/dev/null 2>&1 || die "Docker daemon is not running."

  local cpus mem_bytes mem_gib
  cpus="$(docker info --format '{{.NCPU}}' 2>/dev/null || echo 0)"
  mem_bytes="$(docker info --format '{{.MemTotal}}' 2>/dev/null || echo 0)"
  mem_gib="$(python3 -c 'import sys; b=int(sys.argv[1] or 0); print(f"{b/(1024**3):.2f}")' "$mem_bytes")"
  log "Docker resources detected: ${cpus} CPU(s), ${mem_gib} GiB RAM"
  if [[ "$cpus" -lt 6 ]]; then
    warn "Detected < 6 Docker CPUs (${cpus}). PLEBench world tasks expect >= 6 CPUs."
  fi
  if python3 -c 'import sys; sys.exit(0 if float(sys.argv[1]) >= 15.5 else 1)' "$mem_gib"; then
    :
  else
    warn "Detected < 15.5 GiB Docker RAM (${mem_gib} GiB). Full dev world tasks expect >= 16.25 GB."
  fi

  local installed_harbor=""
  if command -v harbor >/dev/null 2>&1; then
    installed_harbor="$(harbor --version 2>/dev/null | awk '{print $NF}' | tr -d '\r' || true)"
  fi
  if [[ "$installed_harbor" != "$HARBOR_VERSION" ]]; then
    log "Installing harbor==${HARBOR_VERSION} with websockets via uv tool..."
    uv tool install --force "harbor==${HARBOR_VERSION}" --with websockets
  else
    log "harbor ${HARBOR_VERSION} already installed."
  fi
}

ensure_harness_repo() {
  if [[ ! -d "$HARNESS_DIR/.git" ]]; then
    log "Cloning ${HARNESS_REPO_URL} into ${HARNESS_DIR}..."
    git clone "$HARNESS_REPO_URL" "$HARNESS_DIR"
  else
    log "Using harness repo at ${HARNESS_DIR}"
    if [[ "${SKIP_GIT_PULL:-0}" == "1" ]]; then
      log "SKIP_GIT_PULL=1; keeping local HEAD."
    elif [[ -z "$(git -C "$HARNESS_DIR" status --porcelain)" ]]; then
      git -C "$HARNESS_DIR" pull --ff-only origin main || warn "Could not fast-forward ${HARNESS_DIR}; continuing with local HEAD."
    else
      warn "${HARNESS_DIR} has uncommitted changes; skipping git pull."
    fi
  fi
  git -C "$HARNESS_DIR" config core.symlinks true
  git -C "$HARNESS_DIR" config core.autocrlf input
}

ensure_local_env() {
  local caller_hf_token="${HF_TOKEN:-${HF_TOKEN2:-}}"
  local caller_vertex_project="${VERTEXAI_PROJECT:-}"
  local caller_judge_model="${JUDGE_MODEL:-}"

  if [[ ! -f "$ENV_FILE" ]]; then
    local generated_key
    generated_key="$(python3 -c 'import secrets; print(secrets.token_hex(24))')"
    umask 077
    {
      printf 'MODEL_PROXY_URL=http://localhost:%s\n' "$PROXY_PORT"
      printf 'MODEL_PROXY_KEY=%s\n' "$generated_key"
      printf 'JUDGE_MODEL=%s\n' "${caller_judge_model:-gemini-helium}"
      if [[ -n "$caller_hf_token" ]]; then
        printf 'HF_TOKEN=%s\n' "$caller_hf_token"
      fi
    } > "$ENV_FILE"
    chmod 600 "$ENV_FILE"
    log "Created ${ENV_FILE} (mode 600)."
  fi

  set -a
  # shellcheck disable=SC1090
  source "$ENV_FILE"
  set +a

  if [[ -n "$caller_hf_token" ]]; then
    export HF_TOKEN="$caller_hf_token"
  elif [[ -n "${HF_TOKEN:-}" ]]; then
    export HF_TOKEN
  elif [[ -n "${HF_TOKEN2:-}" ]]; then
    export HF_TOKEN="$HF_TOKEN2"
  fi

  export VERTEXAI_PROJECT="${caller_vertex_project:-${VERTEXAI_PROJECT:-$DEFAULT_PROJECT}}"
  export JUDGE_MODEL="${caller_judge_model:-${JUDGE_MODEL:-gemini-helium}}"
  export MODEL_PROXY_URL="${MODEL_PROXY_URL:-http://localhost:${PROXY_PORT}}"
  : "${MODEL_PROXY_KEY:?MODEL_PROXY_KEY missing in ${ENV_FILE}}"
}

check_gcp_adc() {
  if gce_metadata_adc_ok; then
    log "GCP metadata server ADC verified (VERTEXAI_PROJECT=${VERTEXAI_PROJECT})."
    return 0
  fi
  if ! gcloud auth application-default print-access-token >/dev/null 2>&1; then
    die "GCP Application Default Credentials not configured. Run:
  gcloud auth application-default login
  gcloud auth application-default set-quota-project ${VERTEXAI_PROJECT}"
  fi
  log "GCP ADC verified (VERTEXAI_PROJECT=${VERTEXAI_PROJECT})."
}

proxy_alive() {
  python3 - "$PROXY_PORT" <<'PY' >/dev/null 2>&1
import socket, sys
port = int(sys.argv[1])
with socket.create_connection(("127.0.0.1", port), timeout=2):
    pass
PY
}

ensure_proxy() {
  mkdir -p "$RUNS_DIR"
  if proxy_alive; then
    log "Model proxy already listening on 127.0.0.1:${PROXY_PORT}."
  else
    log "Starting kit/model_proxy/start.sh on port ${PROXY_PORT} (log: ${PROXY_LOG_FILE})..."
    MODEL_PROXY_HOST="${MODEL_PROXY_HOST:-0.0.0.0}" MODEL_PROXY_PORT="$PROXY_PORT" \
      nohup "$PLE_ROOT/kit/model_proxy/start.sh" > "$PROXY_LOG_FILE" 2>&1 < /dev/null &
    local pid=$!
    echo "$pid" > "$PROXY_PID_FILE"
    local waited=0
    until proxy_alive; do
      if ! kill -0 "$pid" >/dev/null 2>&1; then
        tail -n 30 "$PROXY_LOG_FILE" >&2 || true
        die "Model proxy exited before binding port ${PROXY_PORT}."
      fi
      sleep 2
      waited=$((waited + 2))
      if [[ "$waited" -ge 120 ]]; then
        tail -n 30 "$PROXY_LOG_FILE" >&2 || true
        die "Timed out waiting for model proxy on port ${PROXY_PORT}."
      fi
    done
    log "Model proxy started (PID ${pid})."
  fi

  log "Running 1-token smoke test against ${PROXY_URL}/v1/chat/completions (gemini-helium)..."
  python3 - "$PROXY_URL" <<'PY'
import json, os, sys, urllib.request
url = sys.argv[1].rstrip("/") + "/v1/chat/completions"
key = os.environ["MODEL_PROXY_KEY"]
payload = json.dumps({
    "model": "gemini-helium",
    "messages": [{"role": "user", "content": "ok"}],
    "max_tokens": 16,
}).encode("utf-8")
req = urllib.request.Request(
    url,
    data=payload,
    headers={
        "Content-Type": "application/json",
        "Authorization": f"Bearer {key}",
    },
    method="POST",
)
try:
    with urllib.request.urlopen(req, timeout=90) as resp:
        status = resp.status
        body = resp.read().decode("utf-8", "replace")
except Exception as exc:
    sys.stderr.write(f"Smoke test failed: {exc}\n")
    sys.exit(1)
if status != 200:
    sys.stderr.write(f"Smoke test returned HTTP {status}: {body[:300]}\n")
    sys.exit(1)
data = json.loads(body)
if not data.get("choices"):
    sys.stderr.write(f"Smoke test returned no choices: {body[:300]}\n")
    sys.exit(1)
print("Smoke test HTTP 200 ok.")
PY

  check_docker_bridge
}

check_docker_bridge() {
  local probe_host="host.docker.internal"
  local extra_args=()
  if [[ "$(uname -s)" == "Linux" ]]; then
    local bridge_ip
    bridge_ip="$(docker network inspect bridge --format '{{range .IPAM.Config}}{{.Gateway}}{{end}}' 2>/dev/null || true)"
    if [[ -n "$bridge_ip" ]]; then
      probe_host="$bridge_ip"
    else
      extra_args=(--add-host=host.docker.internal:host-gateway)
    fi
  fi

  local probe_image="python:3.12-slim"
  if ! docker image inspect "$probe_image" >/dev/null 2>&1; then
    probe_image="alpine:latest"
  fi
  if docker image inspect "$probe_image" >/dev/null 2>&1; then
    local ok=0
    if [[ "$probe_image" == python:* ]]; then
      if docker run --rm "${extra_args[@]}" "$probe_image" python3 -c \
        "import socket; s=socket.create_connection(('${probe_host}', ${PROXY_PORT}), 5); s.close()" >/dev/null 2>&1; then
        ok=1
      fi
    else
      if docker run --rm "${extra_args[@]}" "$probe_image" sh -c \
        "nc -z -w 5 '${probe_host}' ${PROXY_PORT} || wget -qO- -T 5 'http://${probe_host}:${PROXY_PORT}/health/liveliness' >/dev/null" >/dev/null 2>&1; then
        ok=1
      fi
    fi
    if [[ "$ok" -eq 1 ]]; then
      log "Docker -> host proxy connectivity verified (${probe_host}:${PROXY_PORT})."
    else
      warn "Docker container could not reach ${probe_host}:${PROXY_PORT}."
      if [[ "$(uname -s)" == "Linux" ]]; then
        warn "On Linux with ufw/firewalld, allow Docker bridge access, e.g.:"
        warn "  sudo ufw allow in on docker0 to any port ${PROXY_PORT} proto tcp"
      fi
    fi
  else
    log "Skipping Docker bridge probe (no cached alpine/python:3.12-slim image yet; eval/run.py will verify)."
  fi
}

ensure_ready() {
  check_prereqs
  ensure_harness_repo
  ensure_local_env
  check_gcp_adc
  ensure_proxy
}

export_sanitized_report() {
  local run_dir="$1"
  local report_dir="$2"
  [[ -d "$run_dir" ]] || { warn "Run directory not found for report export: $run_dir"; return 0; }
  rm -rf "$report_dir"
  mkdir -p "$report_dir"

  python3 - "$run_dir" "$report_dir" <<'PY'
import os, pathlib, re, sys

run_dir = pathlib.Path(sys.argv[1])
report_dir = pathlib.Path(sys.argv[2])

secret_env_names = (
    "MODEL_PROXY_KEY",
    "HF_TOKEN",
    "HF_TOKEN2",
    "JUDGE_API_KEY",
    "OPENAI_API_KEY",
    "ANTHROPIC_API_KEY",
    "GEMINI_API_KEY",
    "MODEL_API_KEY",
)
literal_secrets = [
    val for name in secret_env_names
    if (val := os.environ.get(name, "")) and len(val) >= 8
]

regex_subs = [
    (re.compile(r"hf_[A-Za-z0-9]{20,}"), "<REDACTED_HF_TOKEN>"),
    (re.compile(r"AIza[0-9A-Za-z_-]{30,}"), "<REDACTED_GOOGLE_KEY>"),
    (re.compile(r"ya29\.[0-9A-Za-z._-]+"), "<REDACTED_OAUTH_TOKEN>"),
    (re.compile(r"sk-[A-Za-z0-9_-]{20,}"), "<REDACTED_API_KEY>"),
    (re.compile(r"(?i)(authorization\s*[:=]\s*bearer\s+)\S+"), r"\1<REDACTED>"),
    (re.compile(r"(?i)\b((?:MODEL_PROXY_KEY|HF_TOKEN2?|JUDGE_API_KEY|OPENAI_API_KEY|ANTHROPIC_API_KEY|GEMINI_API_KEY|MODEL_API_KEY)\s*=\s*)\S+"), r"\1<REDACTED>"),
    (re.compile(r"\bMODEL_PROXY_KEY\b"), "<PROXY_KEY_VAR>"),
]

def sanitize(text: str) -> str:
    for secret in literal_secrets:
        text = text.replace(secret, "<REDACTED_SECRET>")
    for pat, repl in regex_subs:
        text = pat.sub(repl, text)
    return text

def copy_sanitized(src: pathlib.Path, dst: pathlib.Path, tail_lines: int | None = None) -> None:
    if not src.is_file():
        return
    dst.parent.mkdir(parents=True, exist_ok=True)
    text = src.read_text(encoding="utf-8", errors="replace")
    if tail_lines is not None:
        lines = text.splitlines()
        text = "\n".join(lines[-tail_lines:]) + ("\n" if lines else "")
    dst.write_text(sanitize(text), encoding="utf-8")

for name in ("results.json", "export.json"):
    copy_sanitized(run_dir / name, report_dir / name)

for attempt_dir in sorted(run_dir.glob("attempt*")):
    if not attempt_dir.is_dir():
        continue
    jobs_dir = attempt_dir / "jobs"
    if not jobs_dir.is_dir():
        continue
    for trial_dir in sorted(jobs_dir.glob("*/*")):
        if not trial_dir.is_dir() or not (trial_dir / "result.json").is_file():
            continue
        rel = pathlib.Path(attempt_dir.name) / trial_dir.name
        copy_sanitized(trial_dir / "result.json", report_dir / rel / "result.json")
        copy_sanitized(trial_dir / "verifier" / "grade.json", report_dir / rel / "verifier" / "grade.json")
        copy_sanitized(trial_dir / "verifier" / "test-stdout.txt", report_dir / rel / "verifier" / "test-stdout.txt", tail_lines=200)
        copy_sanitized(trial_dir / "verifier" / "GRADER_FAILED.txt", report_dir / rel / "verifier" / "GRADER_FAILED.txt", tail_lines=200)

print(f"Exported sanitized report to {report_dir}")
PY
}

prepare_temp_harness() {
  local dest="$1"
  rm -rf "$dest"
  mkdir -p "$dest"
  python3 - "$HARNESS_DIR" "$dest" <<'PY'
import pathlib, shutil, sys
src = pathlib.Path(sys.argv[1])
dst = pathlib.Path(sys.argv[2])
skip = {".git", "artifacts", "runs", "__pycache__", "node_modules"}
for item in src.iterdir():
    if item.name in skip:
        continue
    target = dst / item.name
    if item.is_dir():
        shutil.copytree(item, target, symlinks=True, ignore=shutil.ignore_patterns("__pycache__", "node_modules", ".git"))
    else:
        shutil.copy2(item, target, follow_symlinks=False)
PY
}

cmd_check() {
  ensure_ready
  log "Running kit check --cancel-test on ${HARNESS_DIR}..."
  (cd "$PLE_ROOT" && uv run python -m kit check "$HARNESS_DIR" --env-file "$ENV_FILE" --cancel-test)
}

cmd_pilot() {
  ensure_ready
  local out_dir="$RUNS_DIR/pilot-4tasks"
  log "Running 4-task pilot: ${PILOT_TASKS}"
  (cd "$PLE_ROOT" && uv run python eval/run.py "$HARNESS_DIR" \
    --env-file "$ENV_FILE" \
    --trials "${TRIALS:-1}" \
    --tasks "$PILOT_TASKS" \
    --out "$out_dir") || warn "eval/run.py exited non-zero; exporting report anyway."
  export_sanitized_report "$out_dir" "$REPORTS_DIR/pilot-4tasks"
}

cmd_remaining() {
  ensure_ready
  local missing_csv
  missing_csv="$(cd "$PLE_ROOT" && uv run python - "$HARNESS_DIR" "$PLE_ROOT/eval/dev_set.yaml" <<'PY'
import json, pathlib, sys
sys.path.insert(0, str(pathlib.Path.cwd()))
from kit import artifacts

harness_dir = pathlib.Path(sys.argv[1])
dev_set_path = pathlib.Path(sys.argv[2])
dev_tasks = list(artifacts.load_dev_set(dev_set_path).keys())

entries = artifacts.worktree_entries(harness_dir)
current_tree = artifacts.harness_tree(entries) if entries is not None else None
manifest_path = harness_dir / "artifacts" / "manifest.json"
manifest = {}
if manifest_path.is_file():
    try:
        manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
    except ValueError:
        manifest = {}

tasks_meta = manifest.get("tasks") if isinstance(manifest, dict) else {}
if not isinstance(tasks_meta, dict):
    tasks_meta = {}

review_ok = set()
try:
    rep = artifacts.review_directory(harness_dir, dev_file=dev_set_path)
    for tid, info in rep.tasks.items():
        if info.status == artifacts.OK:
            review_ok.add(tid)
except Exception:
    review_ok = set()

missing = []
for tid in dev_tasks:
    rec = tasks_meta.get(tid) or {}
    rec_tree = rec.get("tree")
    art_dir = harness_dir / "artifacts" / tid
    tree_matches = (current_tree is None) or (rec_tree == current_tree)
    has_dir = art_dir.is_dir()
    ok_status = (tid in review_ok)
    if not (has_dir and tree_matches and ok_status):
        missing.append(tid)

print(",".join(missing))
PY
)"
  if [[ -z "$missing_csv" ]]; then
    log "All 29 dev tasks are already present and match the current harness tree."
    return 0
  fi
  log "Running remaining dev tasks: ${missing_csv}"
  local out_dir="$RUNS_DIR/remaining-dev"
  (cd "$PLE_ROOT" && uv run python eval/run.py "$HARNESS_DIR" \
    --env-file "$ENV_FILE" \
    --trials "${TRIALS:-1}" \
    --tasks "$missing_csv" \
    --out "$out_dir") || warn "eval/run.py exited non-zero; exporting report anyway."
  export_sanitized_report "$out_dir" "$REPORTS_DIR/remaining-dev"
}

cmd_full() {
  ensure_ready
  local out_dir="$RUNS_DIR/full-29tasks"
  log "Running all 29 dev tasks..."
  (cd "$PLE_ROOT" && uv run python eval/run.py "$HARNESS_DIR" \
    --env-file "$ENV_FILE" \
    --trials "${TRIALS:-1}" \
    --out "$out_dir") || warn "eval/run.py exited non-zero; exporting report anyway."
  export_sanitized_report "$out_dir" "$REPORTS_DIR/full-29tasks"
}

_TMP_CLEANUP_DIR=""
cleanup_tmp_dir() {
  if [[ -n "${_TMP_CLEANUP_DIR:-}" && -d "${_TMP_CLEANUP_DIR:-}" ]]; then
    rm -rf "$_TMP_CLEANUP_DIR"
  fi
  _TMP_CLEANUP_DIR=""
}

cmd_cross_model() {
  local model_id="${1:-gpt-oss-120b}"
  [[ "$model_id" =~ ^[A-Za-z0-9._-]+$ ]] || die "Invalid MODEL_ID: $model_id"
  ensure_ready
  _TMP_CLEANUP_DIR="/tmp/pi-helium-guard-xmodel-${model_id}"
  trap cleanup_tmp_dir EXIT RETURN
  prepare_temp_harness "$_TMP_CLEANUP_DIR"
  python3 - "$_TMP_CLEANUP_DIR/submission.yaml" "$model_id" <<'PY'
import pathlib, re, sys
p = pathlib.Path(sys.argv[1])
model_id = sys.argv[2]
text = p.read_text(encoding="utf-8")
new_text, count = re.subn(r"(?m)^model_api:\s*.*$", f"model_api: google-cloud/{model_id}", text, count=1)
if count != 1:
    sys.exit("Could not rewrite model_api in submission.yaml")
p.write_text(new_text, encoding="utf-8")
PY
  local out_dir="$RUNS_DIR/xmodel-${model_id}"
  log "Running cross-model benchmark (${model_id}) on tasks: ${BENCH_TASKS}"
  (cd "$PLE_ROOT" && uv run python eval/run.py "$_TMP_CLEANUP_DIR" \
    --env-file "$ENV_FILE" \
    --no-export \
    --trials "${TRIALS:-1}" \
    --tasks "$BENCH_TASKS" \
    --out "$out_dir") || warn "eval/run.py exited non-zero; exporting report anyway."
  export_sanitized_report "$out_dir" "$REPORTS_DIR/xmodel-${model_id}"
  cleanup_tmp_dir
  trap - EXIT RETURN
}

cmd_ablation() {
  local preset="${1:-}"
  [[ -n "$preset" ]] || die "Usage: $0 ablation <vanilla|no-verifier|no-mcp-router|no-resume|no-recon>"
  case "$preset" in
    vanilla|no-verifier|no-mcp-router|no-resume|no-recon) ;;
    *) die "Unknown ablation preset '${preset}'. Expected: vanilla, no-verifier, no-mcp-router, no-resume, no-recon" ;;
  esac
  ensure_ready
  _TMP_CLEANUP_DIR="/tmp/pi-helium-guard-ablation-${preset}"
  trap cleanup_tmp_dir EXIT RETURN
  prepare_temp_harness "$_TMP_CLEANUP_DIR"
  python3 - "$_TMP_CLEANUP_DIR/submission.yaml" "$preset" <<'PY'
import pathlib, re, sys
p = pathlib.Path(sys.argv[1])
preset = sys.argv[2]
mapping = {
    "vanilla": ["ENABLE_RECON", "ENABLE_AUTO_RESUME", "ENABLE_VERIFIER", "ENABLE_MCP_ROUTER"],
    "no-verifier": ["ENABLE_VERIFIER"],
    "no-mcp-router": ["ENABLE_MCP_ROUTER"],
    "no-resume": ["ENABLE_AUTO_RESUME"],
    "no-recon": ["ENABLE_RECON"],
}
text = p.read_text(encoding="utf-8")
for key in mapping[preset]:
    text, count = re.subn(rf'(?m)^(\s*{re.escape(key)}:\s*)"[^"]*"', r'\1"0"', text, count=1)
    if count != 1:
        sys.exit(f"Could not disable {key} in submission.yaml")
p.write_text(text, encoding="utf-8")
PY
  local out_dir="$RUNS_DIR/ablation-${preset}"
  log "Running ablation '${preset}' on tasks: ${BENCH_TASKS}"
  (cd "$PLE_ROOT" && uv run python eval/run.py "$_TMP_CLEANUP_DIR" \
    --env-file "$ENV_FILE" \
    --no-export \
    --trials "${TRIALS:-1}" \
    --tasks "$BENCH_TASKS" \
    --out "$out_dir") || warn "eval/run.py exited non-zero; exporting report anyway."
  export_sanitized_report "$out_dir" "$REPORTS_DIR/ablation-${preset}"
  cleanup_tmp_dir
  trap - EXIT RETURN
}

scan_reports_for_secrets() {
  [[ -d "$REPORTS_DIR" ]] || return 0
  python3 - "$REPORTS_DIR" "$ENV_FILE" <<'PY'
import os, pathlib, re, sys

reports_dir = pathlib.Path(sys.argv[1])
env_file = pathlib.Path(sys.argv[2])

patterns = [
    ("hf_token", re.compile(r"hf_[A-Za-z0-9]{20,}")),
    ("google_api_key", re.compile(r"AIza[0-9A-Za-z_-]{30,}")),
    ("oauth_token", re.compile(r"ya29\.[0-9A-Za-z._-]+")),
    ("MODEL_PROXY_KEY", re.compile(r"\bMODEL_PROXY_KEY\b")),
]

if env_file.is_file():
    for line in env_file.read_text(encoding="utf-8", errors="replace").splitlines():
        if line.strip().startswith("MODEL_PROXY_KEY="):
            val = line.split("=", 1)[1].strip().strip('"').strip("'")
            if len(val) >= 8:
                patterns.append(("model_proxy_key_value", re.compile(re.escape(val))))

hits = []
for path in sorted(reports_dir.rglob("*")):
    if not path.is_file():
        continue
    text = path.read_text(encoding="utf-8", errors="replace")
    for label, pat in patterns:
        if pat.search(text):
            hits.append((str(path), label))

if hits:
    for p, label in hits:
        sys.stderr.write(f"Secret scan FAILED: {p} matched {label}\n")
    sys.exit(1)
print("Secret scan passed for eval_reports/.")
PY
}

cmd_sync() {
  ensure_harness_repo
  local task_count=0
  task_count="$(python3 - "$HARNESS_DIR/artifacts/manifest.json" <<'PY'
import json, pathlib, sys
p = pathlib.Path(sys.argv[1])
if not p.is_file():
    print(0)
    sys.exit(0)
try:
    data = json.loads(p.read_text(encoding="utf-8"))
except ValueError:
    print(0)
    sys.exit(0)
print(len((data.get("tasks") or {}) if isinstance(data, dict) else {}))
PY
)"
  if [[ "$task_count" -ge 29 ]] && [[ -f "$ENV_FILE" ]]; then
    log "All 29 tasks present in manifest.json; running full kit check..."
    (cd "$PLE_ROOT" && uv run python -m kit check "$HARNESS_DIR" --env-file "$ENV_FILE")
  else
    log "Manifest has ${task_count}/29 tasks; running kit artifacts review (partial-set warnings expected)..."
    (cd "$PLE_ROOT" && uv run python -m kit artifacts "$HARNESS_DIR") || warn "kit artifacts returned non-zero (expected for partial runs)."
  fi

  scan_reports_for_secrets

  if [[ -d "$HARNESS_DIR/artifacts" ]]; then
    git -C "$HARNESS_DIR" add -A artifacts
    if ! git -C "$HARNESS_DIR" diff --cached --quiet; then
      git -C "$HARNESS_DIR" commit -m "Update dev artifacts (${task_count}/29 tasks)"
      git -C "$HARNESS_DIR" push origin main
    else
      log "No new artifact changes to commit in ${HARNESS_DIR}."
    fi
  fi

  if [[ -d "$REPORTS_DIR" ]]; then
    git -C "$PLE_ROOT" add -A eval_reports
    if ! git -C "$PLE_ROOT" diff --cached --quiet; then
      git -C "$PLE_ROOT" commit -m "Add sanitized eval_reports (${task_count}/29 tasks)"
      git -C "$PLE_ROOT" push origin main
    else
      log "No new eval_reports changes to commit in ${PLE_ROOT}."
    fi
  fi

  log "pi-helium-guard HEAD: $(git -C "$HARNESS_DIR" rev-parse HEAD)"
  log "ple             HEAD: $(git -C "$PLE_ROOT" rev-parse HEAD)"
}

usage() {
  cat <<EOF
Usage: $(basename "$0") <command> [args]

Commands:
  setup | check            Check prerequisites, start model_proxy, run kit check --cancel-test
  pilot                    Run 4 representative dev tasks (${PILOT_TASKS})
  remaining                Run dev tasks missing from or stale against artifacts/manifest.json
  full                     Run all 29 public dev tasks
  cross-model [MODEL_ID]   Run benchmark tasks on another google-cloud model (default: gpt-oss-120b, --no-export)
  ablation <PRESET>        Run ablation (vanilla|no-verifier|no-mcp-router|no-resume|no-recon, --no-export)
  sync                     Verify artifacts, secret-scan eval_reports/, commit & push both repos
EOF
}

cmd="${1:-}"
shift || true
case "$cmd" in
  setup|check) cmd_check "$@" ;;
  pilot) cmd_pilot "$@" ;;
  remaining) cmd_remaining "$@" ;;
  full) cmd_full "$@" ;;
  cross-model) cmd_cross_model "$@" ;;
  ablation) cmd_ablation "$@" ;;
  sync) cmd_sync "$@" ;;
  ""|-h|--help|help) usage ;;
  *) die "Unknown command: ${cmd}. Run '$0 help' for usage." ;;
esac
