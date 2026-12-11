-- ============================================================
-- Calistenia Coach: rutinas con los ejercicios del catálogo de MyGym
-- ============================================================
-- upsert_external_workout deja de pasar por create_complete_workout /
-- resolve_workout_exercise_id, porque al reutilizar un ejercicio PROPIO
-- esa ruta sobrescribe su descripción, vacía sus grupos musculares y borra
-- su tutorial. Aquí cada ejercicio se resuelve sin modificar nada:
--   1. catalog_id accesible (público o propio)      -> se usa tal cual
--   2. nombre normalizado de un ejercicio accesible -> se usa tal cual
--   3. si no existe                                 -> se crea uno nuevo del usuario
-- Misma firma y mismos permisos que en 20261211_0001.
-- ============================================================

CREATE OR REPLACE FUNCTION public.upsert_external_workout(
  p_external_id text,
  p_workout_data jsonb
)
RETURNS uuid
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $function$
DECLARE
  v_user_id uuid := auth.uid();
  v_workout_id uuid;
  v_section jsonb;
  v_exercise jsonb;
  v_section_id uuid;
  v_exercise_id uuid;
  v_section_order int := 0;
  v_exercise_order int;
  v_name text;
  v_type text;
BEGIN
  IF v_user_id IS NULL THEN
    RAISE EXCEPTION 'Authentication required';
  END IF;

  IF COALESCE(trim(p_external_id), '') = '' THEN
    RAISE EXCEPTION 'external_id is required';
  END IF;

  PERFORM pg_advisory_xact_lock(hashtext(v_user_id::text || ':w:' || p_external_id));

  SELECT id INTO v_workout_id
  FROM public.workouts
  WHERE user_id = v_user_id
    AND external_id = p_external_id;

  IF FOUND THEN
    RETURN v_workout_id;
  END IF;

  INSERT INTO public.workouts (user_id, title, description, difficulty, tags, cover, visibility, estimated_time, exp_earned, stats, external_id)
  VALUES (
    v_user_id,
    COALESCE(NULLIF(trim(p_workout_data->>'title'), ''), 'Rutina de calistenia'),
    p_workout_data->>'description',
    p_workout_data->>'difficulty',
    (SELECT array_agg(x) FROM jsonb_array_elements_text(COALESCE(p_workout_data->'tags', '[]'::jsonb)) t(x)),
    p_workout_data->>'cover',
    COALESCE(p_workout_data->>'visibility', 'private'),
    (p_workout_data->>'estimated_time')::int,
    (p_workout_data->>'exp_earned')::int,
    p_workout_data->'stats',
    p_external_id
  )
  RETURNING id INTO v_workout_id;

  FOR v_section IN SELECT * FROM jsonb_array_elements(COALESCE(p_workout_data->'sections', '[]'::jsonb))
  LOOP
    INSERT INTO public.sections (name, type)
    VALUES (v_section->>'name', COALESCE(v_section->>'orderType', 'single'))
    RETURNING id INTO v_section_id;

    INSERT INTO public.workout_sections (workout_id, section_id, order_index)
    VALUES (v_workout_id, v_section_id, v_section_order);

    v_section_order := v_section_order + 1;
    v_exercise_order := 0;

    FOR v_exercise IN SELECT * FROM jsonb_array_elements(COALESCE(v_section->'exercises', '[]'::jsonb))
    LOOP
      v_exercise_id := NULL;
      v_name := trim(COALESCE(v_exercise->>'name', ''));
      v_type := CASE WHEN v_exercise->>'type' IN ('reps', 'time', 'emom') THEN v_exercise->>'type' ELSE 'reps' END;

      -- 1. Ejercicio del catálogo (o propio), sin tocarlo
      SELECT e.id INTO v_exercise_id
      FROM public.exercises e
      WHERE e.id = public.try_parse_uuid(v_exercise->>'catalog_id')
        AND (e.is_public = true OR e.user_id = v_user_id);

      -- 2. Mismo nombre que uno accesible (propio primero), sin tocarlo
      IF v_exercise_id IS NULL AND v_name <> '' THEN
        SELECT e.id INTO v_exercise_id
        FROM public.exercises e
        WHERE public.normalize_exercise_name(e.name) = public.normalize_exercise_name(v_name)
          AND (e.is_public = true OR e.user_id = v_user_id)
        ORDER BY CASE WHEN e.user_id = v_user_id THEN 0 ELSE 1 END, e.created_at
        LIMIT 1;
      END IF;

      -- 3. Nuevo ejercicio del usuario
      IF v_exercise_id IS NULL THEN
        INSERT INTO public.exercises (user_id, name, description, muscle_group, equipment, is_public)
        VALUES (
          v_user_id,
          COALESCE(NULLIF(v_name, ''), 'Ejercicio'),
          NULLIF(v_exercise->>'description', ''),
          (SELECT array_agg(x) FROM jsonb_array_elements_text(COALESCE(v_exercise->'muscle_groups', '[]'::jsonb)) t(x)),
          (SELECT array_agg(x) FROM jsonb_array_elements_text(COALESCE(v_exercise->'equipment', '[]'::jsonb)) t(x)),
          false
        )
        RETURNING id INTO v_exercise_id;
      END IF;

      INSERT INTO public.section_exercises (section_id, exercise_id, order_index, type, sets, reps, rest, weight_kg, duration)
      VALUES (
        v_section_id,
        v_exercise_id,
        v_exercise_order,
        v_type,
        (v_exercise->>'sets')::int,
        (v_exercise->>'reps')::int,
        (v_exercise->>'rest')::int,
        (v_exercise->>'weight_kg')::numeric,
        (v_exercise->>'duration')::int
      );

      v_exercise_order := v_exercise_order + 1;
    END LOOP;
  END LOOP;

  RETURN v_workout_id;
END;
$function$;

REVOKE ALL ON FUNCTION public.upsert_external_workout(text, jsonb) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.upsert_external_workout(text, jsonb) TO authenticated;
