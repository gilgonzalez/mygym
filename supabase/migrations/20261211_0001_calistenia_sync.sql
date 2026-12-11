-- ============================================================
-- Sincronización con Calistenia Coach (PWA)
-- ============================================================
-- Calistenia Coach entra con la misma cuenta de Supabase y:
--  1. Ejecuta workouts de MyGym y registra la sesión aquí (workout_logs).
--  2. Publica en MyGym las rutinas que genera su coach (workouts privados).
--  3. Sube los entrenos hechos en Calistenia como workout_logs.
--  4. Descarga los workout_logs hechos en MyGym a su historial.
--
-- Todo es idempotente gracias a external_id: reintentar una subida
-- (p. ej. al recuperar la conexión) nunca duplica nada.
-- Las funciones usan auth.uid(): no aceptan un id de usuario externo.
-- ============================================================

ALTER TABLE public.workouts
  ADD COLUMN IF NOT EXISTS external_id text;

CREATE UNIQUE INDEX IF NOT EXISTS workouts_user_external_id_key
  ON public.workouts(user_id, external_id)
  WHERE external_id IS NOT NULL;

ALTER TABLE public.workout_logs
  ADD COLUMN IF NOT EXISTS source text NOT NULL DEFAULT 'mygym',
  ADD COLUMN IF NOT EXISTS external_id text,
  ADD COLUMN IF NOT EXISTS details jsonb;

ALTER TABLE public.workout_logs
  DROP CONSTRAINT IF EXISTS workout_logs_source_check;

ALTER TABLE public.workout_logs
  ADD CONSTRAINT workout_logs_source_check CHECK (source IN ('mygym', 'calistenia'));

CREATE UNIQUE INDEX IF NOT EXISTS workout_logs_user_external_id_key
  ON public.workout_logs(user_id, external_id)
  WHERE external_id IS NOT NULL;

CREATE INDEX IF NOT EXISTS idx_workout_logs_user_source
  ON public.workout_logs(user_id, source, completed_at DESC);

-- ------------------------------------------------------------
-- Crear (una sola vez) un workout a partir de una rutina externa
-- ------------------------------------------------------------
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
BEGIN
  IF v_user_id IS NULL THEN
    RAISE EXCEPTION 'Authentication required';
  END IF;

  IF COALESCE(trim(p_external_id), '') = '' THEN
    RAISE EXCEPTION 'external_id is required';
  END IF;

  -- Dos subidas simultáneas del mismo entreno no deben crear dos workouts
  PERFORM pg_advisory_xact_lock(hashtext(v_user_id::text || ':w:' || p_external_id));

  SELECT id INTO v_workout_id
  FROM public.workouts
  WHERE user_id = v_user_id
    AND external_id = p_external_id;

  IF FOUND THEN
    RETURN v_workout_id;
  END IF;

  v_workout_id := public.create_complete_workout(v_user_id, p_workout_data);

  UPDATE public.workouts
  SET external_id = p_external_id
  WHERE id = v_workout_id;

  RETURN v_workout_id;
END;
$function$;

-- ------------------------------------------------------------
-- Registrar (una sola vez) un entreno hecho en Calistenia Coach
-- ------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.sync_external_workout_log(
  p_external_id text,
  p_workout_id uuid,
  p_completed_at timestamp with time zone,
  p_duration_seconds integer,
  p_xp_earned integer,
  p_details jsonb DEFAULT NULL,
  p_notes text DEFAULT NULL
)
RETURNS uuid
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $function$
DECLARE
  v_user_id uuid := auth.uid();
  v_log_id uuid;
  v_completed_at timestamp with time zone;
  v_duration integer := GREATEST(COALESCE(p_duration_seconds, 0), 0);
  v_minutes integer;
  v_xp integer := LEAST(GREATEST(COALESCE(p_xp_earned, 0), 0), 1000);
  v_stats public.user_stats%ROWTYPE;
  v_day date;
  v_last date;
