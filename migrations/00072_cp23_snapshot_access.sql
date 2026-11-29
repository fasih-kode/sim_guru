-- +goose Up
-- Kunci CP23 dibuat di database dan hanya dapat dibaca owner.
-- +goose StatementBegin
DO $$
BEGIN
    IF NOT EXISTS (
        SELECT 1 FROM pg_namespace n
        WHERE n.nspname='academic_write' AND pg_get_userbyid(n.nspowner)=current_user
    ) OR NOT EXISTS (
        SELECT 1 FROM pg_extension e JOIN pg_namespace n ON n.oid=e.extnamespace
        WHERE e.extname='pgcrypto' AND n.nspname='academic_write_crypto'
          AND pg_get_userbyid(e.extowner)=current_user
    ) OR EXISTS (
        SELECT 1 FROM pg_roles r
        WHERE r.rolname IN ('sim_guru_app','ux02e_calendar_writer','ux02e_placement_writer','ux02e_tp_score_writer','ux02e_s06_writer')
          AND (r.rolsuper OR r.rolcreaterole OR pg_has_role(r.oid,current_user,'SET')
               OR pg_has_role(r.oid,current_user,'USAGE'))
    ) OR (
        SELECT count(*) FROM pg_class c JOIN pg_namespace n ON n.oid=c.relnamespace
        WHERE n.nspname='app' AND pg_get_userbyid(c.relowner)=current_user
          AND c.relname IN ('historical_assessment_score_batches','historical_assessment_initial_score_audits',
                            'assessment_activity_initial_scores')
    ) <> 3 THEN
        RAISE EXCEPTION 'Owner dan pgcrypto CP23 belum memenuhi prasyarat';
    END IF;
END $$;

CREATE TABLE academic_write.cp23_digest_key (
    singleton boolean PRIMARY KEY DEFAULT true CHECK (singleton),
    secret bytea NOT NULL CHECK (octet_length(secret)=32)
);
REVOKE ALL ON TABLE academic_write.cp23_digest_key
FROM PUBLIC,sim_guru_app,ux02e_calendar_writer,ux02e_placement_writer,ux02e_tp_score_writer,ux02e_s06_writer;
INSERT INTO academic_write.cp23_digest_key(secret)
VALUES (academic_write_crypto.gen_random_bytes(32));

-- Role database dipakai bersama. p_actor adalah identitas sesi yang ditegakkan
-- oleh aplikasi. Pemeriksaan ini mengikat aktor tersebut pada pemilik kegiatan.
CREATE FUNCTION academic_write.cp23_owned_activity(p_actor bigint,p_activity bigint)
RETURNS app.assessment_activities LANGUAGE plpgsql STABLE
SET search_path=pg_catalog,pg_temp AS $$
DECLARE
    result app.assessment_activities;
BEGIN
    SELECT a.* INTO result FROM app.assessment_activities a
    JOIN app.teachers t ON t.id=a.teacher_id AND t.user_id=p_actor AND t.active
    JOIN app.users u ON u.id=p_actor AND u.active
    WHERE a.id=p_activity AND a.activity_type='sumatif'
      AND EXISTS (SELECT 1 FROM app.user_roles r WHERE r.user_id=p_actor AND r.role_code='guru_mapel');
    IF NOT FOUND THEN
        RAISE EXCEPTION 'Akses CP23 ditolak' USING ERRCODE='42501';
    END IF;
    RETURN result;
END $$;

CREATE FUNCTION academic_write.cp23_require_historical(p_activity app.assessment_activities)
RETURNS void LANGUAGE plpgsql STABLE SET search_path=pg_catalog,pg_temp AS $$
BEGIN
    IF NOT EXISTS (
        SELECT 1 FROM app.teaching_assignments ta
        WHERE (ta.teacher_id,ta.semester_id,ta.class_id,ta.subject_id)=
              (p_activity.teacher_id,p_activity.semester_id,p_activity.class_id,p_activity.subject_id)
          AND ta.effective_from<=p_activity.activity_date
          AND (ta.effective_until IS NULL OR ta.effective_until>p_activity.activity_date)
    ) OR NOT EXISTS (
        SELECT 1 FROM app.semester_final_versions f
        WHERE (f.semester_id,f.class_id,f.subject_id)=(p_activity.semester_id,p_activity.class_id,p_activity.subject_id)
    ) OR NOT (
        EXISTS (SELECT 1 FROM app.historical_assessment_objective_links l
                WHERE l.activity_id=p_activity.id AND l.teacher_id=p_activity.teacher_id)
        OR EXISTS (SELECT 1 FROM app.historical_assessment_activity_insertions h
                   WHERE h.activity_id=p_activity.id AND h.teacher_id=p_activity.teacher_id)
    ) THEN
        RAISE EXCEPTION 'Akses CP23 ditolak' USING ERRCODE='42501';
    END IF;
