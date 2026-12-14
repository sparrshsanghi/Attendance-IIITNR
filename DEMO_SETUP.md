# AttendEase — Staging Demo & Two-Device Presentation Setup

This guide explains how to launch, verify, and stop the isolated **AttendEase Staging Demo** for classroom/project presentations without touching production (`hczinyknhdvvsoswpljc`).

---

## 1. Quick Start (One-Command Launch)

Run from the repository root (or double-click `start_attendease_demo.sh` in your file manager and choose *Run in Terminal*):

```bash
./start_attendease_demo.sh
```

What the launcher checks and starts automatically:
1. Confirms `.env.staging` is present and `$HOME/.streamlit/secrets.toml` is absent.
2. Verifies Python dependencies (`streamlit`, `supabase`, `cv2`, `cryptography`, `qrcode`) in `.venv`.
3. Confirms `SUPABASE_URL` points exclusively to staging (`grlekenbgauszbphsxpx.supabase.co`) and verifies Supabase REST API reachability.
4. Creates an isolated runtime directory (`${XDG_RUNTIME_DIR:-/tmp}/attendease_staging_demo`) with symlinks to `app.py`, `backend.py`, `.env.staging`, `pages/`, `services/`, and `supabase/` — **excluding** production `.streamlit/secrets.toml`.
5. Starts Streamlit on port `8502` and verifies both `http://localhost:8502` (`HTTP 200`) and `http://localhost:8502/_stcore/health` (`ok`).

**Local Browser URL:** `http://localhost:8502`

---

## 2. Clean Shutdown

Stop the staging Streamlit server (and any active Cloudflare mobile tunnel) cleanly with:

```bash
./stop_attendease_demo.sh
```

---

## 3. Two-Device Mobile Demonstration (Optional HTTPS Tunnel)

Modern mobile browsers block `getUserMedia()` camera access on plain HTTP LAN URLs (`http://192.168.x.x:8502`). `cloudflared` exposes `http://localhost:8502` over a temporary HTTPS Quick Tunnel so the phone camera works reliably.

### Start Staging + Mobile HTTPS Tunnel

Either pass `--mobile` when starting:
```bash
./start_attendease_demo.sh --mobile
```

Or start the tunnel after the demo server is already running:
```bash
./start_attendease_mobile_tunnel.sh
```

Copy the printed `https://<random-subdomain>.trycloudflare.com` URL.

> **Campus Firewall Note:** Some campus networks reset connections to `api.trycloudflare.com:443` (`read: connection reset by peer`). If that happens during presentation setup, connect both laptop and phone to a mobile hotspot and re-run `./start_attendease_mobile_tunnel.sh`.

### Stop Only the Tunnel
```bash
./stop_attendease_mobile_tunnel.sh
```

### Live Two-Device Walkthrough

1. **Before going on stage (Campus Wi-Fi Policy note):**
   - Staging enforces Campus Network CIDR validation (`enforce_campus_network = true`) for `10.0.0.0/8`, `172.16.0.0/12`, `192.168.0.0/16`, `127.0.0.1/32`.
   - When a phone connects via Cloudflare Tunnel (`https://*.trycloudflare.com`), the server observes the phone's **public WAN IP** from proxy headers (`CF-Connecting-IP` / `X-Forwarded-For`).
   - Sign in on the laptop as Staging Admin (`staging.adm.4fc1b5@iiitnr.edu.in`) → **Campus Wi-Fi Policy**, and add your presentation Wi-Fi public IPv4 (`/32`) CIDR if testing over the public tunnel.
2. **Laptop (Faculty):**
   - Open `http://localhost:8502` → **Account Login**.
   - Sign in with the staging Faculty account (`staging.fac.4fc1b5@iiitnr.edu.in`).
   - Under **Approved Subjects & Live QR**, select an approved course and click **Start Attendance Session** to display the rotating 10-second dynamic QR code.
3. **Mobile Phone (Student):**
   - Open the `https://*.trycloudflare.com` URL in Chrome/Safari.
   - Sign in with the staging Student account (`staging.stu1.b2615f@iiitnr.edu.in`) (or a newly registered student with enrolled face template under **Biometric Face Profile**).
   - Go to **Mark Attendance Now**:
     - **Stage 1:** Campus Wi-Fi verification passes automatically once the venue CIDR is authorized.
     - **Stage 2:** Allow camera access and scan the live QR code displayed on the laptop screen.
     - **Stage 3:** Complete live face capture + anti-spoofing liveness check.
   - Confirmed attendance (`PRESENT | VERIFIED`) appears immediately on both the Student Audit Log and the Faculty Live Session Roster.

---

## 4. Staging Accounts Reference (No Secrets Committed)

Use **Account Login (`Sign In to Workspace →`)** on staging with the pre-provisioned staging accounts:
- **Admin:** `staging.adm.4fc1b5@iiitnr.edu.in` (full 5-tab Admin Portal via `public.user_roles`)
- **Faculty:** `staging.fac.4fc1b5@iiitnr.edu.in` (`APPROVED` account + approved Cloud Computing assignment)
- **Student:** `staging.stu1.b2615f@iiitnr.edu.in` (CSE 3rd Year Sem 5 Sec A; confirmed email)

*(Passwords and `.env.staging` secrets are stored out-of-band and intentionally omitted from version-controlled docs.)*
