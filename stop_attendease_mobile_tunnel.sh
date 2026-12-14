#!/usr/bin/env bash
set -euo pipefail

RUNTIME_DIR="${XDG_RUNTIME_DIR:-/tmp}/attendease_staging_demo"
TUNNEL_PID_FILE="$RUNTIME_DIR/cloudflared.pid"

if [[ -f "$TUNNEL_PID_FILE" ]]; then
  PID="$(cat "$TUNNEL_PID_FILE" || true)"
  if [[ -n "$PID" ]] && kill -0 "$PID" 2>/dev/null; then
    kill "$PID" 2>/dev/null || true
    sleep 0.5
    if kill -0 "$PID" 2>/dev/null; then
      kill -9 "$PID" 2>/dev/null || true
    fi
    echo "[OK] Stopped Cloudflare mobile HTTPS tunnel (PID $PID)."
  else
    echo "[INFO] Cloudflare tunnel PID file found, but process was already stopped."
  fi
  rm -f "$TUNNEL_PID_FILE"
else
  STRAY="$(pgrep -f "cloudflared tunnel.*127\.0\.0\.1:8502" || true)"
  if [[ -n "$STRAY" ]]; then
    for p in $STRAY; do
      kill "$p" 2>/dev/null || true
    done
    echo "[OK] Stopped active Cloudflare mobile tunnel process."
  else
    echo "[INFO] No active Cloudflare mobile HTTPS tunnel found."
  fi
fi