END $$;

-- Semua fakta dalam sourceState lama tetap terikat. JSON internal tidak
-- dikembalikan kepada koneksi runtime, termasuk atribut login dan kontak.
CREATE FUNCTION academic_write.cp23_source_fingerprint(p_actor bigint,p_activity bigint)
RETURNS text LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path=pg_catalog,pg_temp SET TimeZone='UTC' SET DateStyle='ISO, YMD' AS $$
DECLARE
    activity app.assessment_activities := academic_write.cp23_owned_activity(p_actor,p_activity);
    old_state jsonb;
    locators jsonb;
    roster_facts jsonb;
    key_bytes bytea;
BEGIN
    PERFORM academic_write.cp23_require_historical(activity);
    SELECT
        jsonb_build_object('activity',to_jsonb(a),'teacher',to_jsonb(t),'user',to_jsonb(u),
        'assignment',coalesce((SELECT jsonb_agg(to_jsonb(ta) ORDER BY ta.id) FROM app.teaching_assignments ta WHERE ta.teacher_id=a.teacher_id AND ta.semester_id=a.semester_id AND ta.class_id=a.class_id AND ta.subject_id=a.subject_id),'[]'::jsonb),
        'finals',coalesce((SELECT jsonb_agg(to_jsonb(f) ORDER BY f.student_id,f.version) FROM app.semester_final_versions f WHERE f.semester_id=a.semester_id AND f.class_id=a.class_id AND f.subject_id=a.subject_id),'[]'::jsonb),
        'weights',coalesce((SELECT to_jsonb(w) FROM app.semester_assessment_weights w WHERE w.semester_id=a.semester_id),'{}'::jsonb),
        'calendar',coalesce((SELECT to_jsonb(cal) FROM app.semester_calendars cal WHERE cal.semester_id=a.semester_id),'{}'::jsonb),
        'context_objectives',coalesce((SELECT jsonb_agg(jsonb_build_object('objective',to_jsonb(lo),'criteria',coalesce((SELECT jsonb_agg(to_jsonb(tc) ORDER BY tc.id) FROM app.tp_achievement_criteria tc WHERE tc.semester_id=lo.semester_id AND tc.class_id=lo.class_id AND tc.subject_id=lo.subject_id AND (tc.objective_id IS NULL OR tc.objective_id=lo.id)),'[]'::jsonb),'cp20',coalesce((SELECT to_jsonb(h) FROM app.historical_learning_objective_insertions h WHERE h.learning_objective_id=lo.id),'{}'::jsonb)) ORDER BY lo.id) FROM app.learning_objectives lo WHERE lo.school_year_id=a.school_year_id AND lo.semester_id=a.semester_id AND lo.class_id=a.class_id AND lo.subject_id=a.subject_id),'[]'::jsonb),
        'context_activities',coalesce((SELECT jsonb_agg(jsonb_build_object('activity',to_jsonb(ca),'objectives',coalesce((SELECT jsonb_agg(to_jsonb(cao) ORDER BY cao.learning_objective_id) FROM app.assessment_activity_objectives cao WHERE cao.activity_id=ca.id),'[]'::jsonb),'scores',coalesce((SELECT jsonb_agg(jsonb_build_object('score',to_jsonb(sc),'corrections',coalesce((SELECT jsonb_agg(to_jsonb(cc) ORDER BY cc.version) FROM app.assessment_activity_score_corrections cc WHERE cc.initial_score_id=sc.id),'[]'::jsonb),'remedials',coalesce((SELECT jsonb_agg(to_jsonb(cr) ORDER BY cr.id) FROM app.assessment_activity_score_remedials cr WHERE cr.initial_score_id=sc.id),'[]'::jsonb)) ORDER BY sc.student_id,sc.learning_objective_id) FROM app.assessment_activity_initial_scores sc WHERE sc.assessment_activity_id=ca.id),'[]'::jsonb)) ORDER BY ca.id) FROM app.assessment_activities ca WHERE ca.semester_id=a.semester_id AND ca.class_id=a.class_id AND ca.subject_id=a.subject_id),'[]'::jsonb),
        'exam_scores',coalesce((SELECT jsonb_agg(jsonb_build_object('score',to_jsonb(e),'corrections',coalesce((SELECT jsonb_agg(to_jsonb(ec) ORDER BY ec.version) FROM app.exam_score_corrections ec WHERE ec.initial_score_id=e.id),'[]'::jsonb),'remedials',coalesce((SELECT jsonb_agg(to_jsonb(er) ORDER BY er.id) FROM app.exam_score_remedials er WHERE er.initial_score_id=e.id),'[]'::jsonb)) ORDER BY e.student_id,e.component) FROM app.exam_initial_scores e WHERE e.semester_id=a.semester_id AND e.class_id=a.class_id AND e.subject_id=a.subject_id),'[]'::jsonb),
        'objectives',coalesce((SELECT jsonb_agg(jsonb_build_object('objective',to_jsonb(lo),'relation',to_jsonb(ao),'cp21',to_jsonb(l)) ORDER BY lo.id) FROM app.assessment_activity_objectives ao JOIN app.learning_objectives lo ON lo.id=ao.learning_objective_id LEFT JOIN app.historical_assessment_objective_links l ON l.activity_id=ao.activity_id AND l.learning_objective_id=ao.learning_objective_id WHERE ao.activity_id=a.id),'[]'::jsonb),
        'cp22',coalesce((SELECT jsonb_agg(jsonb_build_object('audit',to_jsonb(h),'detail',to_jsonb(d)) ORDER BY d.learning_objective_id) FROM app.historical_assessment_activity_insertions h JOIN app.historical_assessment_activity_objectives d ON d.audit_id=h.id WHERE h.activity_id=a.id),'[]'::jsonb),
        'placements',coalesce((SELECT jsonb_agg(jsonb_build_object('placement',to_jsonb(p),'moves',coalesce((SELECT jsonb_agg(to_jsonb(m) ORDER BY m.effective_date,m.id) FROM app.student_class_moves m WHERE m.placement_id=p.id),'[]'::jsonb),'returns',coalesce((SELECT jsonb_agg(to_jsonb(r) ORDER BY r.effective_date,r.id) FROM app.student_school_returns r WHERE r.placement_id=p.id),'[]'::jsonb)) ORDER BY p.student_id,p.id) FROM app.student_placements p WHERE p.school_year_id=a.school_year_id AND (p.class_id=a.class_id OR EXISTS(SELECT 1 FROM app.student_class_moves m WHERE m.placement_id=p.id AND (m.from_class_id=a.class_id OR m.to_class_id=a.class_id)) OR EXISTS(SELECT 1 FROM app.student_school_returns r WHERE r.placement_id=p.id AND r.target_class_id=a.class_id))),'[]'::jsonb),
        'scores',coalesce((SELECT jsonb_agg(jsonb_build_object('score',to_jsonb(sc),'corrections',coalesce((SELECT jsonb_agg(to_jsonb(c) ORDER BY c.version) FROM app.assessment_activity_score_corrections c WHERE c.initial_score_id=sc.id),'[]'::jsonb),'remedials',coalesce((SELECT jsonb_agg(to_jsonb(r) ORDER BY r.id) FROM app.assessment_activity_score_remedials r WHERE r.initial_score_id=sc.id),'[]'::jsonb)) ORDER BY sc.student_id,sc.learning_objective_id) FROM app.assessment_activity_initial_scores sc WHERE sc.assessment_activity_id=a.id),'[]'::jsonb))
    INTO STRICT old_state
    FROM app.assessment_activities a JOIN app.teachers t ON t.id=a.teacher_id
    JOIN app.users u ON u.id=p_actor WHERE a.id=p_activity;

    SELECT coalesce(jsonb_agg(jsonb_build_object(
        'identity',lower(regexp_replace(btrim(d.source_identity),'[[:space:]]+',' ','g')),
        'locator',lower(regexp_replace(btrim(d.source_locator),'[[:space:]]+',' ','g')),
        'student_id',d.student_id,'objective_id',d.learning_objective_id
    ) ORDER BY d.id),'[]'::jsonb) INTO locators
    FROM app.historical_assessment_initial_score_audits d WHERE d.assessment_activity_id=p_activity;

    -- Roster dan rekomendasi lama membaca fakta ini di luar sourceState.
    WITH candidates AS (
        SELECT p.student_id FROM app.student_placements p
        WHERE p.school_year_id=activity.school_year_id AND (
            p.class_id=activity.class_id
            OR EXISTS (SELECT 1 FROM app.student_class_moves m WHERE m.placement_id=p.id
                       AND activity.class_id IN (m.from_class_id,m.to_class_id))
            OR EXISTS (SELECT 1 FROM app.student_school_returns r WHERE r.placement_id=p.id
                       AND r.target_class_id=activity.class_id))
        UNION
        SELECT f.student_id FROM app.semester_final_versions f
        WHERE (f.semester_id,f.class_id,f.subject_id)=(activity.semester_id,activity.class_id,activity.subject_id)
    )
    SELECT coalesce(jsonb_agg(jsonb_build_object(
        'student',jsonb_build_array(st.id,st.name,st.nis,st.active),
        'placements',coalesce((SELECT jsonb_agg(jsonb_build_object(
            'placement',to_jsonb(p),
            'moves',coalesce((SELECT jsonb_agg(to_jsonb(m) ORDER BY m.id)
                              FROM app.student_class_moves m WHERE m.placement_id=p.id),'[]'::jsonb),
            'returns',coalesce((SELECT jsonb_agg(to_jsonb(r) ORDER BY r.id)
                                FROM app.student_school_returns r WHERE r.placement_id=p.id),'[]'::jsonb)
        ) ORDER BY p.id) FROM app.student_placements p
          WHERE p.student_id=st.id AND p.school_year_id=activity.school_year_id),'[]'::jsonb),
        'exit_return',coalesce((SELECT jsonb_agg(jsonb_build_array(
            x.id,x.effective_date,(SELECT jsonb_agg(jsonb_build_array(r.id,r.effective_date) ORDER BY r.id)
                                   FROM app.student_school_returns r WHERE r.exit_id=x.id)
        ) ORDER BY x.id) FROM app.student_school_exits x WHERE x.student_id=st.id),'[]'::jsonb),
        'direct_scores',coalesce((SELECT jsonb_agg(jsonb_build_object(
            'score',to_jsonb(s),'corrections',coalesce((SELECT jsonb_agg(to_jsonb(c) ORDER BY c.version,c.id)
                FROM app.direct_tp_score_corrections c WHERE c.initial_score_id=s.id),'[]'::jsonb)
        ) ORDER BY s.objective_id,s.id) FROM app.direct_tp_initial_scores s
          WHERE (s.semester_id,s.class_id,s.subject_id,s.student_id)=
                (activity.semester_id,activity.class_id,activity.subject_id,st.id)),'[]'::jsonb),
        'applicability',coalesce((SELECT jsonb_agg(to_jsonb(h) ORDER BY h.objective_id,h.version,h.id)
          FROM app.direct_tp_applicability_history h
          WHERE (h.semester_id,h.class_id,h.subject_id,h.student_id)=
                (activity.semester_id,activity.class_id,activity.subject_id,st.id)),'[]'::jsonb),
        'other_exam_sources',coalesce((SELECT jsonb_agg(jsonb_build_object(
            'score',to_jsonb(e),'corrections',coalesce((SELECT jsonb_agg(to_jsonb(c) ORDER BY c.version,c.id)
                FROM app.exam_score_corrections c WHERE c.initial_score_id=e.id),'[]'::jsonb),
            'remedials',coalesce((SELECT jsonb_agg(to_jsonb(r) ORDER BY r.id)
                FROM app.exam_score_remedials r WHERE r.initial_score_id=e.id),'[]'::jsonb)
        ) ORDER BY e.id) FROM app.exam_initial_scores e
          WHERE (e.semester_id,e.subject_id,e.student_id)=(activity.semester_id,activity.subject_id,st.id)
            AND e.class_id<>activity.class_id),'[]'::jsonb)
    ) ORDER BY st.id),'[]'::jsonb) INTO roster_facts
    FROM candidates ca JOIN app.students st ON st.id=ca.student_id;

    SELECT k.secret INTO STRICT key_bytes FROM academic_write.cp23_digest_key k WHERE k.singleton;
    RETURN 'v2:' || encode(academic_write_crypto.hmac(
        convert_to(jsonb_build_array('cp23-source-v2',p_actor,old_state,locators,roster_facts)::text,'UTF8'),
        key_bytes,'sha256'),'hex');
