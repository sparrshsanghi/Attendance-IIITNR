"""Supabase-backed official subject catalogue operations.

All calls use the caller's authenticated Supabase client so database RLS remains
the authority for admin and inactive-subject visibility.
"""

from __future__ import annotations

import uuid
from typing import Any, Dict, List, Optional


class SubjectCatalogueError(RuntimeError):
    """A remote catalogue operation failed or returned an invalid result."""


def _data(response: Any) -> List[Dict[str, Any]]:
    rows = getattr(response, "data", None)
    if rows is None and isinstance(response, dict):
        rows = response.get("data")
    if rows is None:
        return []
    if isinstance(rows, dict):
        return [rows]
    return [dict(row) for row in rows]


def _run(query: Any) -> List[Dict[str, Any]]:
    try:
        return _data(query.execute())
    except Exception as exc:
        raise SubjectCatalogueError(f"Supabase subject catalogue operation failed: {exc}") from exc


def _subjects(client: Any) -> List[Dict[str, Any]]:
    rows = _run(client.table("subjects").select("*"))
    classes = _run(client.table("academic_classes").select("id,academic_year,branch,semester"))
    class_map = {str(row["id"]): row for row in classes if row.get("id") is not None}
    for row in rows:
        class_row = class_map.get(str(row.get("academic_class_id")), {})
        row.setdefault("subject_code", row.get("code"))
        row.setdefault("subject_name", row.get("name"))
        row.setdefault("subject_type", "Theory")
        row.setdefault("subject_category", "Compulsory")
        row.setdefault("is_compulsory", True)
        row.setdefault("curriculum_version", "IIITNR-BTech-v1")
        row.setdefault("needs_admin_verification", False)
        row.setdefault("location", row.get("room") or "")
        for key in ("academic_year", "branch", "semester"):
            if not row.get(key):
                row[key] = class_row.get(key)
        row["is_active"] = bool(row.get("is_active", True))
        row["is_compulsory"] = bool(row.get("is_compulsory", True))
        row["needs_admin_verification"] = bool(row.get("needs_admin_verification", False))
    return rows


def _class_id(client: Any, year: str, branch: str, semester: str) -> str:
    rows = _run(
        client.table("academic_classes").select("id")
        .eq("academic_year", year).eq("branch", branch).eq("semester", str(semester))
    )
    if rows:
        return str(rows[0]["id"])
    rows = _run(client.table("academic_classes").insert({
        "academic_year": year, "branch": branch, "semester": str(semester), "section": None,
    }).select("id"))
    if not rows or not rows[0].get("id"):
        # A concurrent class creator may have won the unique-key race.
        rows = _run(
            client.table("academic_classes").select("id")
            .eq("academic_year", year).eq("branch", branch).eq("semester", str(semester))
        )
    if not rows or not rows[0].get("id"):
        raise SubjectCatalogueError("Could not resolve the academic class in Supabase.")
    return str(rows[0]["id"])


def list_for_class(client: Any, year: str, branch: str, semester: str, active_only: bool = True,
                   include_minor_courses: bool = False, curriculum_version: Optional[str] = None) -> List[Dict[str, Any]]:
    rows = [r for r in _subjects(client)
            if r.get("academic_year") == year and r.get("branch") == branch and str(r.get("semester")) == str(semester)]
    if active_only:
        rows = [r for r in rows if r["is_active"]]
    if not include_minor_courses:
        rows = [r for r in rows if not r.get("minor_stream")]
    if curriculum_version:
        rows = [r for r in rows if r.get("curriculum_version") == curriculum_version]
    return sorted(rows, key=lambda r: (not r["is_compulsory"], r.get("subject_name") or ""))


def list_catalog(client: Any, search_query: str = "", branch: Optional[str] = None,
                 academic_year: Optional[str] = None, semester: Optional[str] = None,
                 active_only: bool = False, subject_category: Optional[str] = None,
                 curriculum_version: Optional[str] = None, include_minor_courses: bool = True) -> List[Dict[str, Any]]:
    rows = _subjects(client)
    if active_only:
        rows = [r for r in rows if r["is_active"]]
    if not include_minor_courses:
        rows = [r for r in rows if not r.get("minor_stream")]
    if academic_year and academic_year != "All":
        rows = [r for r in rows if r.get("academic_year") == academic_year]
    if branch and branch != "All":
        rows = [r for r in rows if r.get("branch") == branch]
    if semester and semester != "All":
        rows = [r for r in rows if str(r.get("semester")) == str(semester)]
    if subject_category and subject_category != "All":
        rows = [r for r in rows if r.get("subject_category") == subject_category]
    if curriculum_version and curriculum_version != "All":
        rows = [r for r in rows if r.get("curriculum_version") == curriculum_version]
    needle = (search_query or "").strip().lower()
    if needle:
        rows = [r for r in rows if needle in " ".join(str(r.get(k) or "").lower()
                for k in ("subject_name", "subject_code", "minor_stream"))]
    return sorted(rows, key=lambda r: (r.get("curriculum_version") or "", r.get("academic_year") or "",
                                      r.get("branch") or "", int(r.get("semester") or 0),
                                      not r["is_compulsory"], r.get("subject_name") or ""))


