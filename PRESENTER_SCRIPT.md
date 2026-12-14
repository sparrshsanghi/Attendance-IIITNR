# AttendEase — Presenter Script & Speaker Notes

Estimated presentation duration: **8–10 minutes** (approx. 45–60 seconds per slide), followed by an optional live staging demonstration via `./start_attendease_demo.sh`.

---

### Slide 1 — Introduction & Problem Statement
Good morning everyone. Today we are presenting AttendEase, a real-time verified attendance and academic subject synchronization platform built for IIIT-NR.
Manual attendance and static QR systems suffer from four concrete gaps: students sharing QR screenshots remotely, delayed or disconnected subject and elective approvals between Admin, Faculty, and Student portals, lack of server-side campus Wi-Fi checks, and privacy risks if raw facial images are stored.
On the right is our live login and registration portal built in Streamlit and backed by Supabase.

---

### Slide 2 — Objectives & Proposed Solution
Our solution combines two things that are normally separate: real-time academic enrollment synchronization and a fail-closed three-gate check-in flow.
First, any student elective approval or faculty assignment approval updates PostgreSQL immediately and drives eligible rosters and dashboards.
Second, attendance requires passing Academic Wi-Fi CIDR validation, a 10-second rotating HMAC QR token, and encrypted SFace biometric matching with liveness—plus an audited manual override path if hardware fails.

---

### Slide 3 — System Architecture
This slide shows the three-layer architecture of AttendEase.
All three Streamlit portals communicate through backend domain services covering network CIDR verification, 10-second HMAC QR tokens, JWT auth binding, and YuNet plus SFace biometrics.
On the backend, Supabase GoTrue manages verified logins while PostgreSQL enforces Row Level Security and atomic SECURITY DEFINER RPCs. Staging runs isolated on project grlekenbgauszbphsxpx via .env.staging so production data is never touched.

---

### Slide 4 — Student Portal
Here are genuine browser screenshots of the Student Portal.
On login, the student's compulsory curriculum courses sync automatically from the Official Subject Catalogue. In the top KPI strip and 75% Guardrail card, students see live attendance percentage and held session counts.
On the right screenshot, under My Subject Requests, an elective approved by Admin (Real-Time Test Elective CS599) is linked to the student profile immediately without re-login.

---

### Slide 5 — Faculty Portal
The Faculty Command Center gives approved instructors full control over live classroom attendance.
A key security boundary verified in staging is that faculty accounts in PENDING status cannot launch sessions even if their subject assignment exists.
Once approved by Admin, faculty launch a 10-second rotating QR session for an assigned section or all sections, track live roster attendance, atomically approve/reject manual fallback requests, and export CSV summaries.

---

### Slide 6 — Admin Portal
The Administrator Control Center shown here consolidates five governance tabs behind role-based RLS and Admin RPCs.
Admins review pending faculty, maintain the official IIIT-NR subject catalogue, process student subject requests atomically so approved electives immediately appear on student dashboards, inspect college-wide reports, and maintain the authorized Campus Wi-Fi CIDR list.
Notice we also enforce strict separation: full portal privileges require a verified Auth user in public.user_roles with role='admin'.

---

### Slide 7 — QR-Based Attendance Workflow
Let's trace a live check-in step by step.
When the instructor starts a session, the screen displays a 10-second rotating HMAC-signed QR code.
On the student device, Gate 1 verifies the server-observed IP against Campus Wi-Fi CIDRs. Gate 2 validates the QR signature, expiration window, class/section match, and enrollment, issuing a persistent Stage-2 grant.
Gate 3 verifies liveness and SFace similarity, then invokes the atomic record_verified_attendance PostgreSQL RPC which records QR usage and commits PRESENT|VERIFIED while database uniqueness constraints block duplicates.

---

### Slide 8 — Face Verification & Biometric Security
Biometric privacy was a first-class engineering priority.
During enrollment and check-in, OpenCV YuNet detects facial landmarks and SFace extracts a 128-dimensional embedding vector. Raw images stay strictly in memory and are never written to disk or Supabase Storage.
Templates are encrypted with Fernet before persistence in face_profiles, and direct client table access is revoked.
To be completely transparent: while Fernet encryption, DB storage, and commit paths ran live against staging, automated E2E tests mocked verify_live_face without hardware; live phone camera liveness is validated through our two-device HTTPS workflow.

---

### Slide 9 — Supabase Database, RLS & Security
All 12 SQL migrations ran sequentially on our isolated staging Supabase database.
During staging validation, we caught and fixed two real PostgreSQL 17 / RLS issues in migration 011: infinite RLS recursion resolved via SECURITY DEFINER helpers, and explicit table/RPC least-privilege grants while leaving face_profiles inaccessible to clients.
We also verified live cross-tenant and privilege-escalation isolation: students cannot query other students or call faculty/admin RPCs, and faculty cannot call admin RPCs.

---

### Slide 10 — Testing Results, Limitations & Future Scope
To wrap up with a completely transparent engineering summary:
Our automated security and functional baseline reached 63 passing tests, with 31 targeted tests re-verified after our final auth fix. On live staging Supabase, all 12 migrations, 297 curriculum courses, 8 end-to-end backend/database workflows, and 3 Streamlit UI portal runs passed.
At the same time, we clearly document four current limitations: headless automation mocked physical webcam frames so real camera liveness requires two-device testing, free-tier Supabase email rate limits require Custom SMTP for production rollout, Cloudflare Quick Tunnels can be reset by campus firewalls (hotspot fallback), and .streamlit/secrets.toml must stay isolated from staging.
Thank you—we are happy to take questions or switch to the live staging demo.