END $$;

CREATE FUNCTION academic_write.cp23_source_used(p_actor bigint,p_activity bigint,p_identity text,p_locator text)
RETURNS boolean LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path=pg_catalog,pg_temp AS $$
DECLARE
    activity app.assessment_activities := academic_write.cp23_owned_activity(p_actor,p_activity);
BEGIN
    PERFORM academic_write.cp23_require_historical(activity);
    RETURN EXISTS (
        SELECT 1 FROM app.historical_assessment_initial_score_audits d
        WHERE d.assessment_activity_id=p_activity
          AND lower(regexp_replace(btrim(d.source_identity),'[[:space:]]+',' ','g'))=
              lower(regexp_replace(btrim(p_identity),'[[:space:]]+',' ','g'))
          AND lower(regexp_replace(btrim(d.source_locator),'[[:space:]]+',' ','g'))=
              lower(regexp_replace(btrim(p_locator),'[[:space:]]+',' ','g'))
    );
END $$;

CREATE FUNCTION academic_write.cp23_replay(p_actor bigint,p_activity bigint,p_key uuid,p_hash bytea)
RETURNS bigint LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path=pg_catalog,pg_temp AS $$
DECLARE
    activity app.assessment_activities := academic_write.cp23_owned_activity(p_actor,p_activity);
    old app.historical_assessment_score_batches;
