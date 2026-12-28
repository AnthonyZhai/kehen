-- 1. 扩展 class_records.status 的 CHECK 约束，区分两种手动扣课时场景：
--    - 'manual_deduct'：调班 / 课程转换补差额（不计入教师端上课次数）
--    - 'batch_deduct' ：集中消课，如假期课（计入教师端上课次数）
ALTER TABLE class_records
  DROP CONSTRAINT IF EXISTS class_records_status_check;

ALTER TABLE class_records
  ADD CONSTRAINT class_records_status_check
  CHECK (status IN ('pending', 'confirmed', 'disputed', 'manual_deduct', 'batch_deduct'));

-- 2. 新增索引以加速按学生与日期统计上课次数
CREATE INDEX IF NOT EXISTS idx_class_records_student_date
  ON class_records (student_id, class_date);

-- 3. 创建 RPC 函数：统计指定学生在日期范围内的上课次数
--    使用 SECURITY DEFINER 绕过 teacher_id = auth.uid() 的行级限制，
--    确保代课老师签到、转班前记录、换老师前的记录都能被准确计入；
--    同时仅返回聚合次数，不暴露其他老师的课堂照片/备注等明细。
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
    COUNT(*)::BIGINT AS attendance_count,
    COUNT(*) FILTER (WHERE cr.status = 'batch_deduct')::BIGINT AS batch_count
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
