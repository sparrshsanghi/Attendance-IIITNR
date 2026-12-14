#!/usr/bin/env bash
set -euo pipefail

RUNTIME_DIR="${XDG_RUNTIME_DIR:-/tmp}/attendease_staging_demo"
TUNNEL_PID_FILE="$RUNTIME_DIR/cloudflared.pid"
TUNNEL_LOG_FILE="$RUNTIME_DIR/cloudflared.log"
PORT=8502

if ! command -v cloudflared >/dev/null 2>&1; then
  echo "[ERROR] cloudflared is not installed. Install cloudflared to expose a temporary HTTPS URL." >&2
  exit 1
fi

if ! curl -sSf "http://127.0.0.1:${PORT}/_stcore/health" >/dev/null 2>&1; then
  echo "[ERROR] Local staging app is not running on port ${PORT}. Run ./start_attendease_demo.sh first." >&2
  exit 1
fi

mkdir -p "$RUNTIME_DIR"
chmod 700 "$RUNTIME_DIR"

if [[ -f "$TUNNEL_PID_FILE" ]]; then
  OLD_PID="$(cat "$TUNNEL_PID_FILE" || true)"
  if [[ -n "$OLD_PID" ]] && kill -0 "$OLD_PID" 2>/dev/null; then
    EXISTING_URL="$(grep -Eo 'https://[a-zA-Z0-9.-]+\.trycloudflare\.com' "$TUNNEL_LOG_FILE" 2>/dev/null | grep -v '^https://api\.trycloudflare\.com$' | head -n1 || true)"
    if [[ -n "$EXISTING_URL" ]]; then
      echo "[INFO] Mobile HTTPS tunnel is already running:"
      echo "  Mobile HTTPS URL : $EXISTING_URL"
      echo "  Stop Tunnel      : ./stop_attendease_mobile_tunnel.sh"
      exit 0
    fi
    kill "$OLD_PID" 2>/dev/null || true
    sleep 1
  fi
  rm -f "$TUNNEL_PID_FILE"
fi

: > "$TUNNEL_LOG_FILE"
nohup cloudflared tunnel --no-autoupdate --url "http://127.0.0.1:${PORT}" >"$TUNNEL_LOG_FILE" 2>&1 </dev/null &
TUNNEL_PID=$!
echo "$TUNNEL_PID" > "$TUNNEL_PID_FILE"

TUNNEL_URL=""
for _ in $(seq 1 25); do
  TUNNEL_URL="$(grep -Eo 'https://[a-zA-Z0-9.-]+\.trycloudflare\.com' "$TUNNEL_LOG_FILE" 2>/dev/null | grep -v '^https://api\.trycloudflare\.com$' | head -n1 || true)"
  if [[ -n "$TUNNEL_URL" ]] && kill -0 "$TUNNEL_PID" 2>/dev/null; then
    break
  fi
  if ! kill -0 "$TUNNEL_PID" 2>/dev/null; then
    rm -f "$TUNNEL_PID_FILE"
    echo "[ERROR] Cloudflare Quick Tunnel exited before creating a URL. Output:" >&2
    tail -n 10 "$TUNNEL_LOG_FILE" >&2 || true
    echo "[HINT] If 'api.trycloudflare.com' fails on this campus firewall/Wi-Fi, switch to a mobile hotspot or use a Chrome-permitted LAN / localhost setup." >&2
    exit 1
  fi
  sleep 1
done

if [[ -z "$TUNNEL_URL" ]]; then
  kill "$TUNNEL_PID" 2>/dev/null || true
  rm -f "$TUNNEL_PID_FILE"
  echo "[ERROR] Timed out waiting for Cloudflare Quick Tunnel URL. Check $TUNNEL_LOG_FILE" >&2
  exit 1
fi

echo "================================================================"
echo " AttendEase — Mobile HTTPS Tunnel Active"
echo "================================================================"
echo "  Mobile HTTPS URL : $TUNNEL_URL"
echo "  Target           : http://127.0.0.1:${PORT} (Staging Only)"
echo "  Stop Tunnel      : ./stop_attendease_mobile_tunnel.sh"
echo "  Notes            : HTTPS is required on mobile browsers for camera access."
echo "================================================================"