BEGIN
    SELECT b.* INTO old FROM app.historical_assessment_score_batches b
    WHERE b.actor_id=p_actor AND b.submission_key=p_key;
    IF NOT FOUND THEN RETURN NULL; END IF;
    IF old.teacher_id<>activity.teacher_id OR old.assessment_activity_id<>activity.id
       OR old.request_sha256 IS DISTINCT FROM p_hash THEN
        RAISE EXCEPTION 'Pengiriman CP23 sudah digunakan' USING ERRCODE='40001';
    END IF;
    RETURN old.id;
END $$;

CREATE FUNCTION academic_write.cp23_result(p_actor bigint,p_batch bigint)
RETURNS TABLE (activity_id bigint,recorded_at text,student_id bigint,student_name text,
    objective_id bigint,score text,source_kind text,source_identity text,source_locator text,
    source_score text,source_result text,verification text)
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path=pg_catalog,pg_temp AS $$
DECLARE
    batch app.historical_assessment_score_batches;
    activity app.assessment_activities;
BEGIN
    SELECT b.* INTO batch FROM app.historical_assessment_score_batches b
    WHERE b.id=p_batch AND b.actor_id=p_actor;
    IF NOT FOUND THEN RAISE EXCEPTION 'Akses CP23 ditolak' USING ERRCODE='42501'; END IF;
    activity := academic_write.cp23_owned_activity(p_actor,batch.assessment_activity_id);
    IF activity.teacher_id<>batch.teacher_id THEN
        RAISE EXCEPTION 'Akses CP23 ditolak' USING ERRCODE='42501';
    END IF;
    RETURN QUERY
        SELECT activity.id,batch.recorded_at::text,d.student_id,st.name::text,d.learning_objective_id,
            d.score::text,d.source_kind,d.source_identity,d.source_locator,coalesce(d.source_score::text,''),
            d.source_result,d.verification
        FROM app.historical_assessment_initial_score_audits d
        JOIN app.students st ON st.id=d.student_id
        WHERE d.batch_id=batch.id ORDER BY d.student_id,d.learning_objective_id;
