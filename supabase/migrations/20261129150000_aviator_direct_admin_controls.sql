-- Aviator operators with configuration access can save directly. Keep
-- historical proposals private and archive them when a new save supersedes them.
BEGIN;

CREATE OR REPLACE FUNCTION public.aviator_can_manage_settings()
RETURNS BOOLEAN LANGUAGE sql STABLE SECURITY DEFINER SET search_path = ''
AS $manage$
  SELECT EXISTS (
    SELECT 1 FROM public.profiles
    WHERE id = auth.uid() AND is_admin = TRUE
      AND admin_role IN ('admin', 'super_admin')
      AND COALESCE(is_suspended, FALSE) = FALSE
  );
$manage$;
REVOKE ALL ON FUNCTION public.aviator_can_manage_settings() FROM PUBLIC, anon, authenticated;

CREATE OR REPLACE FUNCTION public.aviator_admin_update_advanced_settings(
  p_settings JSONB,
  p_reason TEXT
) RETURNS JSONB
LANGUAGE plpgsql SECURITY DEFINER SET search_path = ''
AS $save$
DECLARE
  v_admin UUID := auth.uid();
  v_current public.aviator_settings%ROWTYPE;
  v_state JSONB;
BEGIN
  IF NOT public.aviator_can_manage_settings() THEN
    RAISE EXCEPTION 'Aviator configuration access required';
  END IF;
  IF jsonb_typeof(p_settings) IS DISTINCT FROM 'object' THEN
    RAISE EXCEPTION 'Invalid Aviator settings';
  END IF;
  IF char_length(trim(COALESCE(p_reason, ''))) < 5 THEN
    RAISE EXCEPTION 'A meaningful settings reason is required';
  END IF;

  SELECT * INTO STRICT v_current FROM public.aviator_settings WHERE id = TRUE FOR UPDATE;
  v_state := public.aviator_apply_settings_json(
    p_settings || jsonb_build_object('dual_approval_required', FALSE),
    v_admin, trim(p_reason), NULL
  );

  IF v_current.pending_settings IS NOT NULL THEN
    INSERT INTO public.audit_logs(admin_id, action, entity_type, entity_id, changes)
    VALUES (
      v_admin, 'aviator_configuration_superseded', 'aviator_settings', NULL,
      jsonb_build_object(
        'proposed_by', v_current.pending_settings_by,
        'proposed_at', v_current.pending_settings_at,
        'settings', v_current.pending_settings
      )
    );
    UPDATE public.aviator_settings
    SET pending_settings = NULL, pending_settings_by = NULL, pending_settings_at = NULL
    WHERE id = TRUE;
  END IF;

  RETURN jsonb_build_object('status', 'applied', 'state', v_state);
END;
$save$;

CREATE OR REPLACE FUNCTION public.aviator_admin_get_dashboard()
RETURNS JSONB
LANGUAGE plpgsql SECURITY DEFINER SET search_path=public
AS $$
DECLARE
  v_settings public.aviator_settings%ROWTYPE;
  v_round public.aviator_rounds%ROWTYPE;
  v_wager NUMERIC;
  v_payout NUMERIC;
  v_active INTEGER;
  v_exposure NUMERIC;
  v_alerts JSONB;
  v_versions JSONB;
  v_viewer UUID := auth.uid();
  v_show_full_history BOOLEAN := public.is_super_admin();
