-- 集中消假期课支持自定义「上课次数」（例如一次扣除 10 课时、计为 5 次课）
-- 本脚本为幂等脚本：无论是否已执行过 migration_20261228_batch_deduct_and_attendance_rpc.sql 均可安全执行。

-- 1. 确保 class_records.status 约束包含 batch_deduct
ALTER TABLE class_records
  DROP CONSTRAINT IF EXISTS class_records_status_check;

ALTER TABLE class_records
  ADD CONSTRAINT class_records_status_check
  CHECK (status IN ('pending', 'confirmed', 'disputed', 'manual_deduct', 'batch_deduct'));

-- 2. 为 class_records 新增 session_count 字段（默认 1 次，兼容所有历史记录与常规签到）
ALTER TABLE class_records
  ADD COLUMN IF NOT EXISTS session_count INTEGER NOT NULL DEFAULT 1;

DO $$
BEGIN
  IF NOT EXISTS (
    SELECT 1
    FROM pg_constraint
    WHERE conname = 'class_records_session_count_check'
  ) THEN
    ALTER TABLE class_records
      ADD CONSTRAINT class_records_session_count_check
      CHECK (session_count >= 1);
  END IF;
END $$;

COMMENT ON COLUMN public.class_records.session_count IS '该条记录对应的上课次数，常规签到默认 1，集中消假期课可填实际次数';

-- 3. 确保查询索引存在
CREATE INDEX IF NOT EXISTS idx_class_records_student_date
  ON class_records (student_id, class_date);

-- 4. 更新 RPC：按 session_count 求和统计上课次数（排除 manual_deduct 调班补差额）
CREATE OR REPLACE FUNCTION public.get_student_attendance_counts(
  p_student_ids UUID[],
  p_start TIMESTAMPTZ,
  p_end TIMESTAMPTZ
)
RETURNS TABLE (
  student_id UUID,
  attendance_count BIGINT,
  batch_count BIGINT
)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_role user_role;
BEGIN
  SELECT role INTO v_role
  FROM profiles
  WHERE id = auth.uid();

  IF v_role IS NULL OR v_role NOT IN ('teacher', 'boss') THEN
    RAISE EXCEPTION 'Unauthorized';
  END IF;

  IF p_student_ids IS NULL OR array_length(p_student_ids, 1) IS NULL THEN
    RETURN;
  END IF;

  RETURN QUERY
  SELECT
    cr.student_id,
    COALESCE(SUM(COALESCE(cr.session_count, 1)), 0)::BIGINT AS attendance_count,
    COALESCE(SUM(COALESCE(cr.session_count, 1)) FILTER (WHERE cr.status = 'batch_deduct'), 0)::BIGINT AS batch_count
  FROM class_records cr
  JOIN students s ON s.id = cr.student_id
  WHERE cr.student_id = ANY(p_student_ids)
    AND cr.class_date >= p_start
    AND cr.class_date <= p_end
    AND (cr.status IS NULL OR cr.status <> 'manual_deduct')
    AND (
      v_role = 'boss'
      OR EXISTS (
        SELECT 1
        FROM classes c
        WHERE c.id = s.class_id
          AND c.teacher_id = auth.uid()
      )
    )
  GROUP BY cr.student_id;
END;
$$;

REVOKE ALL ON FUNCTION public.get_student_attendance_counts(UUID[], TIMESTAMPTZ, TIMESTAMPTZ) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.get_student_attendance_counts(UUID[], TIMESTAMPTZ, TIMESTAMPTZ) TO authenticated;