END $$;

CREATE FUNCTION academic_write.confirm_historical_assessment_scores(
    p_actor bigint,p_request bytea,p_input bytea,p_preview jsonb
) RETURNS bigint LANGUAGE plpgsql SECURITY DEFINER
SET search_path=pg_catalog,pg_temp AS $$
DECLARE
    request jsonb := convert_from(p_request,'UTF8')::jsonb;
    raw_input text := convert_from(p_input,'UTF8');
    input jsonb := raw_input::jsonb;
    target_activity_id bigint := (input->>'ActivityID')::bigint;
    token text := request->>'SnapshotToken';
    submission uuid;
    request_hash bytea := sha256(p_request);
    activity app.assessment_activities;
    fingerprint text;
    expected text;
    new_batch_id bigint;
    entries jsonb := input->'Entries';
    n integer;
    cell record;
    placement_id bigint;
    members bigint;
    placed bigint;
    unknown_dates bigint;
    value numeric;
    written integer := 0;
BEGIN
    IF token IS NULL OR token COLLATE "C" !~ '^v2:[0-9a-f]{64}$' THEN
        RAISE EXCEPTION 'Pratinjau CP23 sudah usang' USING ERRCODE='40001';
    END IF;
    IF jsonb_typeof(input) IS DISTINCT FROM 'object'
       OR request->'Input' IS DISTINCT FROM input
       OR coalesce(request->>'SubmissionKey','') COLLATE "C" !~ '^[0-9a-fA-F]{8}(-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}$'
       OR target_activity_id IS NULL OR target_activity_id<1
       OR jsonb_typeof(entries) IS DISTINCT FROM 'array'
       OR input->'Acknowledged' IS DISTINCT FROM 'true'::jsonb
       OR nullif(academic_write.trim_evidence(input->>'Reason'),'') IS NULL OR char_length(input->>'Reason')>500
       OR nullif(academic_write.trim_evidence(input->>'Verification'),'') IS NULL OR char_length(input->>'Verification')>1000 THEN
        RAISE EXCEPTION 'Input CP23 tidak sah' USING ERRCODE='22023';
    END IF;
    submission := (request->>'SubmissionKey')::uuid;
    n := jsonb_array_length(entries);
    IF n NOT BETWEEN 1 AND 100 OR n<>(
        SELECT count(DISTINCT ((e->>'StudentID')::bigint,(e->>'ObjectiveID')::bigint))
        FROM jsonb_array_elements(entries) e
    ) THEN
        RAISE EXCEPTION 'Daftar nilai CP23 tidak sah' USING ERRCODE='22023';
    END IF;

    -- Writer resmi kalender, penempatan, nilai dan Final memakai lock ini.
    -- READ COMMITTED mengambil snapshot baru setelah menunggu lock proyek.
    PERFORM academic_write.lock_write();
    new_batch_id := academic_write.cp23_replay(p_actor,target_activity_id,submission,request_hash);
    IF new_batch_id IS NOT NULL THEN RETURN new_batch_id; END IF;
    activity := academic_write.cp23_owned_activity(p_actor,target_activity_id);

    PERFORM 1 FROM app.assessment_activities a WHERE a.id=target_activity_id FOR UPDATE;
    PERFORM 1 FROM app.users u WHERE u.id=p_actor FOR SHARE;
    PERFORM 1 FROM app.teachers t WHERE t.id=activity.teacher_id FOR SHARE;
    PERFORM 1 FROM app.user_roles r WHERE r.user_id=p_actor AND r.role_code='guru_mapel' FOR SHARE;
    PERFORM 1 FROM app.teaching_assignments ta
    WHERE (ta.teacher_id,ta.semester_id,ta.class_id,ta.subject_id)=
          (activity.teacher_id,activity.semester_id,activity.class_id,activity.subject_id)
    ORDER BY ta.id FOR SHARE;
    PERFORM 1 FROM app.semester_calendars c WHERE c.semester_id=activity.semester_id FOR SHARE;
    PERFORM 1 FROM app.semester_assessment_weights w WHERE w.semester_id=activity.semester_id FOR SHARE;
    PERFORM 1 FROM app.semester_final_versions f
    WHERE (f.semester_id,f.class_id,f.subject_id)=(activity.semester_id,activity.class_id,activity.subject_id)
    ORDER BY f.id FOR SHARE;
    PERFORM 1 FROM app.assessment_activity_objectives ao
    JOIN app.learning_objectives lo ON lo.id=ao.learning_objective_id
    WHERE ao.activity_id=target_activity_id ORDER BY lo.id FOR SHARE OF ao,lo;
    PERFORM 1 FROM app.student_placements p
    WHERE p.school_year_id=activity.school_year_id
      AND p.student_id IN (SELECT (e->>'StudentID')::bigint FROM jsonb_array_elements(entries) e)
    ORDER BY p.student_id,p.id FOR SHARE;

    activity := academic_write.cp23_owned_activity(p_actor,target_activity_id);
    fingerprint := academic_write.cp23_source_fingerprint(p_actor,target_activity_id);
    IF activity.activity_date>(clock_timestamp() AT TIME ZONE 'Asia/Jakarta')::date THEN
        RAISE EXCEPTION 'Tanggal CP23 tidak sah' USING ERRCODE='22023';
    END IF;
    -- Hash memakai byte JSON Go asli, bukan serialisasi ulang JSONB.
    expected := 'v2:' || encode(sha256(convert_to(
        '{"Input":' || raw_input || ',"SourceFingerprint":"' || fingerprint || '"}','UTF8')),'hex');
    IF token IS DISTINCT FROM expected THEN
        RAISE EXCEPTION 'Pratinjau CP23 sudah usang' USING ERRCODE='40001';
    END IF;

    IF jsonb_typeof(p_preview) IS DISTINCT FROM 'object'
       OR p_preview->'input' IS DISTINCT FROM input
       OR p_preview->>'preview_hash' IS DISTINCT FROM token
       OR jsonb_typeof(p_preview->'pages') IS DISTINCT FROM 'array'
       OR jsonb_array_length(p_preview->'pages')=0
       OR EXISTS (SELECT 1 FROM jsonb_array_elements(p_preview->'pages') pg
                  WHERE pg->>'SourceFingerprint' IS DISTINCT FROM fingerprint
                     OR pg->>'SnapshotToken' IS DISTINCT FROM token) THEN
        RAISE EXCEPTION 'Audit pratinjau CP23 tidak sah' USING ERRCODE='22023';
    END IF;

    INSERT INTO app.historical_assessment_score_batches
        (assessment_activity_id,school_year_id,semester_id,class_id,subject_id,teacher_id,actor_id,
         activity_date,reason,verification,impact_snapshot,preview_sha256,request_sha256,submission_key)
    VALUES (activity.id,activity.school_year_id,activity.semester_id,activity.class_id,activity.subject_id,
        activity.teacher_id,p_actor,activity.activity_date,academic_write.trim_evidence(input->>'Reason'),
        academic_write.trim_evidence(input->>'Verification'),p_preview,decode(substring(token FROM 4),'hex'),
        request_hash,submission)
    RETURNING id INTO new_batch_id;

    FOR cell IN
        SELECT (e->>'StudentID')::bigint AS student,(e->>'ObjectiveID')::bigint AS objective,
            e->>'Value' AS score,e->>'SourceKind' AS kind,
            academic_write.trim_evidence(e->>'SourceIdentity') AS identity,
            academic_write.trim_evidence(e->>'SourceLocator') AS locator,
            e->>'SourceScore' AS source_score,academic_write.trim_evidence(e->>'SourceResult') AS source_result,
            academic_write.trim_evidence(e->>'Verification') AS verification
        FROM jsonb_array_elements(entries) e ORDER BY student,objective
    LOOP
        IF cell.student IS NULL OR cell.student<1 OR cell.objective IS NULL OR cell.objective<1
           OR cell.kind IS DISTINCT FROM 'arsip_manual'
           OR coalesce(char_length(cell.identity),0) NOT BETWEEN 1 AND 500
           OR coalesce(char_length(cell.locator),0) NOT BETWEEN 1 AND 1000
           OR coalesce(char_length(cell.source_result),0) NOT BETWEEN 1 AND 500
           OR coalesce(char_length(cell.verification),0) NOT BETWEEN 1 AND 1000
           OR coalesce(char_length(cell.source_score),0) NOT BETWEEN 1 AND 32 THEN
            RAISE EXCEPTION 'Bukti nilai CP23 tidak sah' USING ERRCODE='22023';
        END IF;
        value := app.ux02e_parse_tp_score(cell.score);
        IF value IS DISTINCT FROM app.ux02e_parse_tp_score(cell.source_score) THEN
            RAISE EXCEPTION 'Nilai dan bukti CP23 tidak cocok' USING ERRCODE='22023';
        END IF;
        IF NOT EXISTS (
            SELECT 1 FROM app.assessment_activity_objectives ao
            JOIN app.learning_objectives lo ON lo.id=ao.learning_objective_id
            WHERE ao.activity_id=target_activity_id AND lo.id=cell.objective
              AND (lo.school_year_id,lo.semester_id,lo.class_id,lo.subject_id)=
                  (activity.school_year_id,activity.semester_id,activity.class_id,activity.subject_id)
              AND (EXISTS (SELECT 1 FROM app.historical_assessment_objective_links l
                    WHERE l.activity_id=target_activity_id AND l.learning_objective_id=lo.id AND l.teacher_id=activity.teacher_id)
                OR EXISTS (SELECT 1 FROM app.historical_assessment_activity_insertions h
                    JOIN app.historical_assessment_activity_objectives d ON d.audit_id=h.id
                    WHERE h.activity_id=target_activity_id AND d.learning_objective_id=lo.id AND h.teacher_id=activity.teacher_id))
        ) THEN
            RAISE EXCEPTION 'Akses CP23 ditolak' USING ERRCODE='42501';
        END IF;
        SELECT count(*) FILTER (WHERE p.starts_on IS NULL),
               count(*) FILTER (WHERE p.placed_class IS NOT NULL),
               count(*) FILTER (WHERE p.placed_class=activity.class_id),
               min(p.id) FILTER (WHERE p.placed_class=activity.class_id)
        INTO unknown_dates,placed,members,placement_id
        FROM (
            SELECT sp.id,sp.starts_on,CASE WHEN sp.starts_on<=activity.activity_date
                THEN app.student_placement_class_at(sp.id,activity.activity_date) END AS placed_class
            FROM app.student_placements sp
            WHERE sp.student_id=cell.student AND sp.school_year_id=activity.school_year_id
        ) p;
        IF unknown_dates<>0 OR placed<>1 OR members<>1 THEN
            RAISE EXCEPTION 'Akses CP23 ditolak' USING ERRCODE='42501';
        END IF;
        IF EXISTS (SELECT 1 FROM app.assessment_activity_initial_scores s
                   WHERE (s.assessment_activity_id,s.learning_objective_id,s.student_id)=
                         (target_activity_id,cell.objective,cell.student))
           OR academic_write.cp23_source_used(p_actor,target_activity_id,cell.identity,cell.locator) THEN
            RAISE EXCEPTION 'Nilai atau lokator CP23 sudah digunakan' USING ERRCODE='40001';
        END IF;
        INSERT INTO app.historical_assessment_initial_score_audits
            (batch_id,assessment_activity_id,school_year_id,semester_id,class_id,subject_id,teacher_id,
             actor_id,activity_date,learning_objective_id,student_id,placement_id,score,source_kind,
             source_identity,source_locator,source_score,source_result,verification)
        VALUES (new_batch_id,target_activity_id,activity.school_year_id,activity.semester_id,activity.class_id,
            activity.subject_id,activity.teacher_id,p_actor,activity.activity_date,cell.objective,cell.student,
            placement_id,value,cell.kind,cell.identity,cell.locator,value,cell.source_result,cell.verification);
        INSERT INTO app.assessment_activity_initial_scores
            (assessment_activity_id,learning_objective_id,school_year_id,semester_id,class_id,subject_id,
             student_id,placement_id,activity_date_snapshot,score,recorded_by)
        VALUES (target_activity_id,cell.objective,activity.school_year_id,activity.semester_id,activity.class_id,
            activity.subject_id,cell.student,placement_id,activity.activity_date,value,p_actor);
        written := written+1;
    END LOOP;
    IF written<>n OR (SELECT count(*) FROM app.historical_assessment_initial_score_audits d
                      WHERE d.batch_id=new_batch_id)<>n THEN
        RAISE EXCEPTION 'Batch CP23 tidak lengkap' USING ERRCODE='23514';
    END IF;
    -- Periksa trigger tertunda saat owner masih aktif, tanpa memberi runtime
    -- SELECT audit yang dibutuhkan trigger pada COMMIT.
    SET CONSTRAINTS app.historical_score_batch_complete,app.historical_score_detail_complete,
        app.historical_score_value_complete IMMEDIATE;
    SET CONSTRAINTS app.historical_score_batch_complete,app.historical_score_detail_complete,
        app.historical_score_value_complete DEFERRED;
    RETURN new_batch_id;
