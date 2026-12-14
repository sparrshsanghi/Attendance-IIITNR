import os
import sys
import time
import unittest
from unittest.mock import patch

import numpy as np

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
if ROOT not in sys.path:
    sys.path.insert(0, ROOT)

import backend
import services.crypto_service as crypto_service
import services.qr_service as qr_service


class _Resp:
    def __init__(self, data):
        self.data = data


class _Query:
    def __init__(self, client, table):
        self.client = client
        self.name = table
        self.op = "select"
        self.payload = None
        self.filters = []
        self.sort = None
        self.max_rows = None

    def select(self, _fields="*"):
        if self.op not in ("insert", "update", "upsert"):
            self.op = "select"
        return self

    def insert(self, payload):
        self.op = "insert"
        self.payload = payload
        return self

    def update(self, payload):
        self.op = "update"
        self.payload = payload
        return self

    def upsert(self, payload, on_conflict=None, ignore_duplicates=False):
        self.op = "upsert"
        self.payload = payload
        return self

    def eq(self, key, value):
        self.filters.append((key, value))
        return self

    def order(self, key, desc=False):
        self.sort = (key, desc)
        return self

    def limit(self, n):
        self.max_rows = n
        return self

    def execute(self):
        rows = self.client.tables.setdefault(self.name, [])
        matched = [r for r in rows if all(str(r.get(k)) == str(v) for k, v in self.filters)]
        if self.op == "select":
            res = [dict(r) for r in matched]
            if self.sort:
                k, d = self.sort
                res.sort(key=lambda r: r.get(k) or "", reverse=d)
        elif self.op == "insert":
            rec = dict(self.payload)
            rec.setdefault("id", f"{self.name[:3]}_{len(rows) + 1}")
            rows.append(rec)
            res = [dict(rec)]
        elif self.op == "update":
            for r in matched:
                r.update(self.payload)
            res = [dict(r) for r in matched]
        else:
            res = []
        if self.max_rows is not None:
            res = res[:self.max_rows]
        return _Resp(res)


class _Rpc:
    def __init__(self, client, fn_name, params):
        self.client = client
        self.fn_name = fn_name
        self.params = params or {}

    def execute(self):
        if self.fn_name == "get_my_auth_profile":
            fac = self.client.tables["faculty"][0]
            assigns = [dict(a) for a in self.client.tables["faculty_subjects"] if a["faculty_id"] == fac["id"]]
            return _Resp({"found": True, "role": "faculty", **fac, "assignments": assigns})
        if self.fn_name == "get_assignment_eligible_students":
            cid = self.params["p_academic_class_id"]
            sec = self.params.get("p_section")
            sid = self.params.get("p_subject_id")
            out = []
            for enr in self.client.tables["student_enrollments"]:
                if str(enr["academic_class_id"]) != str(cid):
                    continue
                if sec and str(enr["section"]).upper() != str(sec).upper():
                    continue
                if sid and not any(
                    ss["student_id"] == enr["student_id"]
                    and ss["subject_id"] == sid
                    and ss["approval_status"] == "APPROVED"
                    for ss in self.client.tables["student_subjects"]
                ):
                    continue
                stu = next(s for s in self.client.tables["students"] if s["id"] == enr["student_id"])
                out.append({
                    "id": stu["id"], "name": stu["full_name"], "roll_no": stu["roll_number"],
                    "email": stu["email"], "branch": stu["branch"], "academic_year": stu["academic_year"],
                    "semester": stu["semester"], "section": enr["section"], "overall_pct": 0.0,
                    "face_enrolled": any(fp["student_id"] == stu["id"] and fp["consent_status"] == "granted" for fp in self.client.tables["face_profiles"]),
                })
            return _Resp(out)
        if self.fn_name == "record_verified_attendance":
            p = self.params
            if any(r["student_id"] == p["p_student_id"] and r["session_id"] == p["p_session_id"] for r in self.client.tables["attendance_records"]):
                raise RuntimeError("Duplicate attendance blocked: already marked.")
            if any(q["student_id"] == p["p_student_id"] and q["token_hash"] == p["p_token_hash"] for q in self.client.tables["qr_token_usage"]):
                raise RuntimeError("This QR token has already been used.")
            sess = next(s for s in self.client.tables["attendance_sessions"] if s["id"] == p["p_session_id"])
            self.client.tables["qr_token_usage"].append({
                "id": f"qru_{len(self.client.tables['qr_token_usage']) + 1}",
                "session_id": p["p_session_id"], "student_id": p["p_student_id"], "token_hash": p["p_token_hash"],
            })
            self.client.tables["attendance_records"].append({
                "id": f"rec_{len(self.client.tables['attendance_records']) + 1}",
                "student_id": p["p_student_id"], "session_id": p["p_session_id"],
                "subject_id": sess["subject_id"], "faculty_id": sess["faculty_id"],
                "attendance_status": "PRESENT", "verification_status": "VERIFIED",
                "verification_method": p["p_verification_method"],
                "confidence_score": p["p_confidence_score"], "liveness_score": p["p_liveness_score"],
                "network_ip": p["p_network_ip"], "timestamp": "2026-12-13T15:00:00+00:00",
            })
            return _Resp({"record_id": "rec_1", "timestamp": "2026-12-13T15:00:00+00:00"})
        if self.fn_name == "get_own_encrypted_face_embedding":
            fp = self.client.tables["face_profiles"][0]
            return _Resp({"found": True, "face_embedding": fp["face_embedding"], "consent_status": "granted"})
        if self.fn_name == "get_own_face_enrollment_status":
            return _Resp({"enrolled": True, "consent_status": "granted"})
        raise RuntimeError(f"PGRST202: unknown {self.fn_name}")


