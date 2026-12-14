"""
Regression & Hardening Suite for Production Readiness and Reliability:
  1. Stored XSS escaping across UI helpers
  2. Dynamic QR fail-closed checks (ephemeral secret, missing hash, corrupt expiry)
  3. Campus network fail-closed checks on unknown HTTP context & Supabase errors
  4. Haversine antipodal rounding safety
  5. Biometric cross-user isolation in Supabase mode
  6. Duplicate ABSENT blocking + atomic manual verification resolution
  7. Concurrent SQLite WAL check-ins + section-scoped faculty attendance reports
  8. Elective subject-request classification & Migration 011/012 SQL invariants
"""

import concurrent.futures
import os
import tempfile
import time
import types
import unittest
from unittest.mock import patch
import uuid

import numpy as np

import backend
import services.crypto_service as crypto_service
import services.geo_service as geo_service
import services.network_service as network_service
import services.qr_service as qr_service
import services.ui as ui


ROOT_DIR = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))


class ProductionReadinessTests(unittest.TestCase):
    def setUp(self):
        self._orig_db = backend.DB_PATH
        self._orig_disable_sb = os.environ.get("ATTENDEASE_DISABLE_SUPABASE")
        os.environ["ATTENDEASE_DISABLE_SUPABASE"] = "1"
        self.tmp = tempfile.NamedTemporaryFile(suffix=".db", delete=False)
        self.tmp.close()
        backend.DB_PATH = self.tmp.name
        backend.init_database()

    def tearDown(self):
        backend.DB_PATH = self._orig_db
        if self._orig_disable_sb is None:
            os.environ.pop("ATTENDEASE_DISABLE_SUPABASE", None)
        else:
            os.environ["ATTENDEASE_DISABLE_SUPABASE"] = self._orig_disable_sb
        for suffix in ("", "-wal", "-shm"):
            try:
                os.remove(self.tmp.name + suffix)
            except OSError:
                pass

    def test_01_stored_xss_escaping_in_ui_helpers(self):
        payload = '<img src=x onerror="alert(1)"><script>evil()</script>'
        escaped = ui.esc(payload)
        self.assertNotIn("<script>", escaped)
        self.assertNotIn("<img", escaped)
        self.assertIn("&lt;script&gt;", escaped)
        self.assertIn("&quot;", escaped)

        captured_html = []
        with patch.object(ui.st, "markdown", side_effect=lambda txt, **kw: captured_html.append(txt)):
            ui.hero(payload, payload, tag=payload)
            ui.metric_card("🎓", payload, payload, subtext=payload, pill=payload)
            ui.empty_state("📭", payload, payload)
        joined = "\n".join(captured_html)
        self.assertNotIn("<script>", joined)
        self.assertNotIn("<img src=x", joined)
        self.assertIn("&lt;script&gt;evil()&lt;/script&gt;", joined)

    def test_02_qr_fail_closed_secret_missing_hash_and_bad_expiry(self):
        with patch.dict(os.environ, {}, clear=False):
            os.environ.pop("ATTENDEASE_QR_SECRET", None)
            with patch.object(qr_service, "_EPHEMERAL_QR_SECRET", None):
                sec = qr_service._get_qr_secret()
        self.assertNotEqual(sec, "attendease_qr_hmac_secret_v2_2026")
        self.assertGreaterEqual(len(sec), 32)

        now_ts = int(time.time())
        token_hash = qr_service.compute_session_token_hash("sess_x", "fac_x", "2026-12-13T10:00:00Z")
        _, _, _, qr_payload = qr_service.generate_session_token("sess_x", token_hash, now_ts=now_ts)

        # Missing session_token_hash must fail closed
        ok_no_hash, _, _, msg_no_hash = qr_service.validate_scanned_token(
            qr_payload,
            [{"id": "sess_x", "status": "active", "qr_interval_seconds": 10, "session_token_hash": ""}],
            now_ts=now_ts,
        )
        self.assertFalse(ok_no_hash)
        self.assertIn("missing", msg_no_hash.lower())

        # Corrupt / None expiry_time must fail closed when present
        ok_bad_exp, _, _, msg_bad_exp = qr_service.validate_scanned_token(
            qr_payload,
            [{
                "id": "sess_x", "status": "active", "qr_interval_seconds": 10,
                "session_token_hash": token_hash, "expiry_time": "invalid-dt",
            }],
            now_ts=now_ts,
        )
        self.assertFalse(ok_bad_exp)
        self.assertIn("expired", msg_bad_exp.lower())

    def test_03_network_fail_closed_http_unknown_ip_and_supabase_error(self):
        fake_ctx = types.SimpleNamespace(headers={"Host": "attendease.example.edu"}, ip_address=None)
        with patch("streamlit.context", fake_ctx, create=True):
            ip, src = network_service.get_server_observed_client_ip()
        self.assertEqual(ip, "")
        self.assertEqual(src, "unavailable")

        cfg = {
            "campus_name": "IIITNR",
            "allowed_cidrs": network_service.DEFAULT_ALLOWED_CIDRS,
            "allowed_gateways": "",
            "enforce_campus_network": True,
        }
        res = network_service.verify_campus_network(cfg, client_ip=ip)
        self.assertFalse(res["authorized"])

        class _BoomClient:
            def table(self, *_args):
                raise RuntimeError("Supabase network unreachable")

        with patch.object(backend, "is_supabase_active", return_value=True), \
             patch.object(backend, "_get_subject_catalogue_read_client", return_value=_BoomClient()):
            fail_cfg = backend.get_network_config()
        self.assertTrue(fail_cfg["enforce_campus_network"])
        self.assertEqual(fail_cfg["allowed_cidrs"], "")
        self.assertFalse(network_service.verify_campus_network(fail_cfg, client_ip="10.1.2.3")["authorized"])

    def test_04_geo_haversine_antipodal_safety(self):
        dist = geo_service.haversine_distance(0.0, 0.0, 0.0, 180.0)
        self.assertGreater(dist, 20_000_000)
        dist2 = geo_service.haversine_distance(45.0, -90.0, -45.0, 90.0)
        self.assertGreater(dist2, 20_000_000)

    def test_05_biometric_cross_user_context_never_leaks_other_student(self):
        class _GuardClient:
            def __init__(self):
                self.rpc_calls = []

            def rpc(self, name, params=None):
                self.rpc_calls.append(name)
                return self

            def execute(self):
                return types.SimpleNamespace(data={"found": True, "face_embedding": "should-never-run", "enrolled": True})

        guard_client = _GuardClient()
        fake_state = {"logged_in": True, "role": "student", "user_id": "stu_session_owner"}
        with patch.object(backend, "is_supabase_active", return_value=True), \
             patch.object(backend.st, "session_state", fake_state), \
             patch.object(backend, "_get_authenticated_subject_client", return_value=guard_client):
            st_other = backend.get_face_enrollment_status("stu_different_target")
            vec_other, msg_other = backend._get_decrypted_embedding_server_only("stu_different_target")

        self.assertFalse(st_other["enrolled"])
        self.assertIsNone(vec_other)
        self.assertIn("mismatch", msg_other.lower())
        self.assertEqual(guard_client.rpc_calls, [])

    def test_06_duplicate_absent_block_and_atomic_manual_request_resolution(self):
        conn = backend.get_db_connection()
        try:
            mode = conn.execute("PRAGMA journal_mode").fetchone()[0]
            busy = conn.execute("PRAGMA busy_timeout").fetchone()[0]
        finally:
            conn.close()
        self.assertEqual(str(mode).lower(), "wal")
        self.assertGreaterEqual(int(busy), 15000)

        # Enroll Alex + get faculty session from seeded demo data
        ok_s, stu, msg_s = backend.register_student(
            "Test Concurrent Student", "2026CS777", "tcs@iiitnr.edu.in", "9876543001",
            "CSE", "CSE", "5", "A", "Password123", "Password123", "3rd Year",
        )
        self.assertTrue(ok_s, msg_s)

        comp_sub = next(s for s in backend.get_subjects_for_class("3rd Year", "CSE", "5") if s.get("is_compulsory"))
        ok_f, fac, msg_f = backend.register_faculty_with_assignments(
            "Prof Atomic", "prof.atomic@iiitnr.edu.in", "EMP777", "9876543002", "CSE",
            "Password123", "Password123",
            [{"academic_year": "3rd Year", "branch": "CSE", "semester": "5",
              "subject_id": comp_sub["id"], "section": "A"}],
        )
        self.assertTrue(ok_f, msg_f)
        backend.admin_set_faculty_status("admin", fac["id"], "APPROVED")
        for a in backend.get_faculty_assignments(fac["id"], approved_only=False):
            backend.admin_set_assignment_status("admin", a["id"], "APPROVED")
        asg_id = backend.get_faculty_assignments(fac["id"], approved_only=True)[0]["id"]
        ok_sess, sess, _, sess_msg = backend.start_assignment_attendance_session(fac["id"], asg_id)
        self.assertTrue(ok_sess, sess_msg)

        # Faculty pre-marks ABSENT -> QR eligibility check must fail cleanly without inserting qr_token_usage
        self.assertTrue(backend.manual_mark_student(sess["id"], stu["id"], stu["full_name"], "ABSENT", actor_faculty_id=fac["id"]))
        now_ts = int(time.time())
        _, _, _, qr_payload = qr_service.generate_session_token(sess["id"], sess["session_token_hash"], now_ts=now_ts)
        s2 = backend.complete_stage2_qr_verification(stu["id"], sess["id"], qr_payload, now_ts=now_ts)
        self.assertFalse(s2["success"])
        self.assertIn("ABSENT", s2["message"])

        # Manual verification request cannot be double-resolved, and cannot approve if marking fails
        ok_m, _ = backend.submit_manual_verification_request(stu["id"], stu["full_name"], sess["id"], "Camera blocked")
        self.assertTrue(ok_m)
        m_id = backend.get_manual_verification_requests(sess["id"])[0]["id"]
        # Cross-faculty actor must fail without modifying status
        self.assertFalse(backend.resolve_manual_verification_request(m_id, True, "Other", actor_faculty_id="fac_wrong"))
        # Legitimate resolution succeeds once, then second resolution returns False
        self.assertTrue(backend.resolve_manual_verification_request(m_id, True, "Prof Atomic", actor_faculty_id=fac["id"]))
        self.assertFalse(backend.resolve_manual_verification_request(m_id, False, "Prof Atomic", actor_faculty_id=fac["id"]))

        # If manual_mark_student fails mid-resolution, status stays 'pending'
        ok_m2, _ = backend.submit_manual_verification_request(stu["id"], stu["full_name"], sess["id"], "Retry reason")
        self.assertTrue(ok_m2)
        m_id2 = next(r["id"] for r in backend.get_manual_verification_requests(sess["id"]) if r["status"] == "pending")
        with patch.object(backend, "_manual_mark_student_in_tx", return_value=False):
            self.assertFalse(backend.resolve_manual_verification_request(m_id2, True, "Prof Atomic", actor_faculty_id=fac["id"]))
        reqs = backend.get_manual_verification_requests(sess["id"])
        req2 = next(r for r in reqs if r["id"] == m_id2)
        self.assertEqual(req2["status"], "pending")

    def test_07_concurrent_checkins_and_section_scoped_faculty_reports(self):
        subs = backend.get_subjects_for_class("3rd Year", "CSE", "5")
        sub_id = next(s for s in subs if s.get("is_compulsory"))["id"]

        ok_f, fac, _ = backend.register_faculty_with_assignments(
            "Prof MultiSec", "prof.multisec@iiitnr.edu.in", "EMP888", "9876543003", "CSE",
            "Password123", "Password123",
            [
                {"academic_year": "3rd Year", "branch": "CSE", "semester": "5", "subject_id": sub_id, "section": "A"},
                {"academic_year": "3rd Year", "branch": "CSE", "semester": "5", "subject_id": sub_id, "section": "B"},
            ],
        )
        self.assertTrue(ok_f)
        backend.admin_set_faculty_status("admin", fac["id"], "APPROVED")
        for a in backend.get_faculty_assignments(fac["id"], approved_only=False):
            backend.admin_set_assignment_status("admin", a["id"], "APPROVED")
        assigns = {a["section"]: a["id"] for a in backend.get_faculty_assignments(fac["id"], approved_only=True)}

        # Enroll 4 students in Sec A (only Sec A gets a held session -> Sec B should report 0 Sessions Held!)
        students = []
        vecs = []
        for idx in range(4):
            ok_s, s, _ = backend.register_student(
                f"Concurrent Stu {idx}", f"2026CS8{idx:02d}", f"conc{idx}@iiitnr.edu.in", f"98765431{idx:02d}",
                "CSE", "CSE", "5", "A", "Password123", "Password123", "3rd Year",
            )
            self.assertTrue(ok_s)
            v = np.zeros(128, dtype=np.float32)
            v[idx] = 1.0
            ok_e, _ = backend.enroll_student_face(s["id"], v, sample_count=3, consent_granted=True)
            self.assertTrue(ok_e)
            students.append(s)
            vecs.append(v)

        ok_sess, sess_a, _, _ = backend.start_assignment_attendance_session(fac["id"], assigns["A"])
        self.assertTrue(ok_sess)
        now_ts = int(time.time())
        _, _, _, qr_payload = qr_service.generate_session_token(sess_a["id"], sess_a["session_token_hash"], now_ts=now_ts)

        fake_match = {
            "matched": True, "similarity": 0.91, "liveness_score": 0.90,
            "liveness_passed": True, "threshold": 0.42, "message": "Verified",
            "quality_metrics": {}, "model_version": "test",
        }

        def _submit(i):
            s = students[i]
            probe = [np.zeros((120, 120, 3), dtype=np.uint8), np.full((120, 120, 3), 20, dtype=np.uint8)]
            s2 = backend.complete_stage2_qr_verification(s["id"], sess_a["id"], qr_payload, now_ts=now_ts)
            if not s2["success"]:
                return s2
            return backend.verify_and_mark_face_attendance(
                authenticated_student_id=s["id"],
                submitted_student_id=s["id"],
                session_id=sess_a["id"],
                qr_payload=qr_payload,
                probe_frames=probe,
                client_ip="127.0.0.1",
                now_ts=now_ts,
                stage2_grant=s2["grant"]["grant_token"],
            )

        with patch.object(backend.face_service, "verify_live_face", return_value=fake_match):
            with concurrent.futures.ThreadPoolExecutor(max_workers=4) as pool:
                results = list(pool.map(_submit, range(4)))
        self.assertTrue(all(r.get("success") for r in results), f"Concurrent check-in failures: {results}")

        # Verify section isolation in faculty report: Section A has 1 session held, Section B has 0!
        report = backend.get_faculty_attendance_report(fac["id"])
        sec_a_row = next(r for r in report["subject_summary"] if r["Section"] == "Section A")
        sec_b_row = next(r for r in report["subject_summary"] if r["Section"] == "Section B")
        self.assertEqual(sec_a_row["Sessions Held"], 1)
        self.assertEqual(sec_b_row["Sessions Held"], 0)

    def test_08_elective_request_and_sql_migration_011_012_invariants(self):
        ok_s, stu, _ = backend.register_student(
            "Elective Tester", "2026CS901", "elective.test@iiitnr.edu.in", "9876543901",
            "CSE", "CSE", "5", "A", "Password123", "Password123", "3rd Year",
        )
        self.assertTrue(ok_s)
        ok_req, req_id, req_msg = backend.submit_subject_request(
            student_id=stu["id"], suggested_subject_name="Autonomous Drones",
            suggested_subject_code="CS598", academic_year="3rd Year", branch="CSE",
            semester="5", section="A", subject_type="Elective",
        )
        self.assertTrue(ok_req, req_msg)
        ok_app, new_sub_id, app_msg = backend.admin_approve_request_as_new_subject(
            actor_role="admin", request_id=req_id, subject_code="CS598",
            subject_name="Autonomous Drones", subject_type="Elective", location="Room 305",
        )
        self.assertTrue(ok_app, app_msg)
        stats = backend.get_student_enrolled_subjects_with_stats(stu["id"])
        created = next(s for s in stats if s["id"] == new_sub_id)
        self.assertFalse(created["is_compulsory"])
        self.assertEqual(created["subject_category"], "Elective")

        mig11_path = os.path.join(ROOT_DIR, "supabase", "migrations", "011_realtime_supabase_workflows.sql")
        mig12_path = os.path.join(ROOT_DIR, "supabase", "migrations", "012_seed_iiitnr_curriculum.sql")
        with open(mig11_path, "r", encoding="utf-8") as f:
            sql11 = f.read()
        with open(mig12_path, "r", encoding="utf-8") as f:
            sql12 = f.read()

        self.assertIn("IF NOT FOUND OR v_req.status <> 'pending' THEN", sql11)
        self.assertIn("SELECT public.faculty_manual_mark_student(v_req.session_id, v_req.student_id, 'PRESENT') INTO v_marked;", sql11)
        self.assertIn("(fs.section IS NULL OR COALESCE(upper(trim(fs.section)), '') = COALESCE(upper(trim(attendance_sessions.section)), ''))", sql11)
        self.assertIn("public.my_student_id()", sql11)
        self.assertIn("public.is_approved_faculty_for_student(students.id)", sql11)
        self.assertIn("(v_type <> 'Elective')", sql11)
        self.assertIn("ON CONFLICT DO NOTHING;", sql12)

    def test_09_password_policy_rehash_proxy_guard_and_persistent_stage2_revoke(self):
        # 1. Weak passwords must be rejected cleanly without silent mutation
        ok_weak, _, msg_weak = backend.register_user("Weak User", "weak@iiitnr.edu.in", "abc", "student", "CSE")
        self.assertFalse(ok_weak)
        self.assertIn("at least 6", msg_weak.lower())

        # 2. OWASP 600k PBKDF2 default + transparent rehash on login from legacy SHA-256
        h_new = crypto_service.hash_password("Password123")
        self.assertTrue(h_new.startswith("pbkdf2_sha256$600000$"))
        self.assertFalse(crypto_service.needs_rehash(h_new))

        legacy_sha = crypto_service.hashlib.sha256(b"Password123").hexdigest()
        self.assertTrue(crypto_service.needs_rehash(legacy_sha))
        ok_s, stu, _ = backend.register_student(
            "Rehash Student", "2026CS955", "rehash@iiitnr.edu.in", "9876543955",
            "CSE", "CSE", "5", "A", "Password123", "Password123", "3rd Year",
        )
        self.assertTrue(ok_s)
        conn = backend.get_db_connection()
        try:
            conn.execute("UPDATE users SET password_hash = ? WHERE email = ?", (legacy_sha, "rehash@iiitnr.edu.in"))
            conn.commit()
        finally:
            conn.close()
        ok_auth, _, _ = backend.authenticate_user("rehash@iiitnr.edu.in", "Password123")
        self.assertTrue(ok_auth)
        conn = backend.get_db_connection()
        try:
            upgraded_hash = conn.execute("SELECT password_hash FROM users WHERE email = ?", ("rehash@iiitnr.edu.in",)).fetchone()[0]
        finally:
            conn.close()
        self.assertTrue(upgraded_hash.startswith("pbkdf2_sha256$600000$"))

        # 3. Untrusted proxy header bypass disabled when ATTENDEASE_TRUST_PROXY_HEADERS=0
        fake_ctx = types.SimpleNamespace(
            headers={"Host": "attendease.example.edu", "X-Forwarded-For": "127.0.0.1"},
            ip_address="8.8.4.4",
        )
        with patch.dict(os.environ, {"ATTENDEASE_TRUST_PROXY_HEADERS": "0"}), \
             patch("streamlit.context", fake_ctx, create=True):
            ip_no_proxy, src_no_proxy = network_service.get_server_observed_client_ip()
        self.assertEqual(ip_no_proxy, "8.8.4.4")
        self.assertEqual(src_no_proxy, "st.context.ip_address")

        # 4. Cancelled Stage-2 attempt stays blocked even after clearing in-memory cache
        att_id = f"att_persist_{uuid.uuid4().hex[:8]}"
        backend.cancel_qr_verification_attempt(att_id)
        backend._REVOKED_STAGE2_ATTEMPTS.clear()
        self.assertTrue(backend._is_stage2_attempt_blocked(att_id))

    def test_10_faculty_cache_reconciles_synthetic_id_without_unique_violation(self):
        import sqlite3

        fid = str(uuid.uuid4())
        sub_id = "curr_test_cache_sync"
        synthetic_fs_id = f"fs_{uuid.uuid4().hex[:10]}"
        real_fs_id = str(uuid.uuid4())

        # Step 1: Mirror registration-time cache write (synthetic fs_* ID)
        backend._upsert_local_faculty_cache({
            "id": fid,
            "auth_user_id": fid,
            "full_name": "Prof. Cache Test",
            "employee_id": "EMP_CACHE_1",
            "email": "cache.faculty@iiitnr.edu.in",
            "department": "CSE",
            "approval_status": "PENDING",
            "assignments": [{
                "id": synthetic_fs_id,
                "subject_id": sub_id,
                "subject_code": "CS399",
                "subject_name": "Cache Sync Course",
                "academic_year": "3rd Year",
                "branch": "CSE",
                "semester": "5",
                "section": "A",
                "approval_status": "APPROVED",
            }],
        })

        # Step 2: Authoritative Supabase read returns real UUID for same natural tuple
        backend._upsert_local_faculty_cache({
            "id": fid,
            "auth_user_id": fid,
            "full_name": "Prof. Cache Test",
            "employee_id": "EMP_CACHE_1",
            "email": "cache.faculty@iiitnr.edu.in",
            "department": "CSE",
            "approval_status": "APPROVED",
            "assignments": [{
                "id": real_fs_id,
                "subject_id": sub_id,
                "subject_code": "CS399",
                "subject_name": "Cache Sync Course",
                "academic_year": "3rd Year",
                "branch": "CSE",
                "semester": "5",
                "section": "A",
                "approval_status": "APPROVED",
            }],
        })

        conn = backend.get_db_connection()
        try:
            rows = conn.execute(
                "SELECT id, academic_class_id, section, approval_status FROM faculty_subjects WHERE faculty_id = ?",
                (fid,),
            ).fetchall()
            self.assertEqual(len(rows), 1)
            self.assertEqual(rows[0]["id"], real_fs_id)
            self.assertEqual(rows[0]["approval_status"], "APPROVED")

            # Step 3: uq_faculty_subject_assignment must still block real duplicate inserts
            with self.assertRaises(sqlite3.IntegrityError):
                conn.execute(
                    """
                    INSERT INTO faculty_subjects (id, faculty_id, subject_id, academic_class_id, section, approval_status, created_at)
                    VALUES (?, ?, ?, ?, ?, 'APPROVED', '2026-12-14T00:00:00Z')
                    """,
                    (f"fs_{uuid.uuid4().hex[:10]}", fid, sub_id, rows[0]["academic_class_id"], "A"),
                )
        finally:
            conn.close()


if __name__ == "__main__":
    unittest.main()