END $$;

REVOKE EXECUTE ON FUNCTION academic_write.cp23_owned_activity(bigint,bigint),
    academic_write.cp23_require_historical(app.assessment_activities),
    academic_write.cp23_source_fingerprint(bigint,bigint),
    academic_write.cp23_source_used(bigint,bigint,text,text),
    academic_write.cp23_replay(bigint,bigint,uuid,bytea),
    academic_write.cp23_result(bigint,bigint),
    academic_write.confirm_historical_assessment_scores(bigint,bytea,bytea,jsonb)
FROM PUBLIC,sim_guru_app,ux02e_calendar_writer,ux02e_placement_writer,ux02e_tp_score_writer,ux02e_s06_writer;

GRANT EXECUTE ON FUNCTION academic_write.cp23_source_fingerprint(bigint,bigint),
    academic_write.cp23_source_used(bigint,bigint,text,text),
    academic_write.cp23_replay(bigint,bigint,uuid,bytea),
    academic_write.cp23_result(bigint,bigint),
    academic_write.confirm_historical_assessment_scores(bigint,bytea,bytea,jsonb)
TO sim_guru_app;
-- +goose StatementEnd

-- +goose Down
-- +goose StatementBegin
DO $$ BEGIN
    RAISE EXCEPTION 'Pemulihan CP23 memerlukan rencana eksplisit untuk kunci dan audit';
END $$;
-- +goose StatementEnd