class _MockClient:
    def __init__(self, enc_emb: str):
        self.tables = {
            "faculty": [{
                "id": "faculty-1", "auth_user_id": "auth-fac-1", "full_name": "Dr. Rao",
                "employee_id": "EMP500", "email": "rao@iiitnr.edu.in", "department": "CSE",
                "approval_status": "APPROVED",
            }],
            "faculty_subjects": [{
                "id": "assignment-1", "faculty_id": "faculty-1", "subject_id": "subject-1",
                "academic_class_id": "class-1", "section": "A", "approval_status": "APPROVED",
                "subject_code": "CS501", "subject_name": "Distributed Systems",
                "academic_year": "3rd Year", "branch": "CSE", "semester": "5", "is_active": True,
            }],
            "academic_classes": [{
                "id": "class-1", "academic_year": "3rd Year", "branch": "CSE", "semester": "5",
            }],
            "subjects": [{
                "id": "subject-1", "code": "CS501", "name": "Distributed Systems",
                "subject_code": "CS501", "subject_name": "Distributed Systems",
                "academic_class_id": "class-1", "academic_year": "3rd Year",
                "branch": "CSE", "semester": "5", "is_active": True,
            }],
            "students": [{
                "id": "student-1", "auth_user_id": "auth-stu-1", "full_name": "Neha",
                "roll_number": "2026CS01", "email": "neha@iiitnr.edu.in",
                "branch": "CSE", "department": "CSE", "academic_year": "3rd Year",
                "semester": "5", "section": "A",
            }],
            "student_enrollments": [{
                "id": "enr-1", "student_id": "student-1", "academic_class_id": "class-1", "section": "A",
            }],
            "student_subjects": [{
                "id": "ss-1", "student_id": "student-1", "subject_id": "subject-1",
                "academic_class_id": "class-1", "approval_status": "APPROVED",
            }],
            "face_profiles": [{
                "student_id": "student-1", "face_embedding": enc_emb, "consent_status": "granted",
            }],
            "network_config": [{
                "id": 1, "campus_name": "IIITNR Wi-Fi", "allowed_cidrs": "192.168.0.0/16,127.0.0.1/32",
                "allowed_gateways": "192.168.1.1,localhost", "enforce_campus_network": True,
            }],
            "attendance_sessions": [],
            "attendance_records": [],
            "qr_token_usage": [],
        }

    def table(self, name):
        return _Query(self, name)

    def rpc(self, fn_name, params=None):
        return _Rpc(self, fn_name, params)


