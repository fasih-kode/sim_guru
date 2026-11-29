-- +goose Up
-- Lembar nilai membaca penanda relasi historis. Pilihan kegiatan dan rekap
-- historis juga mencocokkan pemilik, tanpa membaca isi bukti.
GRANT SELECT (activity_id, learning_objective_id, teacher_id)
ON TABLE app.historical_assessment_objective_links TO sim_guru_app;

GRANT SELECT (audit_id, learning_objective_id)
ON TABLE app.historical_assessment_activity_objectives TO sim_guru_app;

GRANT SELECT (id, activity_id, teacher_id)
ON TABLE app.historical_assessment_activity_insertions TO sim_guru_app;

-- Rekap kegiatan memeriksa konteks saat menyertakan siswa pemilik Final lama.
-- learning_objective_id dan assessment_date sudah tersedia dari ACL sebelumnya.
GRANT SELECT (semester_id, class_id, subject_id)
ON TABLE app.historical_learning_objective_insertions TO sim_guru_app;

-- +goose StatementBegin
DO $$
BEGIN
  IF EXISTS (
    SELECT 1
    FROM (VALUES
      ('app.historical_assessment_objective_links'::regclass,
       ARRAY['activity_id', 'learning_objective_id', 'teacher_id']),
      ('app.historical_assessment_activity_objectives'::regclass,
       ARRAY['audit_id', 'learning_objective_id']),
      ('app.historical_assessment_activity_insertions'::regclass,
       ARRAY['id', 'activity_id', 'teacher_id']),
      ('app.historical_learning_objective_insertions'::regclass,
       ARRAY['semester_id', 'class_id', 'subject_id', 'learning_objective_id', 'assessment_date'])
    ) AS acl(relation, readable)
    JOIN pg_catalog.pg_class c ON c.oid = acl.relation
    WHERE pg_catalog.pg_has_role('sim_guru_app', c.relowner, 'USAGE')
       OR pg_catalog.pg_has_role('sim_guru_app', c.relowner, 'SET')
       OR pg_catalog.has_table_privilege('sim_guru_app', acl.relation::oid,
                                         'SELECT, INSERT, UPDATE, DELETE, TRUNCATE')
       OR pg_catalog.has_any_column_privilege('sim_guru_app', acl.relation::oid, 'INSERT, UPDATE')
       OR EXISTS (
         SELECT 1 FROM pg_catalog.pg_attribute a
         WHERE a.attrelid = acl.relation AND a.attnum > 0 AND NOT a.attisdropped
           AND pg_catalog.has_column_privilege('sim_guru_app', acl.relation::oid, a.attnum, 'SELECT')
               IS DISTINCT FROM (a.attname::text = ANY(acl.readable))
       )
  ) THEN
    RAISE EXCEPTION 'Privilege baca Sumatif legacy tidak sesuai kontrak';
  END IF;
END
$$;
-- +goose StatementEnd

-- +goose Down
DO $$ BEGIN RAISE EXCEPTION 'Pemulihan privilege baca Sumatif legacy memerlukan prosedur eksplisit'; END $$;