BEGIN
  IF NOT public.aviator_is_operator() THEN
    RAISE EXCEPTION 'Aviator operator authorization required';
  END IF;
  PERFORM public.aviator_sync_round();
  SELECT * INTO v_settings FROM public.aviator_settings WHERE id=TRUE;
  SELECT * INTO v_round FROM public.aviator_rounds ORDER BY round_number DESC LIMIT 1;

  SELECT COALESCE(SUM(stake),0),COALESCE(SUM(payout),0)
  INTO v_wager,v_payout
  FROM public.aviator_bets WHERE placed_at>=NOW()-INTERVAL '24 hours';

  SELECT COUNT(*),COALESCE(SUM(LEAST(
    v_settings.max_payout,
    stake*COALESCE(auto_cashout_multiplier,v_settings.max_multiplier)
  )),0)
  INTO v_active,v_exposure
  FROM public.aviator_bets
  WHERE round_id=v_round.id AND status='placed';

  SELECT COALESCE(jsonb_agg(to_jsonb(a) ORDER BY a.created_at DESC),'[]'::JSONB)
  INTO v_alerts FROM (
    SELECT id,round_id,alert_type,severity,message,created_at
    FROM public.aviator_alerts
    WHERE acknowledged_at IS NULL ORDER BY created_at DESC LIMIT 20
  ) a;

  SELECT COALESCE(jsonb_agg(to_jsonb(v) ORDER BY v.created_at DESC),'[]'::JSONB)
  INTO v_versions FROM (
    SELECT id, reason, created_at
    FROM public.aviator_setting_versions
    WHERE v_show_full_history OR changed_by = v_viewer
    ORDER BY created_at DESC LIMIT 10
  ) v;

  RETURN jsonb_build_object(
    'settings',jsonb_build_object(
      'is_enabled',v_settings.is_enabled,
      'is_paused',v_settings.is_paused,
      'maintenance_message',v_settings.maintenance_message,
      'betting_seconds',v_settings.betting_seconds,
      'cooldown_seconds',v_settings.cooldown_seconds,
      'growth_rate',v_settings.growth_rate,
      'min_stake',v_settings.min_stake,
      'max_stake',v_settings.max_stake,
      'max_multiplier',v_settings.max_multiplier,
      'max_payout',v_settings.max_payout,
      'house_edge_percent',v_settings.house_edge_percent,
      'max_bets_per_round',v_settings.max_bets_per_round,
      'max_round_exposure',v_settings.max_round_exposure,
      'max_user_daily_wager',v_settings.max_user_daily_wager,
      'max_user_daily_loss',v_settings.max_user_daily_loss,
      'auto_cashout_enabled',v_settings.auto_cashout_enabled,
      'min_auto_cashout',v_settings.min_auto_cashout,
      'max_auto_cashout',v_settings.max_auto_cashout,
      'reminder_minutes',v_settings.reminder_minutes,
      'high_exposure_alert_percent',v_settings.high_exposure_alert_percent,
      'low_data_mode_default',v_settings.low_data_mode_default,
      'sound_enabled_default',v_settings.sound_enabled_default,
      'vibration_enabled_default',v_settings.vibration_enabled_default
    ),
    'can_manage_settings',public.aviator_can_manage_settings(),
    'metrics',jsonb_build_object(
      'wager_24h',v_wager,'payout_24h',v_payout,
      'gross_gaming_revenue_24h',v_wager-v_payout,
      'rtp_24h',CASE WHEN v_wager>0 THEN ROUND(v_payout/v_wager*100,2) ELSE 0 END,
      'active_bets',v_active,'round_exposure',v_exposure,
      'round_exposure_percent',CASE WHEN v_settings.max_round_exposure>0
        THEN ROUND(v_exposure/v_settings.max_round_exposure*100,2) ELSE 0 END
    ),
    'alerts',v_alerts,'versions',v_versions
  );
END
$$;

UPDATE public.aviator_settings
SET dual_approval_required = FALSE
WHERE id = TRUE AND dual_approval_required;

REVOKE ALL ON FUNCTION public.aviator_admin_approve_pending(BOOLEAN, TEXT)
  FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.aviator_admin_update_advanced_settings(JSONB, TEXT) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.aviator_admin_update_advanced_settings(JSONB, TEXT) TO authenticated;
REVOKE ALL ON FUNCTION public.aviator_admin_get_dashboard() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.aviator_admin_get_dashboard() TO authenticated;

NOTIFY pgrst, 'reload schema';
COMMIT;