BEGIN
  IF v_user_id IS NULL THEN
    RAISE EXCEPTION 'Authentication required';
  END IF;

  IF COALESCE(trim(p_external_id), '') = '' THEN
    RAISE EXCEPTION 'external_id is required';
  END IF;

  PERFORM pg_advisory_xact_lock(hashtext(v_user_id::text || ':l:' || p_external_id));

  SELECT id INTO v_log_id
  FROM public.workout_logs
  WHERE user_id = v_user_id
    AND external_id = p_external_id;

  IF FOUND THEN
    RETURN v_log_id;
  END IF;

  IF p_workout_id IS NOT NULL AND NOT public.can_access_workout(p_workout_id, v_user_id) THEN
    RAISE EXCEPTION 'Workout not accessible';
  END IF;

  -- Nunca en el futuro (relojes de móvil desajustados)
  v_completed_at := LEAST(COALESCE(p_completed_at, now()), now());
  v_minutes := round(v_duration / 60.0);

  INSERT INTO public.workout_logs (
    user_id, workout_id, started_at, completed_at, duration_seconds,
    xp_earned, notes, source, external_id, details
  )
  VALUES (
    v_user_id, p_workout_id, v_completed_at - make_interval(secs => v_duration), v_completed_at, v_duration,
    v_xp, p_notes, 'calistenia', p_external_id, p_details
  )
  RETURNING id INTO v_log_id;

  -- Estadísticas: mismas reglas que complete_workout_session, pero usando
  -- la fecha real del entreno (puede subirse días después si no había red)
  SELECT * INTO v_stats
  FROM public.user_stats
  WHERE user_id = v_user_id
  FOR UPDATE;

  IF NOT FOUND THEN
    INSERT INTO public.user_stats (user_id)
    VALUES (v_user_id)
    RETURNING * INTO v_stats;
  END IF;

  v_day := (v_completed_at AT TIME ZONE 'utc')::date;
  v_last := (v_stats.last_activity_date AT TIME ZONE 'utc')::date;

  -- Un entreno antiguo subido tarde suma totales, pero no toca la racha
  IF v_last IS NULL OR v_day > v_last THEN
    IF v_last IS NOT NULL AND v_day = v_last + 1 THEN
      v_stats.streak_current := COALESCE(v_stats.streak_current, 0) + 1;
    ELSE
      v_stats.streak_current := 1;
    END IF;
    v_stats.last_activity_date := v_completed_at;
    IF v_stats.streak_current > COALESCE(v_stats.streak_longest, 0) THEN
      v_stats.streak_longest := v_stats.streak_current;
    END IF;
  END IF;

  v_stats.current_xp := COALESCE(v_stats.current_xp, 0) + v_xp;
  v_stats.total_workouts := COALESCE(v_stats.total_workouts, 0) + 1;
  v_stats.total_minutes := COALESCE(v_stats.total_minutes, 0) + v_minutes;
  v_stats.level := COALESCE(v_stats.level, 1);
  v_stats.next_level_xp := COALESCE(v_stats.next_level_xp, 100);

  WHILE v_stats.current_xp >= v_stats.next_level_xp LOOP
    v_stats.current_xp := v_stats.current_xp - v_stats.next_level_xp;
    v_stats.level := v_stats.level + 1;
    v_stats.next_level_xp := floor(v_stats.next_level_xp * 1.2);
  END LOOP;

  -- Calistenia = fuerza + resistencia
  v_stats.attributes := COALESCE(v_stats.attributes, '{"strength": 0, "agility": 0, "endurance": 0, "wisdom": 0}'::jsonb);
  v_stats.attributes := jsonb_build_object(
    'strength', COALESCE((v_stats.attributes->>'strength')::int, 0) + 2,
    'agility', COALESCE((v_stats.attributes->>'agility')::int, 0),
    'endurance', COALESCE((v_stats.attributes->>'endurance')::int, 0) + 1,
    'wisdom', COALESCE((v_stats.attributes->>'wisdom')::int, 0)
  );

  UPDATE public.user_stats
  SET
    level = v_stats.level,
    current_xp = v_stats.current_xp,
    next_level_xp = v_stats.next_level_xp,
    streak_current = v_stats.streak_current,
    streak_longest = v_stats.streak_longest,
    last_activity_date = v_stats.last_activity_date,
    total_workouts = v_stats.total_workouts,
    total_minutes = v_stats.total_minutes,
    attributes = v_stats.attributes,
    updated_at = timezone('utc'::text, now())
  WHERE user_id = v_user_id;

  RETURN v_log_id;
END;
$function$;

REVOKE ALL ON FUNCTION public.upsert_external_workout(text, jsonb) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.upsert_external_workout(text, jsonb) TO authenticated;

REVOKE ALL ON FUNCTION public.sync_external_workout_log(text, uuid, timestamp with time zone, integer, integer, jsonb, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.sync_external_workout_log(text, uuid, timestamp with time zone, integer, integer, jsonb, text) TO authenticated;
