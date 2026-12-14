#!/usr/bin/env bash
set -euo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ENV_FILE="$REPO_DIR/.env.staging"
VENV_PY="$REPO_DIR/.venv/bin/python"
VENV_STREAMLIT="$REPO_DIR/.venv/bin/streamlit"
RUNTIME_DIR="${XDG_RUNTIME_DIR:-/tmp}/attendease_staging_demo"
STREAMLIT_PID_FILE="$RUNTIME_DIR/streamlit.pid"
STREAMLIT_LOG_FILE="$RUNTIME_DIR/streamlit.log"
PORT=8502
ENABLE_MOBILE_TUNNEL=0

for arg in "$@"; do
  case "$arg" in
    --mobile|--tunnel)
      ENABLE_MOBILE_TUNNEL=1
      ;;
    -h|--help)
      echo "Usage: ./start_attendease_demo.sh [--mobile]"
      echo "  --mobile   Also start a Cloudflare Quick Tunnel HTTPS URL for mobile testing"
      exit 0
      ;;
    *)
      echo "Unknown option: $arg" >&2
      exit 1
      ;;
  esac
done

echo "================================================================"
echo " AttendEase — Isolated Staging Demo Launcher"
echo "================================================================"

# 1. Verify required files and secrets isolation
if [[ ! -f "$ENV_FILE" ]]; then
  echo "[ERROR] Missing staging environment file: $ENV_FILE" >&2
  exit 1
fi

if [[ -e "$HOME/.streamlit/secrets.toml" ]]; then
  echo "[ERROR] $HOME/.streamlit/secrets.toml exists and could override staging env vars." >&2
  echo "        Move or rename it temporarily before running the staging demo." >&2
  exit 1
fi

if [[ ! -x "$VENV_PY" || ! -x "$VENV_STREAMLIT" ]]; then
  echo "[ERROR] Virtual environment not found at $REPO_DIR/.venv" >&2
  echo "        Create it and install requirements.txt first." >&2
  exit 1
fi

# 2. Load ONLY .env.staging (never print values)
set -a
# shellcheck disable=SC1090
source "$ENV_FILE"
set +a

# 3. Verify dependencies and strict staging Supabase target (without exposing keys)
STAGING_HOST="$("$VENV_PY" -c '
import os, sys, urllib.parse
for mod in ("streamlit", "supabase", "cv2", "cryptography", "qrcode"):
    __import__(mod)
url = os.environ.get("SUPABASE_URL", "").strip()
key = os.environ.get("SUPABASE_KEY", "").strip()
if not url or not key:
    raise SystemExit("SUPABASE_URL or SUPABASE_KEY is missing from .env.staging")
host = urllib.parse.urlparse(url).hostname or ""
if host != "grlekenbgauszbphsxpx.supabase.co" or "hczinyknhdvvsoswpljc" in url:
    raise SystemExit(f"Unsafe Supabase host detected: {host!r}; aborting.")
print(host)
')"
echo "[OK] Dependencies verified."
echo "[OK] Staging Supabase target verified: $STAGING_HOST (production isolated)"

# 4. Pre-flight check of staging Supabase API reachability (keys kept inside Python process)
"$VENV_PY" -c '
import os, urllib.error, urllib.request
url = os.environ["SUPABASE_URL"].rstrip("/") + "/rest/v1/academic_classes?select=id&limit=1"
key = os.environ["SUPABASE_KEY"]
req = urllib.request.Request(url, headers={"apikey": key})
try:
    with urllib.request.urlopen(req, timeout=10) as resp:
        if resp.status != 200:
            raise SystemExit(f"Unexpected Supabase REST status: {resp.status}")
except urllib.error.HTTPError as exc:
    raise SystemExit(f"Supabase REST check failed with HTTP {exc.code}")
'
echo "[OK] Staging Supabase API reachable."

# 5. Prepare clean isolated runtime directory (NEVER symlink .streamlit/secrets.toml)
mkdir -p "$RUNTIME_DIR"
chmod 700 "$RUNTIME_DIR"
rm -rf "$RUNTIME_DIR/.streamlit"

for item in app.py backend.py .env.staging models pages services supabase; do
  ln -sfn "$REPO_DIR/$item" "$RUNTIME_DIR/$item"
done