class SupabaseAttendanceRealtimeTests(unittest.TestCase):
    def test_unauthenticated_supabase_attendance_writes_fail_closed_without_sqlite(self):
        with patch.object(backend, "is_supabase_active", return_value=True), \
             patch.object(backend, "get_db_connection", side_effect=AssertionError("SQLite write")), \
             patch.object(backend.st, "session_state", {}):
            ok, sess, _, msg = backend.start_assignment_attendance_session("faculty-1", "assignment-1")
            self.assertFalse(ok)
            self.assertIsNone(sess)
            self.assertTrue(msg)

            qr_res = backend.complete_stage2_qr_verification("student-1", "session-1", "AE:session-1:1:abc")
            self.assertFalse(qr_res["success"])
            self.assertIsNone(qr_res["grant"])

            face_res = backend.verify_and_mark_face_attendance(
                authenticated_student_id="student-1",
                submitted_student_id="student-1",
                session_id="session-1",
                qr_payload="AE:session-1:1:abc",
                probe_frames=[b"frames"],
                stage2_grant="forged-client-claim",
            )
            self.assertFalse(face_res["success"])
            self.assertEqual(face_res["error_code"], "AUTH_REQUIRED")

            self.assertFalse(backend.manual_mark_student("session-1", "student-1", "Student", "present"))
            self.assertFalse(backend.submit_manual_verification_request("student-1", "Student", "session-1", "Cam")[0])
            self.assertFalse(backend.resolve_manual_verification_request("req-1", True, "Faculty"))
            self.assertFalse(backend.end_faculty_session("session-1", actor_faculty_id="faculty-1", actor_role="faculty"))

    def test_realtime_supabase_session_qr_face_attendance_and_replay_protection(self):
        emb = np.ones(128, dtype=np.float32) / np.sqrt(128.0)
        enc_emb = crypto_service.encrypt_embedding(emb)
        client = _MockClient(enc_emb)

        with patch.object(backend, "is_supabase_active", return_value=True), \
             patch.object(backend, "_get_authenticated_subject_client", return_value=client), \
             patch.object(backend, "_get_subject_catalogue_read_client", return_value=client), \
             patch.object(backend.supabase_auth_service, "get_authenticated_faculty_profile_supabase",
                          return_value={"found": True, "role": "faculty", **client.tables["faculty"][0], "assignments": client.tables["faculty_subjects"]}), \
             patch.object(backend.supabase_auth_service, "get_own_encrypted_face_embedding_supabase", return_value=enc_emb), \
             patch.object(backend.supabase_auth_service, "get_face_status_supabase", return_value={"enrolled": True, "consent_status": "granted"}), \
             patch.object(backend, "get_db_connection", side_effect=AssertionError("SQLite must not be touched")):

            # 1. Faculty starts session in Supabase
            with patch.object(backend.st, "session_state", {"user_id": "faculty-1", "supa_access_token": "tok-f"}):
                ok_s, sess, elig, s_msg = backend.start_assignment_attendance_session("faculty-1", "assignment-1", topic="Paxos")
                self.assertTrue(ok_s, s_msg)
                self.assertEqual(len(elig), 1)
                self.assertEqual(len(client.tables["attendance_sessions"]), 1)

            # 2. Student sees live session, verifies Stage 2 QR -> Stage 3 Face -> recorded atomically in Supabase
            now_ts = int(time.time())
            _, _, _, qr_payload = qr_service.generate_session_token(
                sess["id"], sess["session_token_hash"], interval_seconds=10, now_ts=now_ts
            )
            with patch.object(backend.st, "session_state", {"user_id": "student-1", "supa_access_token": "tok-s"}), \
                 patch.object(backend.face_service, "verify_live_face",
                              return_value={"matched": True, "similarity": 0.89, "liveness_score": 0.94, "message": "Match"}):
                active = backend.get_active_sessions(student_id="student-1")
                self.assertEqual([s["id"] for s in active], [sess["id"]])

                s2 = backend.complete_stage2_qr_verification("student-1", sess["id"], qr_payload, now_ts=now_ts)
                self.assertTrue(s2["success"], s2["message"])

                # Identity spoofing rejected
                spoof = backend.verify_and_mark_face_attendance(
                    authenticated_student_id="student-1", submitted_student_id="student-other",
                    session_id=sess["id"], qr_payload=qr_payload, probe_frames=[b"x"],
                    client_ip="192.168.1.50", stage2_grant=s2["grant"]["grant_token"], now_ts=now_ts,
                )
                self.assertFalse(spoof["success"])
                self.assertEqual(spoof["error_code"], "IDENTITY_MISMATCH")

                # Unauthorized IP rejected
                bad_ip = backend.verify_and_mark_face_attendance(
                    authenticated_student_id="student-1", submitted_student_id="student-1",
                    session_id=sess["id"], qr_payload=qr_payload, probe_frames=[b"x"],
                    client_ip="8.8.8.8", stage2_grant=s2["grant"]["grant_token"], now_ts=now_ts,
                )
                self.assertFalse(bad_ip["success"])
                self.assertEqual(bad_ip["error_code"], "UNAUTHORIZED_NETWORK")

                # Valid attendance succeeds and persists in Supabase
                ok_att = backend.verify_and_mark_face_attendance(
                    authenticated_student_id="student-1", submitted_student_id="student-1",
                    session_id=sess["id"], qr_payload=qr_payload, probe_frames=[b"x"],
                    client_ip="192.168.1.50", stage2_grant=s2["grant"]["grant_token"], now_ts=now_ts,
                )
                self.assertTrue(ok_att["success"], ok_att["message"])
                self.assertEqual(len(client.tables["attendance_records"]), 1)

                # Duplicate / replay blocked
                dup_att = backend.verify_and_mark_face_attendance(
                    authenticated_student_id="student-1", submitted_student_id="student-1",
                    session_id=sess["id"], qr_payload=qr_payload, probe_frames=[b"x"],
                    client_ip="192.168.1.50", stage2_grant=s2["grant"]["grant_token"], now_ts=now_ts,
                )
                self.assertFalse(dup_att["success"])

            # 3. Faculty sees live count 1/1 and ends session
            with patch.object(backend.st, "session_state", {"user_id": "faculty-1", "supa_access_token": "tok-f"}):
                bd = backend.get_session_attendance_breakdown(sess["id"])
                self.assertEqual(bd["present_count"], 1)
                self.assertEqual(bd["eligible_count"], 1)
                self.assertTrue(backend.end_faculty_session(sess["id"], actor_faculty_id="faculty-1", actor_role="faculty"))
                self.assertEqual(client.tables["attendance_sessions"][0]["status"], "completed")


if __name__ == "__main__":
    unittest.main()
