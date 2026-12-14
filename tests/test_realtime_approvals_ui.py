"""
End-to-end UI verification for real-time subject approvals & visibility:
  1. Teacher approved for a subject (including pending assignments) -> Admin UI shows
     Approve/Reject/Edit buttons and Faculty UI renders approved subject cards & starts live QR session.
  2. Student approved for a subject request / elective -> Student UI renders the approved
     subject in Subject Breakdown and receives live attendance sessions for it.
"""

import os
import sys
import tempfile
import unittest
from unittest.mock import patch

from streamlit.testing.v1 import AppTest

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
if ROOT not in sys.path:
    sys.path.insert(0, ROOT)

import backend


class RealtimeApprovalsUiTests(unittest.TestCase):
    def setUp(self):
        self.tmp_dir = tempfile.TemporaryDirectory()
        self.orig_db = backend.DB_PATH
        backend.DB_PATH = os.path.join(self.tmp_dir.name, "ui_approvals.db")
        backend.init_database()

    def tearDown(self):
        backend.DB_PATH = self.orig_db
        self.tmp_dir.cleanup()

    def test_teacher_and_student_approved_subjects_show_and_run_live_session_sqlite(self):
        subjects = backend.get_subjects_for_class("3rd Year", "CSE", "5")
        target_sub = next(s for s in subjects if s["subject_name"] == "Cloud Computing")

        ok_f, fac, f_msg = backend.register_faculty_with_assignments(
            full_name="Dr. Meera Sen",
            email="meera.sen@iiitnr.edu.in",
            employee_id="EMP9001",
            phone="9876543210",
            department="CSE",
            password="Password123",
            confirm_password="Password123",
            assignments=[{
                "academic_year": "3rd Year", "branch": "CSE", "semester": "5",
                "section": "A", "subject_id": target_sub["id"],
            }],
        )
        self.assertTrue(ok_f, f_msg)

        ok_s, stu, s_msg = backend.register_student(
            full_name="Arjun Mehta",
            roll_number="2026CS777",
            email="arjun.m@iiitnr.edu.in",
            phone="9876543211",
            department="CSE",
            branch="CSE",
            semester="5",
            section="A",
            password="Password123",
            confirm_password="Password123",
            academic_year="3rd Year",
        )
        self.assertTrue(ok_s, s_msg)

        # Student submits a custom missing subject request
        ok_rq, req_id, rq_msg = backend.submit_subject_request(
            student_id=stu["id"],
            suggested_subject_name="Distributed Consensus",
            suggested_subject_code="CS599",
            subject_type="Elective",
            branch="CSE",
            academic_year="3rd Year",
            semester="5",
            section="A",
        )
        self.assertTrue(ok_rq, rq_msg)

        # Admin approves Faculty account + assignment AND approves Student's subject request
        all_fac = backend.get_all_faculty_with_assignments()
        fac_row = next(f for f in all_fac if f["id"] == fac["id"])
        asg_id = fac_row["assignments"][0]["id"]
        self.assertTrue(backend.admin_set_faculty_status("admin", fac["id"], "APPROVED")[0])
        self.assertTrue(backend.admin_set_assignment_status("admin", asg_id, "APPROVED")[0])

        ok_app_req, new_sub_id, app_msg = backend.admin_approve_request_as_new_subject(
            "admin", req_id, subject_code="CS599", subject_name="Distributed Consensus",
        )
        self.assertTrue(ok_app_req, app_msg)

        # Faculty UI shows the approved subject card and allows starting live session
        at_fac = AppTest.from_file(os.path.join(ROOT, "pages", "faculty.py"), default_timeout=15)
        at_fac.session_state["logged_in"] = True
        at_fac.session_state["role"] = "faculty"
        at_fac.session_state["user_id"] = fac["id"]
        at_fac.session_state["name"] = fac["full_name"]
        at_fac.session_state["email"] = fac["email"]
        at_fac.run()
        self.assertFalse(at_fac.exception, f"Faculty page raised: {at_fac.exception}")
        fac_md = "\n".join(m.value for m in at_fac.markdown)
        self.assertIn("Cloud Computing", fac_md)

        start_btn = next(b for b in at_fac.button if "Start Attendance" in (b.label or ""))
        start_btn.click()
        at_fac.run()
        self.assertFalse(at_fac.exception, f"Faculty start session raised: {at_fac.exception}")
        self.assertEqual(len(backend.get_active_sessions(student_id=stu["id"])), 1)

        # Student UI shows BOTH curriculum subjects AND the newly approved "Distributed Consensus" + live session!
        at_stu = AppTest.from_file(os.path.join(ROOT, "pages", "student.py"), default_timeout=15)
        at_stu.session_state["logged_in"] = True
        at_stu.session_state["role"] = "student"
        at_stu.session_state["user_id"] = stu["id"]
        at_stu.session_state["name"] = stu["full_name"]
        at_stu.session_state["email"] = stu["email"]
        at_stu.session_state["roll_no"] = stu["roll_number"]
        at_stu.run()
        self.assertFalse(at_stu.exception, f"Student page raised: {at_stu.exception}")
        stu_md = "\n".join(m.value for m in at_stu.markdown)
        self.assertIn("Cloud Computing", stu_md)
        self.assertIn("Distributed Consensus", stu_md)
        self.assertIn("CS599", stu_md)

    def test_admin_ui_exposes_assignment_approve_reject_buttons_in_supabase_mode(self):
        fake_faculty = [{
            "id": "fac-remote-1",
            "full_name": "Dr. Remote Teacher",
            "employee_id": "EMP-R1",
            "email": "remote.teacher@iiitnr.edu.in",
            "phone": "9999999999",
            "department": "CSE",
            "approval_status": "PENDING",
            "assignments": [{
                "id": "asg-remote-1",
                "faculty_id": "fac-remote-1",
                "subject_id": "sub-remote-1",
                "academic_class_id": "cls-remote-1",
                "academic_year": "3rd Year",
                "branch": "CSE",
                "semester": "5",
                "section": "A",
                "subject_code": "CS501",
                "subject_name": "Operating Systems",
                "approval_status": "PENDING",
            }],
        }]
        with patch.object(backend, "is_supabase_active", return_value=True), \
             patch.object(backend, "restore_supabase_session"), \
             patch.object(backend, "get_all_faculty_with_assignments", return_value=fake_faculty), \
             patch.object(backend, "get_all_subjects_catalog", return_value=[]), \
             patch.object(backend, "admin_get_subject_requests", return_value=[]), \
             patch.object(backend, "get_all_enrolled_students", return_value=[]), \
             patch.object(backend, "get_configured_sections", return_value=["A", "B", "C"]), \
             patch.object(backend, "get_active_branch_codes", return_value=["CSE", "DSAI", "ECE"]), \
             patch.object(backend, "get_curriculum_versions", return_value=[{"version_code": "IIITNR-BTech-v1", "is_active": True}]), \
             patch.object(backend, "get_minor_streams", return_value=[]), \
             patch.object(backend, "get_minor_stream_courses", return_value=[]), \
             patch.object(backend, "get_subjects_for_class", return_value=[]), \
             patch.object(backend, "get_admin_attendance_report", return_value=[]), \
             patch.object(backend, "get_network_config", return_value={"campus_name": "Campus", "allowed_cidrs": "127.0.0.1/32", "allowed_gateways": "localhost", "enforce_campus_network": True}):
            at_adm = AppTest.from_file(os.path.join(ROOT, "pages", "admin.py"), default_timeout=15)
            at_adm.session_state["logged_in"] = True
            at_adm.session_state["role"] = "admin"
            at_adm.session_state["supa_access_token"] = "admin-jwt-token"
            at_adm.session_state["name"] = "Auth Admin"
            at_adm.run()

        self.assertFalse(at_adm.exception, f"Admin page raised: {at_adm.exception}")
        labels = [b.label or "" for b in at_adm.button]
        self.assertTrue(any("Approve All Pending Subjects" in l for l in labels), f"Missing Approve All button: {labels}")
        self.assertIn("Approve", labels)
        self.assertIn("Reject", labels)


if __name__ == "__main__":
    unittest.main()
