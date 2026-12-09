-- MY7 CRM — 005 · políticas que dependem da 002, gatilho de leads, crm_bootstrap (com alertas) e agendamentos
DROP POLICY IF EXISTS "Equipe insere atividades" ON public.atividades;
CREATE POLICY "Equipe insere atividades" ON public.atividades FOR INSERT TO authenticated
  WITH CHECK (user_id = auth.uid() AND public.is_team_member(auth.uid()));
DROP POLICY IF EXISTS "Equipe ve alertas" ON public.alertas;
CREATE POLICY "Equipe ve alertas" ON public.alertas FOR SELECT TO authenticated USING (public.is_team_member(auth.uid()));

DROP TRIGGER IF EXISTS leads_before_update_trg ON public.leads;
CREATE TRIGGER leads_before_update_trg BEFORE UPDATE ON public.leads FOR EACH ROW EXECUTE FUNCTION public.leads_before_update();

-- crm_bootstrap: igual à 002, acrescentando 'alertas' (o CRM lê d.alertas)
CREATE OR REPLACE FUNCTION public.crm_bootstrap()
RETURNS jsonb LANGUAGE plpgsql VOLATILE SECURITY INVOKER SET search_path = public AS $$
DECLARE
  uid uuid := auth.uid();
  v_role text;
  v_team boolean;
  v_admin boolean;
BEGIN
  IF uid IS NULL THEN RAISE EXCEPTION 'Não autenticado'; END IF;
  v_role := public.papel_de(uid);
  v_team := public.is_team_member(uid);
  v_admin := v_role = 'admin';
  IF v_team THEN PERFORM public.mover_para_lista_fria(); END IF;
  RETURN jsonb_build_object(
    'role', v_role,
    'active', v_team,
    'server_time', now(),
    'profile', (SELECT to_jsonb(p) FROM public.profiles p WHERE p.id = uid),
    'leads', CASE WHEN v_team THEN coalesce((SELECT jsonb_agg(to_jsonb(l) ORDER BY l.created_at DESC) FROM (SELECT * FROM public.leads ORDER BY created_at DESC LIMIT 3000) l), '[]'::jsonb) ELSE '[]'::jsonb END,
    'atividades', CASE WHEN v_team THEN coalesce((SELECT jsonb_agg(to_jsonb(a) ORDER BY a.created_at DESC) FROM (SELECT * FROM public.atividades ORDER BY created_at DESC LIMIT 10000) a), '[]'::jsonb) ELSE '[]'::jsonb END,
    'alertas', CASE WHEN v_team THEN coalesce((SELECT jsonb_agg(to_jsonb(x) ORDER BY x.criado_em DESC) FROM (SELECT * FROM public.alertas ORDER BY criado_em DESC LIMIT 300) x), '[]'::jsonb) ELSE '[]'::jsonb END,
    'profiles', coalesce((SELECT jsonb_agg(jsonb_build_object('id', p.id, 'nome', p.nome, 'avatar', p.avatar, 'ativo', p.ativo, 'email', p.email)) FROM public.profiles p), '[]'::jsonb),
    'closers', CASE WHEN v_team THEN coalesce((SELECT jsonb_agg(to_jsonb(c)) FROM public.listar_closers() c), '[]'::jsonb) ELSE '[]'::jsonb END,
    'team', CASE WHEN v_admin THEN coalesce((SELECT jsonb_agg(to_jsonb(t)) FROM public.listar_equipe() t), '[]'::jsonb) ELSE '[]'::jsonb END,
    'ganhos', CASE WHEN v_admin THEN coalesce((SELECT jsonb_agg(to_jsonb(g) ORDER BY g.data_fechamento DESC) FROM public.ganhos g), '[]'::jsonb) ELSE '[]'::jsonb END,
    'contratos', CASE WHEN v_admin THEN coalesce((SELECT jsonb_agg(to_jsonb(c) ORDER BY c.created_at DESC) FROM public.contratos c), '[]'::jsonb) ELSE '[]'::jsonb END,
    'ads', CASE WHEN v_admin THEN coalesce((SELECT jsonb_agg(to_jsonb(a) ORDER BY a.data DESC) FROM (SELECT * FROM public.ads_metricas WHERE data >= current_date - 400) a), '[]'::jsonb) ELSE '[]'::jsonb END,
    'integracao', CASE WHEN v_admin THEN (SELECT jsonb_build_object('conta_id', i.conta_id, 'ativo', i.ativo, 'tem_token', i.tem_token, 'api_version', i.api_version, 'ultima_sync', i.ultima_sync, 'ultimo_status', i.ultimo_status, 'ultimo_erro', i.ultimo_erro) FROM public.integracoes i WHERE i.id = 'meta') ELSE NULL END
  );
END $$;
REVOKE ALL ON FUNCTION public.crm_bootstrap() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.crm_bootstrap() TO authenticated;

SELECT cron.schedule('meta-sync', '7 * * * *', $c$SELECT public.meta_sync_start(30);$c$);
SELECT cron.schedule('meta-collect', '*/5 * * * *', $c$SELECT public.meta_sync_collect();$c$);
SELECT cron.schedule('lista-fria', '17 * * * *', $c$SELECT public.mover_para_lista_fria();$c$);