def add_subject(client: Any, *, subject_code: str, subject_name: str, academic_year: str,
                branch: str, semester: str, room: str = "Room 101", location: Optional[str] = None,
                subject_type: str = "Theory", is_active: bool = True, credits: Optional[float] = None,
                subject_category: str = "Compulsory", is_compulsory: bool = True,
                minor_stream: Optional[str] = None, curriculum_version: str = "IIITNR-BTech-v1") -> str:
    cid = _class_id(client, academic_year, branch, semester)
    minor_stream = (minor_stream or "").strip() or None
    code = (subject_code or "").strip().upper() or None
    name = subject_name.strip()
    existing = [r for r in _subjects(client) if str(r.get("academic_class_id")) == cid
                and (str(r.get("subject_name") or "").lower() == name.lower()
                     and (r.get("minor_stream") or "") == (minor_stream or "")
                     and (r.get("curriculum_version") or "IIITNR-BTech-v1") == curriculum_version
                     or code and str(r.get("subject_code") or "").lower() == code.lower())]
    if existing:
        raise SubjectCatalogueError("A subject with this code or curriculum identity already exists in that class.")
    sid = f"sub_{uuid.uuid4().hex[:12]}"
    legacy_code = code or f"TBD-{branch}-{semester}-{uuid.uuid4().hex[:6].upper()}"
    place = (location or room or "Room 101").strip() or "Room 101"
    payload = {
        "id": sid, "code": legacy_code, "name": name, "faculty_name": "", "department": branch,
        "room": place, "total_held": 0, "subject_code": code, "subject_name": name,
        "academic_class_id": cid, "branch": branch, "academic_year": academic_year,
        "semester": str(semester), "subject_type": subject_type, "location": place,
        "is_active": bool(is_active), "credits": credits,
        "subject_category": "Minor" if minor_stream else subject_category,
        "is_compulsory": bool(is_compulsory and not minor_stream), "minor_stream": minor_stream,
        "curriculum_version": curriculum_version,
        "needs_admin_verification": code is None or credits is None,
    }
    result = _run(client.table("subjects").insert(payload).select("id"))
    if not result or result[0].get("id") != sid:
        raise SubjectCatalogueError("Supabase did not confirm that the subject was created.")
    return sid


def update_subject(client: Any, subject_id: str, *, subject_code: str, subject_name: str,
                   academic_year: str, branch: str, semester: str, subject_type: str,
                   location: str, is_active: bool, credits: Optional[float],
                   subject_category: str, is_compulsory: bool) -> None:
    rows = [r for r in _subjects(client) if str(r.get("id")) == str(subject_id)]
    if not rows:
        raise SubjectCatalogueError("Subject not found or not visible to this account.")
    old = rows[0]
    cid = _class_id(client, academic_year, branch, semester)
    if str(old.get("academic_class_id")) != cid:
        for table in ("faculty_subjects", "student_subjects", "attendance_sessions", "attendance_records"):
            refs = _run(client.table(table).select("id").eq("subject_id", subject_id).limit(1))
            if refs:
                raise SubjectCatalogueError("This subject is already assigned, enrolled, or referenced by attendance. Its year, branch, and semester cannot be changed; edit its other details or deactivate it.")
    code = (subject_code or "").strip().upper() or None
    legacy_code = code or old.get("code") or f"TBD-{uuid.uuid4().hex[:8].upper()}"
    name = subject_name.strip()
    place = (location or "").strip()
    final_credits = credits if credits is not None else old.get("credits")
    payload = {
        "code": legacy_code, "name": name, "subject_code": code, "subject_name": name,
        "academic_class_id": cid, "branch": branch, "academic_year": academic_year,
        "semester": str(semester), "department": branch,
        "subject_type": subject_type, "location": place, "room": place, "is_active": bool(is_active),
        "credits": final_credits, "subject_category": subject_category,
        "is_compulsory": bool(is_compulsory),
        "needs_admin_verification": code is None or final_credits is None,
    }
    result = _run(client.table("subjects").update(payload).eq("id", subject_id).select("id"))
    if not result:
        raise SubjectCatalogueError("Supabase did not confirm that the subject was updated.")


