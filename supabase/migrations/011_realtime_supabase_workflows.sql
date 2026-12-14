-- ============================================================================
-- AttendEase: Migration 011 - Real-Time Supabase Workflows, Atomic RPCs,
-- Student Electives/Class Updates, Subject Request Approvals, Faculty Edits,
-- Live Attendance Sessions, QR Replay Protection & Manual Verification Queue
-- Safe & non-destructive: strictly additive / CREATE OR REPLACE.
-- ============================================================================

-- ----------------------------------------------------------------------------
-- 1. SCHEMA ENHANCEMENTS FOR REAL-TIME ATTENDANCE & MANUAL VERIFICATION
-- ----------------------------------------------------------------------------
ALTER TABLE public.attendance_sessions
    ADD COLUMN IF NOT EXISTS faculty_name TEXT,
    ADD COLUMN IF NOT EXISTS faculty_subject_id UUID REFERENCES public.faculty_subjects(id) ON DELETE SET NULL;

CREATE TABLE IF NOT EXISTS public.manual_verification_requests (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    student_id UUID NOT NULL REFERENCES public.students(id) ON DELETE CASCADE,
    student_name TEXT NOT NULL,
    session_id TEXT NOT NULL REFERENCES public.attendance_sessions(id) ON DELETE CASCADE,
    reason TEXT NOT NULL,
    status TEXT NOT NULL DEFAULT 'pending' CHECK (status IN ('pending', 'approved', 'rejected')),
    resolved_by TEXT NULL,
    resolved_at TIMESTAMPTZ NULL,
    created_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

CREATE INDEX IF NOT EXISTS idx_manual_ver_req_session ON public.manual_verification_requests(session_id, status);
CREATE INDEX IF NOT EXISTS idx_manual_ver_req_student ON public.manual_verification_requests(student_id, session_id);
CREATE UNIQUE INDEX IF NOT EXISTS uq_manual_ver_req_pending
    ON public.manual_verification_requests(student_id, session_id)
    WHERE status = 'pending';

ALTER TABLE public.manual_verification_requests ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS "Students view own manual requests" ON public.manual_verification_requests;
CREATE POLICY "Students view own manual requests"
    ON public.manual_verification_requests FOR SELECT
    USING (
        student_id IN (SELECT id FROM public.students WHERE auth_user_id = auth.uid())
        OR public.is_admin()
        OR EXISTS (
            SELECT 1 FROM public.attendance_sessions ats
            JOIN public.faculty f ON f.id = ats.faculty_id
            WHERE ats.id = manual_verification_requests.session_id
              AND f.auth_user_id = auth.uid()
        )
    );

DROP POLICY IF EXISTS "Students create own manual requests" ON public.manual_verification_requests;
CREATE POLICY "Students create own manual requests"
    ON public.manual_verification_requests FOR INSERT
    WITH CHECK (
        status = 'pending'
        AND student_id IN (SELECT id FROM public.students WHERE auth_user_id = auth.uid())
    );

DROP POLICY IF EXISTS "Faculty or Admin resolve manual requests" ON public.manual_verification_requests;
CREATE POLICY "Faculty or Admin resolve manual requests"
    ON public.manual_verification_requests FOR UPDATE
    USING (
        public.is_admin()
        OR EXISTS (
            SELECT 1 FROM public.attendance_sessions ats
            JOIN public.faculty f ON f.id = ats.faculty_id
            WHERE ats.id = manual_verification_requests.session_id
              AND f.auth_user_id = auth.uid()
        )
    );

-- Ensure default network_config singleton exists
INSERT INTO public.network_config (
    id, campus_name, allowed_cidrs, allowed_gateways, enforce_campus_network, updated_by
) VALUES (
    1,
    'University Academic Wi-Fi',
    '10.0.0.0/8,172.16.0.0/12,192.168.0.0/16,127.0.0.1/32,::1/128',
    '10.0.0.1,172.16.0.1,192.168.1.1,localhost',
    TRUE,
    'system'
)
ON CONFLICT (id) DO NOTHING;

-- Allow students to see active sessions only if eligible (and faculty/admin already covered)
DROP POLICY IF EXISTS "Students view active sessions" ON public.attendance_sessions;
CREATE POLICY "Students view active sessions"
    ON public.attendance_sessions FOR SELECT
    USING (
        (
            status = 'active' AND expiry_time > NOW()
            AND EXISTS (
                SELECT 1 FROM public.students s
                LEFT JOIN public.student_enrollments se ON se.student_id = s.id
                WHERE s.auth_user_id = auth.uid()
                  AND (attendance_sessions.academic_class_id IS NULL OR se.academic_class_id = attendance_sessions.academic_class_id)
                  AND (
                      attendance_sessions.section IS NULL
                      OR trim(attendance_sessions.section) = ''
                      OR upper(trim(attendance_sessions.section)) = upper(coalesce(se.section, s.section, 'A'))
                  )
            )
        )
        OR faculty_id IN (SELECT id FROM public.faculty WHERE auth_user_id = auth.uid())
        OR public.is_admin()
    );

-- Fix Approved faculty create own sessions policy to allow NULL/empty section normalization safely
DROP POLICY IF EXISTS "Approved faculty create own sessions" ON public.attendance_sessions;
CREATE POLICY "Approved faculty create own sessions"
    ON public.attendance_sessions FOR INSERT
    WITH CHECK (
        faculty_id IN (
            SELECT id FROM public.faculty
            WHERE auth_user_id = auth.uid() AND approval_status = 'APPROVED'
        )
        AND EXISTS (
            SELECT 1 FROM public.faculty_subjects fs
            JOIN public.subjects sub ON sub.id = fs.subject_id
            WHERE fs.faculty_id = attendance_sessions.faculty_id
              AND fs.subject_id = attendance_sessions.subject_id
              AND fs.academic_class_id = attendance_sessions.academic_class_id
              AND fs.approval_status = 'APPROVED'
              AND COALESCE(sub.is_active, TRUE) = TRUE
              AND (fs.section IS NULL OR COALESCE(upper(trim(fs.section)), '') = COALESCE(upper(trim(attendance_sessions.section)), ''))
        )
    );

-- Break circular RLS recursion (42P17) between public.students and public.student_enrollments
-- introduced across migrations 002 & 005 by encapsulating cross-table ownership lookups in
-- SECURITY DEFINER helpers.
CREATE OR REPLACE FUNCTION public.my_student_id()
RETURNS UUID
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = pg_catalog, public, pg_temp
AS $$
    SELECT s.id
    FROM public.students s
    WHERE s.auth_user_id = auth.uid()
    LIMIT 1;
$$;

REVOKE ALL ON FUNCTION public.my_student_id() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.my_student_id() TO authenticated;

CREATE OR REPLACE FUNCTION public.is_approved_faculty_for_student(p_student_id UUID)
RETURNS BOOLEAN
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = pg_catalog, public, pg_temp
AS $$
    SELECT EXISTS (
        SELECT 1
        FROM public.student_enrollments se
        JOIN public.faculty_subjects fs ON fs.academic_class_id = se.academic_class_id
        JOIN public.faculty f ON f.id = fs.faculty_id
        WHERE se.student_id = p_student_id
          AND f.auth_user_id = auth.uid()
          AND f.approval_status = 'APPROVED'
          AND fs.approval_status = 'APPROVED'
          AND (fs.section IS NULL OR upper(trim(fs.section)) = upper(coalesce(se.section, 'A')))
    );
$$;

REVOKE ALL ON FUNCTION public.is_approved_faculty_for_student(UUID) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.is_approved_faculty_for_student(UUID) TO authenticated;

DROP POLICY IF EXISTS "Approved faculty view assigned students" ON public.students;
CREATE POLICY "Approved faculty view assigned students"
    ON public.students FOR SELECT
    USING (
        auth.uid() = auth_user_id
        OR public.is_admin()
        OR public.is_approved_faculty_for_student(students.id)
    );

DROP POLICY IF EXISTS "Students read own enrollment" ON public.student_enrollments;
CREATE POLICY "Students read own enrollment"
    ON public.student_enrollments FOR SELECT
    USING (
        student_id = public.my_student_id()
        OR public.is_admin()
        OR EXISTS (
            SELECT 1 FROM public.faculty f
            JOIN public.faculty_subjects fs ON fs.faculty_id = f.id
            WHERE f.auth_user_id = auth.uid()
              AND f.approval_status = 'APPROVED'
              AND fs.approval_status = 'APPROVED'
              AND fs.academic_class_id = student_enrollments.academic_class_id
              AND (fs.section IS NULL OR upper(trim(fs.section)) = upper(coalesce(student_enrollments.section, 'A')))
        )
    );

DROP POLICY IF EXISTS "Students insert own enrollment" ON public.student_enrollments;
CREATE POLICY "Students insert own enrollment"
    ON public.student_enrollments FOR INSERT
    WITH CHECK (
        public.is_admin()
        OR student_id = public.my_student_id()
    );

DROP POLICY IF EXISTS "Students update own enrollment" ON public.student_enrollments;
CREATE POLICY "Students update own enrollment"
    ON public.student_enrollments FOR UPDATE
    USING (
        public.is_admin()
        OR student_id = public.my_student_id()
    )
    WITH CHECK (
        public.is_admin()
        OR student_id = public.my_student_id()
    );

-- Ensure Admin can read all students and enrollments
DROP POLICY IF EXISTS "Admin manage all students" ON public.students;
CREATE POLICY "Admin manage all students"
    ON public.students FOR ALL
    USING (public.is_admin())
    WITH CHECK (public.is_admin());

-- ----------------------------------------------------------------------------
-- 2. IMPROVED get_my_auth_profile() (always hydrates assignment & subject info)
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.get_my_auth_profile()
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public, auth, pg_temp
AS $$
DECLARE
    v_uid UUID := auth.uid();
    v_role TEXT;
    v_stu RECORD;
    v_fac RECORD;
    v_class_id UUID;
    v_enr_section TEXT;
    v_face_enrolled BOOLEAN := FALSE;
    v_assigns JSONB := '[]'::jsonb;
BEGIN
    IF v_uid IS NULL THEN
        RETURN jsonb_build_object('found', FALSE, 'error', 'Not authenticated.');
    END IF;

    SELECT role INTO v_role FROM public.user_roles WHERE auth_user_id = v_uid LIMIT 1;

    SELECT * INTO v_stu FROM public.students WHERE auth_user_id = v_uid LIMIT 1;
    IF FOUND THEN
        SELECT academic_class_id, section INTO v_class_id, v_enr_section
        FROM public.student_enrollments
        WHERE student_id = v_stu.id
        ORDER BY created_at DESC
        LIMIT 1;

        SELECT EXISTS (
            SELECT 1 FROM public.face_profiles
            WHERE student_id = v_stu.id AND consent_status = 'granted'
        ) INTO v_face_enrolled;

        RETURN jsonb_build_object(
            'found', TRUE,
            'role', 'student',
            'id', v_stu.id,
            'auth_user_id', v_uid,
            'name', v_stu.full_name,
            'full_name', v_stu.full_name,
            'email', v_stu.email,
            'roll_no', v_stu.roll_number,
            'roll_number', v_stu.roll_number,
            'phone', v_stu.phone,
            'department', v_stu.department,
            'branch', v_stu.branch,
            'academic_year', v_stu.academic_year,
            'semester', v_stu.semester,
            'section', COALESCE(v_enr_section, v_stu.section, 'A'),
            'academic_class_id', v_class_id,
            'curriculum_version', COALESCE(v_stu.curriculum_version, 'IIITNR-BTech-v1'),
            'selected_minor_stream', v_stu.selected_minor_stream,
            'face_enrolled', v_face_enrolled
        );
    END IF;

    SELECT * INTO v_fac FROM public.faculty WHERE auth_user_id = v_uid LIMIT 1;
    IF FOUND THEN
        SELECT COALESCE(jsonb_agg(jsonb_build_object(
            'id', fs.id,
            'faculty_id', fs.faculty_id,
            'subject_id', fs.subject_id,
            'academic_class_id', fs.academic_class_id,
            'section', fs.section,
            'approval_status', fs.approval_status,
            'created_at', fs.created_at,
            'subject_code', COALESCE(s.subject_code, s.code),
            'subject_name', COALESCE(s.subject_name, s.name, fs.subject_id),
            'subject_type', COALESCE(s.subject_type, 'Theory'),
            'location', COALESCE(s.location, s.room, ''),
            'is_active', COALESCE(s.is_active, TRUE),
            'academic_year', COALESCE(ac.academic_year, s.academic_year),
            'branch', COALESCE(ac.branch, s.branch),
            'semester', COALESCE(ac.semester, s.semester)
        ) ORDER BY COALESCE(ac.academic_year, s.academic_year), COALESCE(ac.branch, s.branch), COALESCE(ac.semester, s.semester)), '[]'::jsonb)
        INTO v_assigns
        FROM public.faculty_subjects fs
        LEFT JOIN public.subjects s ON s.id = fs.subject_id
        LEFT JOIN public.academic_classes ac ON ac.id = fs.academic_class_id
        WHERE fs.faculty_id = v_fac.id;

        RETURN jsonb_build_object(
            'found', TRUE,
            'role', 'faculty',
            'id', v_fac.id,
            'auth_user_id', v_uid,
            'name', v_fac.full_name,
            'full_name', v_fac.full_name,
            'email', v_fac.email,
            'employee_id', v_fac.employee_id,
            'phone', v_fac.phone,
            'department', v_fac.department,
            'approval_status', v_fac.approval_status,
            'assignments', v_assigns
        );
    END IF;

    IF v_role = 'admin' THEN
        RETURN jsonb_build_object(
            'found', TRUE,
            'role', 'admin',
            'id', v_uid,
            'auth_user_id', v_uid,
            'name', 'University Administrator',
            'email', (SELECT email FROM auth.users WHERE id = v_uid)
        );
    END IF;

    RETURN jsonb_build_object('found', FALSE, 'error', 'Profile not found for authenticated user.');
END;
$$;

REVOKE ALL ON FUNCTION public.get_my_auth_profile() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_my_auth_profile() TO authenticated;

-- ----------------------------------------------------------------------------
-- 3. STUDENT ELECTIVES, MINOR STREAM, ACADEMIC CLASS & REQUEST APPROVAL RPCs
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.save_student_electives_and_minor(
    p_student_id UUID,
    p_optional_subject_ids TEXT[] DEFAULT '{}'::TEXT[],
    p_minor_stream TEXT DEFAULT NULL
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public, pg_temp
AS $$
DECLARE
    v_stu RECORD;
    v_class_id UUID;
    v_minor_clean TEXT := NULLIF(trim(COALESCE(p_minor_stream, '')), '');
    v_cur_ver TEXT;
    v_sid TEXT;
    v_opt_count INTEGER := 0;
BEGIN
    IF auth.uid() IS NULL THEN
        RAISE EXCEPTION 'Authentication required.';
    END IF;

    SELECT * INTO v_stu FROM public.students WHERE id = p_student_id;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'Student profile not found.';
    END IF;

    IF v_stu.auth_user_id <> auth.uid() AND NOT public.is_admin() THEN
        RAISE EXCEPTION 'Unauthorized: Cannot update another student''s subjects.';
    END IF;

    v_cur_ver := COALESCE(NULLIF(trim(v_stu.curriculum_version), ''), 'IIITNR-BTech-v1');

    IF v_minor_clean IS NOT NULL AND NOT EXISTS (
        SELECT 1 FROM public.minor_streams ms
        WHERE ms.stream_name = v_minor_clean AND ms.is_active = TRUE
    ) THEN
        RAISE EXCEPTION 'Minor stream % is not active or does not exist.', v_minor_clean;
    END IF;

    SELECT academic_class_id INTO v_class_id
    FROM public.student_enrollments
    WHERE student_id = p_student_id
    ORDER BY created_at DESC
    LIMIT 1;

    IF v_class_id IS NULL THEN
        INSERT INTO public.academic_classes (academic_year, branch, semester, section)
        VALUES (v_stu.academic_year, v_stu.branch, v_stu.semester, NULL)
        ON CONFLICT (academic_year, branch, semester) DO NOTHING;

        SELECT id INTO v_class_id
        FROM public.academic_classes
        WHERE academic_year = v_stu.academic_year AND branch = v_stu.branch AND semester = v_stu.semester
        LIMIT 1;

        INSERT INTO public.student_enrollments (student_id, academic_class_id, section)
        VALUES (p_student_id, v_class_id, COALESCE(v_stu.section, 'A'))
        ON CONFLICT (student_id, academic_class_id) DO NOTHING;
    END IF;

    -- Update minor stream preference and clear old specific minor-stream courses
    UPDATE public.students
    SET selected_minor_stream = v_minor_clean
    WHERE id = p_student_id;

    DELETE FROM public.student_subjects ss
    WHERE ss.student_id = p_student_id
      AND ss.subject_id IN (
          SELECT s.id FROM public.subjects s
          WHERE s.minor_stream IS NOT NULL AND trim(s.minor_stream) <> ''
      );

    -- Ensure compulsory curriculum subjects remain enrolled
    INSERT INTO public.student_subjects (student_id, subject_id, academic_class_id, approval_status)
    SELECT p_student_id, s.id, COALESCE(s.academic_class_id, v_class_id), 'APPROVED'
    FROM public.subjects s
    WHERE s.academic_class_id = v_class_id
      AND COALESCE(s.is_active, TRUE) = TRUE
      AND COALESCE(s.is_compulsory, TRUE) = TRUE
      AND (s.minor_stream IS NULL OR trim(s.minor_stream) = '')
      AND COALESCE(s.curriculum_version, 'IIITNR-BTech-v1') = v_cur_ver
    ON CONFLICT (student_id, subject_id, academic_class_id) DO NOTHING;

    -- Enroll new minor stream course(s) for this class if selected
    IF v_minor_clean IS NOT NULL THEN
        INSERT INTO public.student_subjects (student_id, subject_id, academic_class_id, approval_status)
        SELECT p_student_id, s.id, COALESCE(s.academic_class_id, v_class_id), 'APPROVED'
        FROM public.subjects s
        WHERE s.academic_class_id = v_class_id
          AND COALESCE(s.is_active, TRUE) = TRUE
          AND s.minor_stream = v_minor_clean
          AND COALESCE(s.curriculum_version, 'IIITNR-BTech-v1') = v_cur_ver
        ON CONFLICT (student_id, subject_id, academic_class_id) DO NOTHING;
    END IF;

    -- Replace only non-compulsory, non-minor-stream optional selections in current class
    -- (preserving any Admin-approved subject_requests!)
    DELETE FROM public.student_subjects ss
    WHERE ss.student_id = p_student_id
      AND ss.academic_class_id = v_class_id
      AND ss.subject_id IN (
          SELECT s.id FROM public.subjects s
          WHERE COALESCE(s.is_compulsory, TRUE) = FALSE
            AND (s.minor_stream IS NULL OR trim(s.minor_stream) = '')
      )
      AND NOT EXISTS (
          SELECT 1 FROM public.subject_requests sr
          WHERE sr.student_id = p_student_id
            AND sr.status = 'APPROVED'
            AND sr.approved_subject_id = ss.subject_id
      );

    IF p_optional_subject_ids IS NOT NULL THEN
        FOREACH v_sid IN ARRAY p_optional_subject_ids
        LOOP
            IF EXISTS (
                SELECT 1 FROM public.subjects s
                WHERE s.id = v_sid
                  AND s.academic_class_id = v_class_id
                  AND COALESCE(s.is_active, TRUE) = TRUE
            ) THEN
                INSERT INTO public.student_subjects (student_id, subject_id, academic_class_id, approval_status)
                VALUES (p_student_id, v_sid, v_class_id, 'APPROVED')
                ON CONFLICT (student_id, subject_id, academic_class_id) DO NOTHING;
                v_opt_count := v_opt_count + 1;
            END IF;
        END LOOP;
    END IF;

    RETURN jsonb_build_object(
        'saved_optional_count', v_opt_count,
        'minor_stream', v_minor_clean,
        'academic_class_id', v_class_id
    );
END;
$$;

REVOKE ALL ON FUNCTION public.save_student_electives_and_minor(UUID, TEXT[], TEXT) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.save_student_electives_and_minor(UUID, TEXT[], TEXT) TO authenticated;

CREATE OR REPLACE FUNCTION public.update_student_academic_class(
    p_student_id UUID,
    p_branch TEXT,
    p_semester TEXT,
    p_section TEXT,
    p_academic_year TEXT DEFAULT NULL
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public, pg_temp
AS $$
DECLARE
    v_stu RECORD;
    v_branch_clean TEXT := upper(trim(p_branch));
    v_sem_clean TEXT := trim(p_semester);
    v_sec_clean TEXT := upper(COALESCE(NULLIF(trim(p_section), ''), 'A'));
    v_year TEXT;
    v_class_id UUID;
    v_cur_ver TEXT;
    v_enrolled_count INTEGER := 0;
BEGIN
    IF auth.uid() IS NULL THEN
        RAISE EXCEPTION 'Authentication required.';
    END IF;

    SELECT * INTO v_stu FROM public.students WHERE id = p_student_id;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'Student profile not found.';
    END IF;

    IF v_stu.auth_user_id <> auth.uid() AND NOT public.is_admin() THEN
        RAISE EXCEPTION 'Unauthorized: Cannot update another student''s academic class.';
    END IF;

    IF v_sem_clean NOT IN ('1','2','3','4','5','6','7','8') THEN
        RAISE EXCEPTION 'Invalid semester (1-8).';
    END IF;

    v_year := CASE
        WHEN v_sem_clean IN ('1','2') THEN '1st Year'
        WHEN v_sem_clean IN ('3','4') THEN '2nd Year'
        WHEN v_sem_clean IN ('5','6') THEN '3rd Year'
        ELSE '4th Year'
    END;

    IF NULLIF(trim(COALESCE(p_academic_year, '')), '') IS NOT NULL THEN
        IF trim(p_academic_year) <> v_year THEN
            RAISE EXCEPTION 'Semester % does not belong to %.', v_sem_clean, p_academic_year;
        END IF;
    END IF;

    INSERT INTO public.academic_classes (academic_year, branch, semester, section)
    VALUES (v_year, v_branch_clean, v_sem_clean, NULL)
    ON CONFLICT (academic_year, branch, semester) DO NOTHING;

    SELECT id INTO v_class_id
    FROM public.academic_classes
    WHERE academic_year = v_year AND branch = v_branch_clean AND semester = v_sem_clean
    LIMIT 1;

    UPDATE public.students
    SET branch = v_branch_clean,
        department = v_branch_clean,
        academic_year = v_year,
        semester = v_sem_clean,
        section = v_sec_clean
    WHERE id = p_student_id;

    DELETE FROM public.student_enrollments WHERE student_id = p_student_id;
    INSERT INTO public.student_enrollments (student_id, academic_class_id, section)
    VALUES (p_student_id, v_class_id, v_sec_clean);

    v_cur_ver := COALESCE(NULLIF(trim(v_stu.curriculum_version), ''), 'IIITNR-BTech-v1');

    INSERT INTO public.student_subjects (student_id, subject_id, academic_class_id, approval_status)
    SELECT p_student_id, s.id, COALESCE(s.academic_class_id, v_class_id), 'APPROVED'
    FROM public.subjects s
    WHERE s.branch = v_branch_clean
      AND s.semester = v_sem_clean
      AND (s.academic_year = v_year OR s.academic_year IS NULL)
      AND COALESCE(s.curriculum_version, 'IIITNR-BTech-v1') = v_cur_ver
      AND COALESCE(s.is_active, TRUE) = TRUE
      AND COALESCE(s.is_compulsory, TRUE) = TRUE
      AND (s.minor_stream IS NULL OR trim(s.minor_stream) = '')
    ON CONFLICT (student_id, subject_id, academic_class_id) DO NOTHING;

    IF NULLIF(trim(COALESCE(v_stu.selected_minor_stream, '')), '') IS NOT NULL THEN
        INSERT INTO public.student_subjects (student_id, subject_id, academic_class_id, approval_status)
        SELECT p_student_id, s.id, COALESCE(s.academic_class_id, v_class_id), 'APPROVED'
        FROM public.subjects s
        WHERE s.academic_class_id = v_class_id
          AND COALESCE(s.is_active, TRUE) = TRUE
          AND s.minor_stream = trim(v_stu.selected_minor_stream)
          AND COALESCE(s.curriculum_version, 'IIITNR-BTech-v1') = v_cur_ver
        ON CONFLICT (student_id, subject_id, academic_class_id) DO NOTHING;
    END IF;

    SELECT COUNT(*) INTO v_enrolled_count
    FROM public.student_subjects
    WHERE student_id = p_student_id AND academic_class_id = v_class_id AND approval_status = 'APPROVED';

    RETURN jsonb_build_object(
        'academic_class_id', v_class_id,
        'academic_year', v_year,
        'branch', v_branch_clean,
        'semester', v_sem_clean,
        'section', v_sec_clean,
        'enrolled_count', v_enrolled_count
    );
END;
$$;

REVOKE ALL ON FUNCTION public.update_student_academic_class(UUID, TEXT, TEXT, TEXT, TEXT) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.update_student_academic_class(UUID, TEXT, TEXT, TEXT, TEXT) TO authenticated;

-- Updated Admin Subject Request Review RPCs (handles blank code, curriculum_version, match & reject)
CREATE OR REPLACE FUNCTION public.admin_approve_subject_request_new(
    p_request_id UUID,
    p_subject_code TEXT,
    p_subject_name TEXT DEFAULT NULL,
    p_subject_type TEXT DEFAULT NULL,
    p_location TEXT DEFAULT 'Room 101',
    p_reviewer TEXT DEFAULT 'admin'
)
RETURNS TEXT
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public, pg_temp
AS $$
DECLARE
    v_req public.subject_requests%ROWTYPE;
    v_class_id UUID;
    v_new_sub_id TEXT;
    v_name TEXT;
    v_type TEXT;
    v_code_clean TEXT;
    v_legacy_code TEXT;
    v_cur_ver TEXT;
    v_place TEXT;
BEGIN
    IF auth.uid() IS NULL OR NOT public.is_admin() THEN
        RAISE EXCEPTION 'Unauthorized: Admin privileges required.';
    END IF;

    SELECT * INTO v_req FROM public.subject_requests WHERE id = p_request_id FOR UPDATE;
    IF NOT FOUND OR v_req.status <> 'PENDING' THEN
        RAISE EXCEPTION 'Request not found or already reviewed.';
    END IF;

    v_name := COALESCE(NULLIF(TRIM(p_subject_name), ''), v_req.suggested_subject_name);
    v_type := COALESCE(NULLIF(TRIM(p_subject_type), ''), v_req.subject_type, 'Theory');
    v_code_clean := NULLIF(UPPER(TRIM(COALESCE(p_subject_code, v_req.suggested_subject_code, ''))), '');
    v_place := COALESCE(NULLIF(TRIM(p_location), ''), 'Room 101');

    SELECT COALESCE(NULLIF(TRIM(s.curriculum_version), ''), 'IIITNR-BTech-v1')
    INTO v_cur_ver
    FROM public.students s WHERE s.id = v_req.student_id;
    v_cur_ver := COALESCE(v_cur_ver, 'IIITNR-BTech-v1');

    INSERT INTO public.academic_classes (academic_year, branch, semester, section)
    VALUES (v_req.academic_year, upper(trim(v_req.branch)), v_req.semester, NULL)
    ON CONFLICT (academic_year, branch, semester) DO NOTHING;

    SELECT id INTO v_class_id
    FROM public.academic_classes
    WHERE academic_year = v_req.academic_year
      AND branch = upper(trim(v_req.branch))
      AND semester = v_req.semester
    LIMIT 1;

    IF v_code_clean IS NOT NULL AND EXISTS (
        SELECT 1 FROM public.subjects s
        WHERE s.academic_class_id = v_class_id
          AND lower(COALESCE(s.subject_code, s.code, '')) = lower(v_code_clean)
    ) THEN
        RAISE EXCEPTION 'Subject code % already exists in this class.', v_code_clean;
    END IF;

    v_new_sub_id := 'sub_' || replace(gen_random_uuid()::TEXT, '-', '');
    v_legacy_code := COALESCE(v_code_clean, 'TBD-' || upper(trim(v_req.branch)) || '-' || v_req.semester || '-' || substr(replace(gen_random_uuid()::TEXT, '-', ''), 1, 6));

    INSERT INTO public.subjects (
        id, code, name, subject_code, subject_name, academic_class_id,
        branch, academic_year, semester, subject_type, location, room,
        is_active, faculty_name, department, subject_category, is_compulsory,
        curriculum_version, needs_admin_verification
    ) VALUES (
        v_new_sub_id, v_legacy_code, v_name, v_code_clean, v_name, v_class_id,
        upper(trim(v_req.branch)), v_req.academic_year, v_req.semester, v_type, v_place, v_place,
        TRUE, '', upper(trim(v_req.branch)),
        CASE WHEN v_type = 'Elective' THEN 'Elective' ELSE 'Compulsory' END,
        (v_type <> 'Elective'),
        v_cur_ver,
        (v_code_clean IS NULL)
    );

    INSERT INTO public.student_subjects (student_id, subject_id, academic_class_id, approval_status)
    VALUES (v_req.student_id, v_new_sub_id, v_class_id, 'APPROVED')
    ON CONFLICT (student_id, subject_id, academic_class_id) DO UPDATE SET approval_status = 'APPROVED';

    UPDATE public.subject_requests
    SET status = 'APPROVED',
        approved_subject_id = v_new_sub_id,
        reviewed_by = p_reviewer,
        reviewed_at = NOW()
    WHERE id = p_request_id;

    RETURN v_new_sub_id;
END;
$$;

REVOKE ALL ON FUNCTION public.admin_approve_subject_request_new(UUID, TEXT, TEXT, TEXT, TEXT, TEXT) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.admin_approve_subject_request_new(UUID, TEXT, TEXT, TEXT, TEXT, TEXT) TO authenticated;

CREATE OR REPLACE FUNCTION public.admin_approve_subject_request_match(
    p_request_id UUID,
    p_existing_subject_id TEXT,
    p_reviewer TEXT DEFAULT 'admin'
)
RETURNS TEXT
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public, pg_temp
AS $$
DECLARE
    v_req public.subject_requests%ROWTYPE;
    v_sub RECORD;
    v_req_class_id UUID;
BEGIN
    IF auth.uid() IS NULL OR NOT public.is_admin() THEN
        RAISE EXCEPTION 'Unauthorized: Admin privileges required.';
    END IF;

    SELECT * INTO v_req FROM public.subject_requests WHERE id = p_request_id FOR UPDATE;
    IF NOT FOUND OR v_req.status <> 'PENDING' THEN
        RAISE EXCEPTION 'Pending subject request not found.';
    END IF;

    SELECT id, academic_class_id, COALESCE(subject_code, code) AS s_code,
           COALESCE(subject_name, name) AS s_name, COALESCE(is_active, TRUE) AS is_active
    INTO v_sub
    FROM public.subjects
    WHERE id = p_existing_subject_id;

    IF NOT FOUND OR NOT v_sub.is_active THEN
        RAISE EXCEPTION 'Selected official subject does not exist or is inactive.';
    END IF;

    SELECT id INTO v_req_class_id
    FROM public.academic_classes
    WHERE academic_year = v_req.academic_year
      AND branch = upper(trim(v_req.branch))
      AND semester = v_req.semester
    LIMIT 1;

    IF v_req_class_id IS NULL OR v_req_class_id <> v_sub.academic_class_id THEN
        RAISE EXCEPTION 'That official subject belongs to a different year, branch, or semester than this request.';
    END IF;

    INSERT INTO public.student_subjects (student_id, subject_id, academic_class_id, approval_status)
    VALUES (v_req.student_id, v_sub.id, v_sub.academic_class_id, 'APPROVED')
    ON CONFLICT (student_id, subject_id, academic_class_id) DO UPDATE SET approval_status = 'APPROVED';

    UPDATE public.subject_requests
    SET status = 'APPROVED',
        approved_subject_id = v_sub.id,
        reviewed_by = p_reviewer,
        reviewed_at = NOW()
    WHERE id = p_request_id;

    RETURN v_sub.id;
END;
$$;

REVOKE ALL ON FUNCTION public.admin_approve_subject_request_match(UUID, TEXT, TEXT) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.admin_approve_subject_request_match(UUID, TEXT, TEXT) TO authenticated;

CREATE OR REPLACE FUNCTION public.admin_reject_subject_request(
    p_request_id UUID,
    p_rejection_reason TEXT,
    p_reviewer TEXT DEFAULT 'admin'
)
RETURNS BOOLEAN
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public, pg_temp
AS $$
BEGIN
    IF auth.uid() IS NULL OR NOT public.is_admin() THEN
        RAISE EXCEPTION 'Unauthorized: Admin privileges required.';
    END IF;

    IF length(trim(COALESCE(p_rejection_reason, ''))) < 3 THEN
        RAISE EXCEPTION 'Please provide a clear rejection reason for the student.';
    END IF;

    UPDATE public.subject_requests
    SET status = 'REJECTED',
        rejection_reason = trim(p_rejection_reason),
        reviewed_by = p_reviewer,
        reviewed_at = NOW()
    WHERE id = p_request_id AND status = 'PENDING';

    RETURN FOUND;
END;
$$;

REVOKE ALL ON FUNCTION public.admin_reject_subject_request(UUID, TEXT, TEXT) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.admin_reject_subject_request(UUID, TEXT, TEXT) TO authenticated;

-- ----------------------------------------------------------------------------
-- 4. ADMIN & DEMO ADMIN FACULTY ASSIGNMENT EDIT RPCs
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.demo_admin_edit_assignment(
    p_demo_key TEXT,
    p_assignment_id UUID,
    p_academic_year TEXT,
    p_branch TEXT,
    p_semester TEXT,
    p_subject_id TEXT,
    p_section TEXT DEFAULT NULL
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public, private, extensions, pg_temp
AS $$
DECLARE
    v_class_id UUID;
    v_branch TEXT := upper(trim(p_branch));
    v_sem TEXT := trim(p_semester);
    v_sec TEXT := NULLIF(upper(trim(COALESCE(p_section, ''))), '');
BEGIN
    IF p_demo_key IS NULL OR NOT EXISTS (
        SELECT 1 FROM private.attendease_demo_admin_config c
        WHERE c.singleton = TRUE
          AND c.key_sha256 = encode(digest(p_demo_key, 'sha256'), 'hex')
    ) THEN
        RAISE EXCEPTION 'Unauthorized demo Admin capability.';
    END IF;

    SELECT id INTO v_class_id
    FROM public.academic_classes
    WHERE academic_year = p_academic_year AND branch = v_branch AND semester = v_sem
    LIMIT 1;

    IF v_class_id IS NULL OR NOT EXISTS (
        SELECT 1 FROM public.subjects s
        WHERE s.id = p_subject_id AND s.academic_class_id = v_class_id AND COALESCE(s.is_active, TRUE) = TRUE
    ) THEN
        RAISE EXCEPTION 'Selected subject is not active in the requested academic class.';
    END IF;

    UPDATE public.faculty_subjects
    SET subject_id = p_subject_id,
        academic_class_id = v_class_id,
        section = v_sec
    WHERE id = p_assignment_id;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'Teaching assignment not found.';
    END IF;

    RETURN jsonb_build_object('id', p_assignment_id, 'academic_class_id', v_class_id, 'subject_id', p_subject_id, 'section', v_sec);
END;
$$;

REVOKE ALL ON FUNCTION public.demo_admin_edit_assignment(TEXT, UUID, TEXT, TEXT, TEXT, TEXT, TEXT) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.demo_admin_edit_assignment(TEXT, UUID, TEXT, TEXT, TEXT, TEXT, TEXT) TO anon, authenticated;

-- ----------------------------------------------------------------------------
-- 5. ELIGIBLE STUDENT ROSTER, LIVE ATTENDANCE RECORDING & OVERRIDE RPCs
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.get_assignment_eligible_students(
    p_academic_class_id UUID,
    p_section TEXT DEFAULT NULL,
    p_subject_id TEXT DEFAULT NULL
)
RETURNS TABLE (
    id UUID,
    name TEXT,
    roll_no TEXT,
    email TEXT,
    branch TEXT,
    academic_year TEXT,
    semester TEXT,
    section TEXT,
    overall_pct NUMERIC,
    face_enrolled BOOLEAN
)
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = pg_catalog, public, pg_temp
AS $$
DECLARE
    v_uid UUID := auth.uid();
    v_sec TEXT := NULLIF(upper(trim(COALESCE(p_section, ''))), '');
    v_authorized BOOLEAN := FALSE;
BEGIN
    IF v_uid IS NULL THEN
        RAISE EXCEPTION 'Authentication required.';
    END IF;

    IF public.is_admin() THEN
        v_authorized := TRUE;
    ELSE
        SELECT EXISTS (
            SELECT 1
            FROM public.faculty f
            JOIN public.faculty_subjects fs ON fs.faculty_id = f.id
            WHERE f.auth_user_id = v_uid
              AND f.approval_status = 'APPROVED'
              AND fs.approval_status = 'APPROVED'
              AND fs.academic_class_id = p_academic_class_id
              AND (p_subject_id IS NULL OR fs.subject_id = p_subject_id)
              AND (fs.section IS NULL OR v_sec IS NULL OR upper(trim(fs.section)) = v_sec)
        ) INTO v_authorized;
    END IF;

    IF NOT v_authorized THEN
        RAISE EXCEPTION 'Unauthorized: Approved faculty assignment or Admin role required.';
    END IF;

    RETURN QUERY
    SELECT
        s.id,
        s.full_name AS name,
        s.roll_number AS roll_no,
        s.email,
        s.branch,
        s.academic_year,
        s.semester,
        COALESCE(se.section, s.section, 'A') AS section,
        s.overall_pct,
        EXISTS (
            SELECT 1 FROM public.face_profiles fp
            WHERE fp.student_id = s.id AND fp.consent_status = 'granted'
        ) AS face_enrolled
    FROM public.student_enrollments se
    JOIN public.students s ON s.id = se.student_id
    WHERE se.academic_class_id = p_academic_class_id
      AND (v_sec IS NULL OR upper(trim(COALESCE(se.section, s.section, 'A'))) = v_sec)
      AND (
          p_subject_id IS NULL
          OR EXISTS (
              SELECT 1 FROM public.student_subjects ss
              JOIN public.subjects subj ON subj.id = ss.subject_id
              WHERE ss.student_id = s.id
                AND ss.subject_id = p_subject_id
                AND ss.academic_class_id = se.academic_class_id
                AND ss.approval_status = 'APPROVED'
                AND COALESCE(subj.is_active, TRUE) = TRUE
          )
      )
    ORDER BY COALESCE(se.section, s.section, 'A') ASC, s.roll_number ASC;
END;
$$;

REVOKE ALL ON FUNCTION public.get_assignment_eligible_students(UUID, TEXT, TEXT) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_assignment_eligible_students(UUID, TEXT, TEXT) TO authenticated;

CREATE OR REPLACE FUNCTION public.record_verified_attendance(
    p_student_id UUID,
    p_session_id TEXT,
    p_token_hash TEXT,
    p_verification_method TEXT,
    p_confidence_score NUMERIC,
    p_liveness_score NUMERIC,
    p_network_ip TEXT DEFAULT '127.0.0.1'
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public, pg_temp
AS $$
DECLARE
    v_uid UUID := auth.uid();
    v_stu RECORD;
    v_sess RECORD;
    v_stu_sec TEXT;
    v_sess_sec TEXT;
    v_existing_status TEXT;
    v_rec_id UUID;
BEGIN
    IF v_uid IS NULL THEN
        RAISE EXCEPTION 'Authentication required.';
    END IF;

    SELECT s.*, se.academic_class_id AS enr_class_id, se.section AS enr_section
    INTO v_stu
    FROM public.students s
    LEFT JOIN public.student_enrollments se ON se.student_id = s.id
    WHERE s.id = p_student_id
    ORDER BY se.created_at DESC NULLS LAST
    LIMIT 1;

    IF NOT FOUND OR v_stu.auth_user_id <> v_uid THEN
        RAISE EXCEPTION 'Security violation: Authenticated identity mismatch.';
    END IF;

    SELECT * INTO v_sess FROM public.attendance_sessions WHERE id = p_session_id FOR UPDATE;
    IF NOT FOUND OR v_sess.status <> 'active' THEN
        RAISE EXCEPTION 'Invalid or inactive attendance session.';
    END IF;
    IF v_sess.expiry_time IS NOT NULL AND NOW() > v_sess.expiry_time THEN
        UPDATE public.attendance_sessions SET status = 'expired' WHERE id = p_session_id;
        RAISE EXCEPTION 'This attendance session window has expired.';
    END IF;

    IF v_sess.academic_class_id IS NOT NULL AND v_stu.enr_class_id <> v_sess.academic_class_id THEN
        RAISE EXCEPTION 'You are not enrolled in the Academic Year, Branch, or Semester for this session.';
    END IF;

    v_sess_sec := NULLIF(upper(trim(COALESCE(v_sess.section, ''))), '');
    v_stu_sec := upper(trim(COALESCE(v_stu.enr_section, v_stu.section, 'A')));
    IF v_sess_sec IS NOT NULL AND v_sess_sec <> v_stu_sec THEN
        RAISE EXCEPTION 'Your section (%) is not eligible for Section %.', v_stu_sec, v_sess_sec;
    END IF;

    IF NOT EXISTS (
        SELECT 1 FROM public.student_subjects ss
        JOIN public.subjects sub ON sub.id = ss.subject_id
        WHERE ss.student_id = p_student_id
          AND ss.subject_id = v_sess.subject_id
          AND ss.approval_status = 'APPROVED'
          AND COALESCE(sub.is_active, TRUE) = TRUE
          AND (v_sess.academic_class_id IS NULL OR ss.academic_class_id = v_sess.academic_class_id)
    ) THEN
        RAISE EXCEPTION 'You are not enrolled in this official subject.';
    END IF;

    IF NOT EXISTS (
        SELECT 1 FROM public.face_profiles fp
        WHERE fp.student_id = p_student_id AND fp.consent_status = 'granted'
    ) THEN
        RAISE EXCEPTION 'Face biometric profile not enrolled or consent revoked.';
    END IF;

    SELECT upper(ar.attendance_status) INTO v_existing_status
    FROM public.attendance_records ar
    WHERE ar.student_id = p_student_id AND ar.session_id = p_session_id
    LIMIT 1;

    IF FOUND THEN
        IF v_existing_status IN ('PRESENT', 'LATE') THEN
            RAISE EXCEPTION 'Duplicate attendance blocked: You have already marked attendance for this session.';
        END IF;
        RAISE EXCEPTION 'Attendance status % has already been recorded for this session. Contact your faculty to update it.', v_existing_status;
    END IF;

    IF EXISTS (
        SELECT 1 FROM public.qr_token_usage qtu
        WHERE qtu.student_id = p_student_id AND qtu.token_hash = p_token_hash
    ) THEN
        RAISE EXCEPTION 'This QR token has already been used. Please scan a fresh code.';
    END IF;

    INSERT INTO public.qr_token_usage (session_id, student_id, token_hash)
    VALUES (p_session_id, p_student_id, p_token_hash);

    INSERT INTO public.attendance_records (
        student_id, session_id, subject_id, faculty_id,
        attendance_status, verification_status, verification_method,
        confidence_score, liveness_score, network_ip
    ) VALUES (
        p_student_id, p_session_id, v_sess.subject_id, v_sess.faculty_id,
        'PRESENT', 'VERIFIED', p_verification_method,
        p_confidence_score, p_liveness_score, NULLIF(trim(COALESCE(p_network_ip, '')), '')::INET
    )
    RETURNING id INTO v_rec_id;

    RETURN jsonb_build_object(
        'record_id', v_rec_id,
        'student_id', p_student_id,
        'student_name', v_stu.full_name,
        'session_id', p_session_id,
        'subject_id', v_sess.subject_id,
        'subject_name', v_sess.subject_name,
        'faculty_id', v_sess.faculty_id,
        'attendance_status', 'PRESENT',
        'verification_status', 'VERIFIED',
        'timestamp', NOW()
    );
END;
$$;

REVOKE ALL ON FUNCTION public.record_verified_attendance(UUID, TEXT, TEXT, TEXT, NUMERIC, NUMERIC, TEXT) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.record_verified_attendance(UUID, TEXT, TEXT, TEXT, NUMERIC, NUMERIC, TEXT) TO authenticated;

CREATE OR REPLACE FUNCTION public.faculty_manual_mark_student(
    p_session_id TEXT,
    p_student_id UUID,
    p_status TEXT
)
RETURNS BOOLEAN
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public, pg_temp
AS $$
DECLARE
    v_uid UUID := auth.uid();
    v_sess RECORD;
    v_status TEXT := upper(trim(COALESCE(p_status, '')));
BEGIN
    IF v_uid IS NULL THEN
        RAISE EXCEPTION 'Authentication required.';
    END IF;
    IF v_status NOT IN ('PRESENT', 'ABSENT', 'LATE', 'EXCUSED') THEN
        RAISE EXCEPTION 'Invalid attendance status.';
    END IF;

    SELECT ats.* INTO v_sess
    FROM public.attendance_sessions ats
    JOIN public.faculty f ON f.id = ats.faculty_id
    WHERE ats.id = p_session_id
      AND (f.auth_user_id = v_uid OR public.is_admin());

    IF NOT FOUND THEN
        RETURN FALSE;
    END IF;

    IF v_sess.academic_class_id IS NOT NULL AND NOT EXISTS (
        SELECT 1 FROM public.get_assignment_eligible_students(v_sess.academic_class_id, v_sess.section, v_sess.subject_id) es
        WHERE es.id = p_student_id
    ) THEN
        RETURN FALSE;
    END IF;

    INSERT INTO public.attendance_records (
        student_id, session_id, subject_id, faculty_id,
        attendance_status, verification_status, verification_method
    ) VALUES (
        p_student_id, p_session_id, v_sess.subject_id, v_sess.faculty_id,
        v_status, 'MANUAL_OVERRIDE', 'Faculty Manual Override'
    )
    ON CONFLICT (student_id, session_id) DO UPDATE SET
        attendance_status = EXCLUDED.attendance_status,
        verification_status = 'MANUAL_OVERRIDE',
        verification_method = 'Faculty Manual Override',
        timestamp = NOW();

    RETURN TRUE;
END;
$$;

REVOKE ALL ON FUNCTION public.faculty_manual_mark_student(TEXT, UUID, TEXT) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.faculty_manual_mark_student(TEXT, UUID, TEXT) TO authenticated;

CREATE OR REPLACE FUNCTION public.resolve_manual_verification_request(
    p_request_id UUID,
    p_approved BOOLEAN,
    p_faculty_name TEXT
)
RETURNS BOOLEAN
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public, pg_temp
AS $$
DECLARE
    v_uid UUID := auth.uid();
    v_req RECORD;
    v_sess RECORD;
    v_eligible BOOLEAN := TRUE;
    v_marked BOOLEAN := FALSE;
BEGIN
    IF v_uid IS NULL THEN
        RAISE EXCEPTION 'Authentication required.';
    END IF;

    SELECT * INTO v_req FROM public.manual_verification_requests WHERE id = p_request_id FOR UPDATE;
    IF NOT FOUND OR v_req.status <> 'pending' THEN
        RETURN FALSE;
    END IF;

    SELECT ats.* INTO v_sess
    FROM public.attendance_sessions ats
    JOIN public.faculty f ON f.id = ats.faculty_id
    WHERE ats.id = v_req.session_id
      AND (f.auth_user_id = v_uid OR public.is_admin());

    IF NOT FOUND THEN
        RETURN FALSE;
    END IF;

    IF p_approved AND v_sess.academic_class_id IS NOT NULL THEN
        SELECT EXISTS (
            SELECT 1 FROM public.get_assignment_eligible_students(v_sess.academic_class_id, v_sess.section, v_sess.subject_id) es
            WHERE es.id = v_req.student_id
        ) INTO v_eligible;
        IF NOT v_eligible THEN
            UPDATE public.manual_verification_requests
            SET status = 'rejected', resolved_by = p_faculty_name, resolved_at = NOW()
            WHERE id = p_request_id;
            RETURN FALSE;
        END IF;
    END IF;

    IF p_approved THEN
        SELECT public.faculty_manual_mark_student(v_req.session_id, v_req.student_id, 'PRESENT') INTO v_marked;
        IF NOT COALESCE(v_marked, FALSE) THEN
            RETURN FALSE;
        END IF;
    END IF;

    UPDATE public.manual_verification_requests
    SET status = CASE WHEN p_approved THEN 'approved' ELSE 'rejected' END,
        resolved_by = p_faculty_name,
        resolved_at = NOW()
    WHERE id = p_request_id;

    RETURN TRUE;
END;
$$;

REVOKE ALL ON FUNCTION public.resolve_manual_verification_request(UUID, BOOLEAN, TEXT) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.resolve_manual_verification_request(UUID, BOOLEAN, TEXT) TO authenticated;

-- Admin student summary RPC (exposes face_enrolled boolean without face_embedding)
CREATE OR REPLACE FUNCTION public.get_admin_students_summary()
RETURNS TABLE (
    id UUID,
    auth_user_id UUID,
    full_name TEXT,
    roll_number TEXT,
    email TEXT,
    phone TEXT,
    department TEXT,
    branch TEXT,
    academic_year TEXT,
    semester TEXT,
    section TEXT,
    overall_pct NUMERIC,
    curriculum_version TEXT,
    selected_minor_stream TEXT,
    academic_class_id UUID,
    face_enrolled BOOLEAN,
    created_at TIMESTAMPTZ
)
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = pg_catalog, public, pg_temp
AS $$
BEGIN
    IF auth.uid() IS NULL OR NOT public.is_admin() THEN
        RAISE EXCEPTION 'Unauthorized: Admin privileges required.';
    END IF;

    RETURN QUERY
    SELECT
        s.id,
        s.auth_user_id,
        s.full_name,
        s.roll_number,
        s.email,
        s.phone,
        s.department,
        s.branch,
        s.academic_year,
        s.semester,
        COALESCE(se.section, s.section, 'A') AS section,
        s.overall_pct,
        COALESCE(s.curriculum_version, 'IIITNR-BTech-v1') AS curriculum_version,
        s.selected_minor_stream,
        se.academic_class_id,
        EXISTS (
            SELECT 1 FROM public.face_profiles fp
            WHERE fp.student_id = s.id AND fp.consent_status = 'granted'
        ) AS face_enrolled,
        s.created_at
    FROM public.students s
    LEFT JOIN public.student_enrollments se ON se.student_id = s.id
    ORDER BY s.full_name ASC;
END;
$$;

REVOKE ALL ON FUNCTION public.get_admin_students_summary() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_admin_students_summary() TO authenticated;

-- ----------------------------------------------------------------------------
-- 6. LEAST-PRIVILEGE TABLE GRANTS FOR RLS-PROTECTED ACCESS (FRESH DB COMPATIBILITY)
-- ----------------------------------------------------------------------------
-- Ensure TRUNCATE is never granted to client API roles on public tables.
REVOKE TRUNCATE ON ALL TABLES IN SCHEMA public FROM PUBLIC, anon, authenticated;

-- Unauthenticated (anon) callers may read only public active curriculum/catalogue lookups
-- needed during registration (RLS still hides inactive subjects/streams).
GRANT SELECT ON
    public.academic_classes,
    public.branches,
    public.configured_sections,
    public.curriculum_versions,
    public.minor_streams,
    public.subjects
TO anon;

-- Authenticated sessions operate under strict row-level security policies across app tables.
-- Note: public.face_profiles intentionally remains ungranted to anon/authenticated because
-- all biometric operations execute strictly via SECURITY DEFINER RPCs (Migration 007).
GRANT SELECT, INSERT, UPDATE, DELETE ON
    public.academic_classes,
    public.attendance_records,
    public.attendance_sessions,
    public.branches,
    public.configured_sections,
    public.curriculum_versions,
    public.faculty,
    public.faculty_subjects,
    public.manual_verification_requests,
    public.minor_streams,
    public.network_config,
    public.qr_token_usage,
    public.student_enrollments,
    public.student_subjects,
    public.students,
    public.subject_requests,
    public.subjects,
    public.user_roles
TO authenticated;

GRANT USAGE, SELECT ON ALL SEQUENCES IN SCHEMA public TO authenticated;