RUNTIME_DIR_CHECK="$RUNTIME_DIR" "$VENV_PY" -c '
import hashlib, os
runtime_models = os.path.join(os.environ["RUNTIME_DIR_CHECK"], "models")
yunet = os.path.join(runtime_models, "face_detection_yunet_2023mar.onnx")
sface = os.path.join(runtime_models, "face_recognition_sface_2021dec.onnx")
expected_yunet_sha = "8f2383e4dd3cfbb4553ea8718107fc0423210dc964f9f4280604804ed2552fa4"
for label, path in (("YuNet", yunet), ("SFace", sface)):
    if not os.path.isfile(path) or os.path.getsize(path) <= 0:
        raise SystemExit(f"{label} model missing or empty in runtime dir: {path}")
actual_sha = hashlib.sha256(open(yunet, "rb").read()).hexdigest()
if actual_sha != expected_yunet_sha:
    raise SystemExit(f"YuNet SHA-256 mismatch: {actual_sha} != {expected_yunet_sha}")
'
echo "[OK] Biometric ONNX models verified in runtime dir (YuNet + SFace)."

if [[ -e "$RUNTIME_DIR/.streamlit/secrets.toml" ]]; then
  echo "[ERROR] Production secrets.toml leaked into isolated runtime dir; aborting." >&2
  exit 1
fi

# 6. Start Streamlit on port 8502 if not already healthy
if curl -sSf "http://127.0.0.1:${PORT}/_stcore/health" >/dev/null 2>&1; then
  echo "[INFO] AttendEase staging server is already running and healthy on port ${PORT}."
else
  # Clear stale PID if port is free
  if [[ -f "$STREAMLIT_PID_FILE" ]]; then
    OLD_PID="$(cat "$STREAMLIT_PID_FILE" || true)"
    if [[ -n "$OLD_PID" ]] && kill -0 "$OLD_PID" 2>/dev/null; then
      kill "$OLD_PID" 2>/dev/null || true
      sleep 1
    fi
    rm -f "$STREAMLIT_PID_FILE"
  fi

  (
    cd "$RUNTIME_DIR"
    nohup "$VENV_STREAMLIT" run app.py \
      --server.port "$PORT" \
      --server.address 0.0.0.0 \
      --server.headless true \
      >"$STREAMLIT_LOG_FILE" 2>&1 </dev/null &
    echo $! > "$STREAMLIT_PID_FILE"
  )

  # 7. Poll health endpoint
  READY=0
  for _ in $(seq 1 30); do
    if curl -sSf "http://127.0.0.1:${PORT}/_stcore/health" >/dev/null 2>&1; then
      READY=1
      break
    fi
    sleep 1
  done

  if [[ "$READY" -ne 1 ]]; then
    echo "[ERROR] Streamlit failed health check on port ${PORT}. Recent log lines:" >&2
    tail -n 20 "$STREAMLIT_LOG_FILE" >&2 || true
    exit 1
  fi
fi

# Verify HTTP 200 on root page
HTTP_CODE="$(curl -sS -o /dev/null -w "%{http_code}" "http://127.0.0.1:${PORT}")"
HEALTH_BODY="$(curl -sSf "http://127.0.0.1:${PORT}/_stcore/health")"
if [[ "$HTTP_CODE" != "200" || "$HEALTH_BODY" != "ok" ]]; then
  echo "[ERROR] Health check failed (HTTP=$HTTP_CODE, health=$HEALTH_BODY)" >&2
  exit 1
fi

LAN_IP="$(hostname -I 2>/dev/null | awk '{print $1}' || true)"

echo ""
echo "[READY] AttendEase Staging is LIVE"
echo "  Local Browser URL : http://localhost:${PORT}"
if [[ -n "$LAN_IP" ]]; then
  echo "  Same-WiFi LAN URL : http://${LAN_IP}:${PORT}"
fi
echo "  Supabase Project  : ${STAGING_HOST} (Staging Only)"
echo "  Health Endpoint   : http://localhost:${PORT}/_stcore/health -> ${HEALTH_BODY}"
echo "  Server Logs       : ${STREAMLIT_LOG_FILE}"
echo "  Shutdown Command  : ${REPO_DIR}/stop_attendease_demo.sh"
echo ""

if [[ "$ENABLE_MOBILE_TUNNEL" -eq 1 ]]; then
  "$REPO_DIR/start_attendease_mobile_tunnel.sh"
fi