def set_active(client: Any, subject_id: str, is_active: bool) -> None:
    result = _run(client.table("subjects").update({"is_active": bool(is_active)})
                  .eq("id", subject_id).select("id"))
    if not result:
        raise SubjectCatalogueError("Subject not found or not visible to this account.")


def get_subjects_by_ids(client: Any, subject_ids: List[str]) -> Dict[str, Dict[str, Any]]:
    """Fetches subject metadata keyed by subject ID for a set of IDs."""
    wanted = {str(sid) for sid in (subject_ids or []) if sid}
    if not wanted:
        return {}
    rows = _subjects(client)
    return {str(row["id"]): row for row in rows if str(row.get("id")) in wanted}


def seed_official_curriculum(client: Any) -> Dict[str, int]:
    """Idempotently seeds official IIITNR branches, curriculum versions, minor streams, classes, and courses."""
    import services.curriculum_data as curriculum_data

    for br in curriculum_data.OFFICIAL_BRANCHES:
        existing_br = _run(client.table("branches").select("code").eq("code", br["code"]))
        if not existing_br:
            _run(client.table("branches").insert({
                "code": br["code"], "name": br["name"], "is_active": True,
            }))

    existing_cv = _run(client.table("curriculum_versions").select("version_code").eq("version_code", curriculum_data.CURRICULUM_VERSION))
    if not existing_cv:
        _run(client.table("curriculum_versions").insert({
            "version_code": curriculum_data.CURRICULUM_VERSION,
            "name": "IIIT Naya Raipur B.Tech Curriculum",
            "effective_from": "2024",
            "is_active": True,
        }))

    for ms_name in curriculum_data.MINOR_STREAMS:
        existing_ms = _run(client.table("minor_streams").select("stream_name").eq("stream_name", ms_name))
        if not existing_ms:
            _run(client.table("minor_streams").insert({
                "stream_name": ms_name,
                "description": f"Multidisciplinary Minor in {ms_name} (5 courses across Sem 3–7)",
                "is_active": True,
            }))

    existing_subs = _subjects(client)
    existing_keys = {
        (
            str(r.get("subject_name") or "").strip().lower(),
            str(r.get("academic_year") or ""),
            str(r.get("branch") or ""),
            str(r.get("semester") or ""),
            str(r.get("minor_stream") or ""),
            str(r.get("curriculum_version") or "IIITNR-BTech-v1"),
        )
        for r in existing_subs
    }
    class_cache: Dict[tuple, str] = {}
    added = 0
    for entry in curriculum_data.iter_curriculum_entries():
        key = (
            entry["subject_name"].strip().lower(),
            entry["academic_year"],
            entry["branch"],
            str(entry["semester"]),
            entry["minor_stream"] or "",
            entry["curriculum_version"],
        )
        if key in existing_keys:
            continue
        ck = (entry["academic_year"], entry["branch"], str(entry["semester"]))
        if ck not in class_cache:
            class_cache[ck] = _class_id(client, ck[0], ck[1], ck[2])
        cid = class_cache[ck]
        cid_key = f"cls_{ck[0][0]}y_{ck[1].lower()}_s{ck[2]}"
        sub_uid = f"curr_{uuid.uuid5(uuid.NAMESPACE_DNS, f'{key[0]}|{cid_key}|{key[4]}|{key[5]}').hex[:10]}"
        legacy_code = f"TBD-{ck[1]}-{ck[2]}-{sub_uid[-6:].upper()}"
        _run(client.table("subjects").insert({
            "id": sub_uid,
            "code": legacy_code,
            "name": entry["subject_name"],
            "faculty_name": "",
            "department": ck[1],
            "room": "",
            "total_held": 0,
            "subject_code": None,
            "subject_name": entry["subject_name"],
            "academic_class_id": cid,
            "branch": ck[1],
            "academic_year": ck[0],
            "semester": ck[2],
            "subject_type": entry["subject_type"],
            "location": "",
            "is_active": True,
            "credits": entry["credits"],
            "subject_category": entry["subject_category"],
            "is_compulsory": bool(entry["is_compulsory"]),
            "minor_stream": entry["minor_stream"],
            "curriculum_version": entry["curriculum_version"],
            "needs_admin_verification": bool(entry["needs_admin_verification"]),
        }))
        existing_keys.add(key)
        added += 1
    return {"added": added, "total": len(existing_keys)}
