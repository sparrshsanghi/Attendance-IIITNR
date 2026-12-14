#!/usr/bin/env bash
set -euo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
RUNTIME_DIR="${XDG_RUNTIME_DIR:-/tmp}/attendease_staging_demo"
STREAMLIT_PID_FILE="$RUNTIME_DIR/streamlit.pid"
PORT=8502

echo "Stopping AttendEase Staging Demo..."

# Stop mobile tunnel if active
if [[ -x "$REPO_DIR/stop_attendease_mobile_tunnel.sh" ]]; then
  "$REPO_DIR/stop_attendease_mobile_tunnel.sh"
fi

STOPPED=0
if [[ -f "$STREAMLIT_PID_FILE" ]]; then
  PID="$(cat "$STREAMLIT_PID_FILE" || true)"
  if [[ -n "$PID" ]] && kill -0 "$PID" 2>/dev/null; then
    kill "$PID" 2>/dev/null || true
    for _ in $(seq 1 10); do
      if ! kill -0 "$PID" 2>/dev/null; then
        break
      fi
      sleep 0.5
    done
    if kill -0 "$PID" 2>/dev/null; then
      kill -9 "$PID" 2>/dev/null || true
    fi
    echo "[OK] Stopped Streamlit staging process (PID $PID)."
    STOPPED=1
  fi
  rm -f "$STREAMLIT_PID_FILE"
fi

# Fallback: stop any stray streamlit process bound to isolated staging port 8502
STRAY_PIDS="$(pgrep -f "streamlit run app.py --server.port ${PORT}" || true)"
if [[ -n "$STRAY_PIDS" ]]; then
  for p in $STRAY_PIDS; do
    kill "$p" 2>/dev/null || true
  done
  sleep 1
  echo "[OK] Stopped remaining staging Streamlit process(es) on port ${PORT}."
  STOPPED=1
fi

if [[ "$STOPPED" -eq 0 ]]; then
  echo "[INFO] No running AttendEase staging server was found on port ${PORT}."
fi
