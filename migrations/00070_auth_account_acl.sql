-- +goose Up
-- Go menegakkan otorisasi Admin, versi, last-admin, dan audit.
-- DELETE relasi role berlaku pada tingkat tabel untuk setRoles yang sudah ada.
GRANT INSERT (username,display_name,password_hash,active),
      UPDATE (username,display_name,active,password_hash,version,updated_at)
ON TABLE app.users TO sim_guru_app;

GRANT INSERT (user_id,role_code), DELETE
ON TABLE app.user_roles TO sim_guru_app;

-- Ketujuh kolom mencakup isi tabel audit saat ini. Go membatasi halaman kepada Admin.
GRANT SELECT (id,actor_id,target_id,action,before_state,after_state,created_at)
ON TABLE app.access_audit TO sim_guru_app;

-- AdminDashboard dan PersonalAttendanceEligibility membaca status serta identitas relasi.
GRANT SELECT (student_id,effective_date)
ON TABLE app.outstanding_student_school_exits TO sim_guru_app;
GRANT SELECT (active,user_id)
ON TABLE app.staff_members TO sim_guru_app;

-- TeachingOptions dan TeachingAssignments menampilkan nama pengampu.
GRANT SELECT (name) ON TABLE app.teachers TO sim_guru_app;

-- CurriculumDashboard dan TeacherDashboard membaca revisi terbit dan ringkasan jadwal.
GRANT SELECT (semester_id,status,effective_from,id,revision_no)
ON TABLE app.weekly_timetable_revisions TO sim_guru_app;
GRANT SELECT (revision_id,teacher_id,class_id,assignment_id,weekday)
ON TABLE app.weekly_timetable_entries TO sim_guru_app;
GRANT SELECT (teacher_id,on_date,action)
ON TABLE app.teacher_attendance_events TO sim_guru_app;

-- +goose StatementBegin
DO $$
BEGIN
  IF EXISTS (
    SELECT 1 FROM unnest(ARRAY['username','display_name','password_hash','active']) c
    WHERE NOT has_column_privilege('sim_guru_app','app.users',c,'INSERT')
  ) OR EXISTS (
    SELECT 1 FROM unnest(ARRAY['username','display_name','active','password_hash','version','updated_at']) c
    WHERE NOT has_column_privilege('sim_guru_app','app.users',c,'UPDATE')
  ) OR EXISTS (
    SELECT 1 FROM unnest(ARRAY['user_id','role_code']) c
    WHERE NOT has_column_privilege('sim_guru_app','app.user_roles',c,'INSERT')
  ) OR NOT has_table_privilege('sim_guru_app','app.user_roles','DELETE')
    OR NOT has_column_privilege('sim_guru_app','app.users','id','SELECT')
    OR NOT has_column_privilege('sim_guru_app','app.sessions','revoked_at','UPDATE')
    OR EXISTS (
      SELECT 1 FROM unnest(ARRAY['actor_id','target_id','action','before_state','after_state']) c
      WHERE NOT has_column_privilege('sim_guru_app','app.access_audit',c,'INSERT')
    ) OR EXISTS (
      SELECT 1 FROM unnest(ARRAY['id','actor_id','target_id','action','before_state','after_state','created_at']) c
      WHERE NOT has_column_privilege('sim_guru_app','app.access_audit',c,'SELECT')
    ) THEN
    RAISE EXCEPTION 'Privilege operasi akun runtime belum lengkap';
  END IF;

  IF has_table_privilege('sim_guru_app','app.users','DELETE,TRUNCATE')
     OR has_table_privilege('sim_guru_app','app.user_roles','TRUNCATE')
     OR has_column_privilege('sim_guru_app','app.users','id','UPDATE')
     OR has_schema_privilege('sim_guru_app','app','CREATE')
     OR EXISTS (
       SELECT 1 FROM pg_class c
       WHERE c.oid IN ('app.users'::regclass,'app.user_roles'::regclass)
         AND pg_has_role('sim_guru_app',c.relowner,'SET')
     ) THEN
    RAISE EXCEPTION 'Privilege pengelolaan akun runtime melebihi kontrak';
  END IF;
END
$$;
-- +goose StatementEnd

-- +goose Down
DO $$ BEGIN RAISE EXCEPTION 'Pemulihan privilege akun memerlukan prosedur eksplisit'; END $$;
