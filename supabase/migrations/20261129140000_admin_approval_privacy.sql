-- Expose approval status without exposing internal staff identities.
BEGIN;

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
  v_can_review BOOLEAN := public.is_super_admin();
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
    SELECT id, approved_by IS NOT NULL AS dual_approved,
      CASE WHEN v_can_review THEN reason END AS reason, created_at
    FROM public.aviator_setting_versions ORDER BY created_at DESC LIMIT 10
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
      'vibration_enabled_default',v_settings.vibration_enabled_default,
      'dual_approval_required',v_settings.dual_approval_required
    ),
    'has_pending_approval',v_settings.pending_settings IS NOT NULL,
    'can_decide_pending',v_can_review
      AND v_settings.pending_settings IS NOT NULL
      AND v_settings.pending_settings_by IS NOT NULL
      AND v_settings.pending_settings_by <> auth.uid(),
    'pending_settings_at',CASE WHEN v_can_review THEN v_settings.pending_settings_at END,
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

-- The dashboard already enforces operator access and the separate decision
-- function still verifies the authenticated reviewer and maker separation.
REVOKE ALL ON FUNCTION public.aviator_admin_get_dashboard() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.aviator_admin_get_dashboard() TO authenticated;

-- Restrictive policies also cover any older permissive policy still installed.
DROP POLICY IF EXISTS protect_super_admin_profile_visibility ON public.profiles;
CREATE POLICY protect_super_admin_profile_visibility
  ON public.profiles AS RESTRICTIVE FOR SELECT TO authenticated
  USING (id = auth.uid() OR admin_role IS DISTINCT FROM 'super_admin' OR public.is_super_admin());

DROP POLICY IF EXISTS protect_super_admin_profile_from_anon ON public.profiles;
CREATE POLICY protect_super_admin_profile_from_anon
  ON public.profiles AS RESTRICTIVE FOR SELECT TO anon
  USING (admin_role IS DISTINCT FROM 'super_admin');

DROP POLICY IF EXISTS protect_raw_audit_log_identity ON public.audit_logs;
CREATE POLICY protect_raw_audit_log_identity
  ON public.audit_logs AS RESTRICTIVE FOR SELECT TO authenticated
  USING (public.is_super_admin());

REVOKE SELECT ON public.audit_logs FROM PUBLIC, anon;

-- Finance uses a viewer-specific projection rather than raw identity columns.
CREATE OR REPLACE FUNCTION public.list_finance_approval_queue()
RETURNS TABLE (
  id UUID, action_type TEXT, entity_id UUID, is_maker BOOLEAN,
  request_note TEXT, payload JSONB, status TEXT, created_at TIMESTAMPTZ
)
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = ''
AS $queue$
DECLARE
  v_actor UUID := auth.uid();
  v_super BOOLEAN := public.is_super_admin();
BEGIN
  IF v_actor IS NULL OR NOT public.has_admin_role(ARRAY['finance']) THEN
    RAISE EXCEPTION 'Finance authorization required';
  END IF;

  RETURN QUERY
  SELECT a.id, a.action_type, a.entity_id, a.requested_by = v_actor,
    CASE WHEN v_super OR a.requested_by = v_actor THEN a.request_note END,
    jsonb_build_object(
      'amount', COALESCE(d.amount, w.amount),
      'user_id', CASE WHEN v_super OR p.admin_role IS DISTINCT FROM 'super_admin' THEN p.id END,
      'destination', CASE WHEN v_super OR p.admin_role IS DISTINCT FROM 'super_admin'
        THEN right(w.destination_reference, 6) END
    ),
    a.status, a.created_at
  FROM public.admin_approval_requests a
  LEFT JOIN public.manual_deposit_requests d ON a.action_type = 'manual_deposit' AND d.id = a.entity_id
  LEFT JOIN public.manual_withdrawal_requests w ON a.action_type = 'large_withdrawal' AND w.id = a.entity_id
  LEFT JOIN public.profiles p ON p.id = COALESCE(d.user_id, w.user_id)
  WHERE a.action_type IN ('manual_deposit', 'large_withdrawal') AND a.status = 'pending'
  ORDER BY a.created_at DESC, a.id DESC
  LIMIT 100;
END;
$queue$;

REVOKE ALL ON FUNCTION public.list_finance_approval_queue() FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.list_finance_approval_queue() TO authenticated;
REVOKE SELECT ON public.admin_approval_requests FROM PUBLIC, anon, authenticated;

-- Preserve normal payment status and customer data while keeping staff IDs internal.
REVOKE SELECT ON public.payment_methods, public.manual_deposit_requests, public.manual_withdrawal_requests
  FROM PUBLIC, anon, authenticated;
GRANT SELECT (id, name, code, method_type, provider_code, currency, network, destination_reference, instructions, min_amount, max_amount, is_enabled, display_order, archived_at) ON public.payment_methods TO authenticated;
GRANT SELECT (id, user_id, payment_method_id, amount, transaction_reference, status, user_note, review_note, created_at, proof_file_path, risk_score) ON public.manual_deposit_requests TO authenticated;
GRANT SELECT (id, user_id, payment_method_id, amount, destination_reference, status, user_note, review_note, created_at, risk_score, payment_reference) ON public.manual_withdrawal_requests TO authenticated;

DROP POLICY IF EXISTS protect_private_deposit_subject ON public.manual_deposit_requests;
CREATE POLICY protect_private_deposit_subject
  ON public.manual_deposit_requests AS RESTRICTIVE FOR SELECT TO authenticated
  USING (user_id = auth.uid() OR EXISTS (SELECT 1 FROM public.profiles p WHERE p.id = user_id));

DROP POLICY IF EXISTS protect_private_withdrawal_subject ON public.manual_withdrawal_requests;
CREATE POLICY protect_private_withdrawal_subject
  ON public.manual_withdrawal_requests AS RESTRICTIVE FOR SELECT TO authenticated
  USING (user_id = auth.uid() OR EXISTS (SELECT 1 FROM public.profiles p WHERE p.id = user_id));

NOTIFY pgrst, 'reload schema';
COMMIT;
