-- 006 · WhatsApp por QR code individual (cada pessoa liga o próprio número)
CREATE TABLE IF NOT EXISTS public.wa_sessoes (
  user_id uuid PRIMARY KEY REFERENCES auth.users(id) ON DELETE CASCADE,
  token text NOT NULL UNIQUE DEFAULT encode(gen_random_bytes(24), 'hex'),
  status text NOT NULL DEFAULT 'DESCONECTADO',
  numero text, nome text,
  painel_url text NOT NULL DEFAULT 'http://localhost:3000/dashboard',
  ultimo_evento_em timestamptz, atualizado_em timestamptz NOT NULL DEFAULT now());
ALTER TABLE public.wa_sessoes ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.wa_sessoes FROM anon, authenticated;
GRANT SELECT (user_id, status, numero, nome, painel_url, ultimo_evento_em, atualizado_em) ON public.wa_sessoes TO authenticated;
DROP POLICY IF EXISTS "Ve a propria sessao wa" ON public.wa_sessoes;
CREATE POLICY "Ve a propria sessao wa" ON public.wa_sessoes FOR SELECT USING (user_id = auth.uid() OR public.has_role(auth.uid(), 'admin'));
DO $$ BEGIN ALTER PUBLICATION supabase_realtime ADD TABLE public.wa_sessoes; EXCEPTION WHEN duplicate_object THEN NULL; END $$;

ALTER TABLE public.wa_mensagens ADD COLUMN IF NOT EXISTS user_id uuid REFERENCES auth.users(id) ON DELETE SET NULL;
DROP POLICY IF EXISTS "Equipe ve mensagens" ON public.wa_mensagens;
CREATE POLICY "Equipe ve mensagens" ON public.wa_mensagens FOR SELECT USING (
  CASE WHEN lead_id IS NULL THEN (user_id = auth.uid() OR public.has_role(auth.uid(), 'admin'))
       ELSE public.is_team_member(auth.uid()) END);

-- cada pessoa pega (e cria, se não existir) a própria sessão, com o token secreto
CREATE OR REPLACE FUNCTION public.minha_sessao_wa() RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE r public.wa_sessoes;
BEGIN
  IF auth.uid() IS NULL OR NOT public.is_team_member(auth.uid()) THEN RAISE EXCEPTION 'Sem permissão'; END IF;
  INSERT INTO public.wa_sessoes (user_id) VALUES (auth.uid()) ON CONFLICT (user_id) DO NOTHING;
  SELECT * INTO r FROM public.wa_sessoes WHERE user_id = auth.uid();
  RETURN to_jsonb(r);
END $$;
REVOKE ALL ON FUNCTION public.minha_sessao_wa() FROM public, anon;
GRANT EXECUTE ON FUNCTION public.minha_sessao_wa() TO authenticated;

-- troca o token (se vazou ou para reinstalar)
CREATE OR REPLACE FUNCTION public.wa_novo_token() RETURNS text LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE t text := encode(gen_random_bytes(24), 'hex');
BEGIN
  IF auth.uid() IS NULL OR NOT public.is_team_member(auth.uid()) THEN RAISE EXCEPTION 'Sem permissão'; END IF;
  INSERT INTO public.wa_sessoes (user_id, token) VALUES (auth.uid(), t) ON CONFLICT (user_id) DO UPDATE SET token = t, status = 'DESCONECTADO', atualizado_em = now();
  RETURN t;
END $$;
REVOKE ALL ON FUNCTION public.wa_novo_token() FROM public, anon;
GRANT EXECUTE ON FUNCTION public.wa_novo_token() TO authenticated;

CREATE OR REPLACE FUNCTION public.wa_set_painel(p_url text) RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
BEGIN
  IF auth.uid() IS NULL OR NOT public.is_team_member(auth.uid()) THEN RAISE EXCEPTION 'Sem permissão'; END IF;
  IF p_url !~ '^https?://[^\s"<>]{3,300}$' THEN RAISE EXCEPTION 'Endereço inválido'; END IF;
  UPDATE public.wa_sessoes SET painel_url = p_url, atualizado_em = now() WHERE user_id = auth.uid();
END $$;

CREATE OR REPLACE FUNCTION public.wa_webhook(jsonb) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
  b jsonb := $1;
  hdr json := nullif(current_setting('request.headers', true), '')::json;
  v_user uuid;
  ev text := b->>'event';
  p jsonb := b->'payload';
  v_me text; v_from_me boolean; v_jid text; v_tel text; v_nome text; v_txt text; v_lead public.leads; v_actor uuid; v_wa_id text; v_ts timestamptz;
  ADMIN uuid := (SELECT user_id FROM public.user_roles WHERE role = 'admin' ORDER BY created_at LIMIT 1);
BEGIN
  IF hdr IS NULL OR coalesce(hdr->>'x-my7-token', '') = '' THEN RAISE EXCEPTION 'nao autorizado'; END IF;
  SELECT user_id INTO v_user FROM public.wa_sessoes WHERE token = hdr->>'x-my7-token';
  IF v_user IS NULL THEN RAISE EXCEPTION 'nao autorizado'; END IF;

  IF ev = 'session.status' THEN
    UPDATE public.wa_sessoes SET status = coalesce(p->>'status', status),
      numero = coalesce(public.wa_norm(b->'me'->>'id'), numero), nome = coalesce(b->'me'->>'pushName', nome),
      ultimo_evento_em = now(), atualizado_em = now() WHERE user_id = v_user;
    RETURN jsonb_build_object('ok', true);
  END IF;
  IF ev NOT IN ('message', 'message.any') OR p IS NULL THEN RETURN jsonb_build_object('ok', true, 'ignorado', ev); END IF;

  UPDATE public.wa_sessoes SET status = 'WORKING', ultimo_evento_em = now(),
    numero = coalesce(public.wa_norm(b->'me'->>'id'), numero) WHERE user_id = v_user AND status <> 'WORKING';

  v_from_me := coalesce((p->>'fromMe')::boolean, false);
  v_jid := CASE WHEN v_from_me THEN p->>'to' ELSE p->>'from' END;
  IF v_jid IS NULL OR v_jid ~ '@(g\.us|broadcast|newsletter)$' OR v_jid LIKE 'status@%' THEN RETURN jsonb_build_object('ok', true, 'ignorado', 'grupo'); END IF;
  -- contatos com ID oculto (@lid): tenta o número alternativo que o WhatsApp manda junto
  IF v_jid LIKE '%@lid' THEN
    v_jid := coalesce(p->'_data'->'key'->>'remoteJidAlt', p->'_data'->'key'->>'senderPn', p->'_data'->'Info'->>'SenderAlt',
                      p->'_data'->'Info'->>'RecipientAlt', p->'_data'->>'remoteJidAlt');
  END IF;
  v_tel := public.wa_norm(v_jid);
  IF v_tel IS NULL OR v_tel !~ '^[0-9]{10,13}$' THEN RETURN jsonb_build_object('ok', true, 'ignorado', 'sem_numero'); END IF;

  v_nome := left(coalesce(nullif(p->'_data'->>'notifyName', ''), nullif(p->'_data'->'Info'->>'PushName', ''), nullif(p->'_data'->>'pushName', '')), 120);
  v_txt := left(coalesce(nullif(p->>'body', ''), CASE WHEN (p->>'hasMedia')::boolean THEN '[mídia]' END, ''), 4000);
  v_wa_id := left(coalesce(p->>'id', md5(b::text)), 300);
  v_ts := coalesce(to_timestamp(nullif(p->>'timestamp', '')::double precision), now());
  IF v_ts > now() + interval '5 minutes' THEN v_ts := now(); END IF;

  SELECT * INTO v_lead FROM public.leads WHERE whatsapp = v_tel ORDER BY created_at DESC LIMIT 1;

  -- conversa com quem não é lead e foi você que mandou: não guarda nada
  IF v_lead.id IS NULL AND v_from_me THEN RETURN jsonb_build_object('ok', true, 'ignorado', 'nao_lead'); END IF;

  INSERT INTO public.wa_mensagens (user_id, wa_id, lead_id, telefone, nome, direcao, texto, midia, criado_em)
  VALUES (v_user, v_wa_id, v_lead.id, v_tel, CASE WHEN v_from_me THEN NULL ELSE v_nome END, CASE WHEN v_from_me THEN 'out' ELSE 'in' END,
          v_txt, coalesce((p->>'hasMedia')::boolean, false), v_ts)
  ON CONFLICT (wa_id) DO NOTHING;
  IF NOT FOUND THEN RETURN jsonb_build_object('ok', true, 'duplicada', true); END IF;

  PERFORM set_config('my7.rpc', '1', true);

  IF v_lead.id IS NOT NULL THEN
    v_actor := CASE WHEN v_from_me THEN v_user ELSE coalesce(v_lead.responsavel_id, v_user, ADMIN) END;
    IF v_from_me THEN
      -- mensagem enviada pelo celular conta como WhatsApp da cadência (no máx. 1 registro a cada 30 min)
      IF NOT EXISTS (SELECT 1 FROM public.atividades WHERE lead_id = v_lead.id AND tipo = 'whatsapp' AND created_at > now() - interval '30 minutes') THEN
        INSERT INTO public.atividades (lead_id, user_id, tipo, resultado, descricao)
        VALUES (v_lead.id, v_actor, 'whatsapp', 'enviada', left('Enviado pelo celular (automático): ' || v_txt, 2000));
      END IF;
    ELSE
      IF NOT EXISTS (SELECT 1 FROM public.atividades WHERE lead_id = v_lead.id AND tipo = 'resposta_lead' AND created_at > now() - interval '30 minutes') THEN
        INSERT INTO public.atividades (lead_id, user_id, tipo, resultado, descricao)
        VALUES (v_lead.id, v_actor, 'resposta_lead', 'respondeu_whatsapp', left('Respondeu no WhatsApp: ' || v_txt, 2000));
      END IF;
      IF v_lead.status = 'lista_fria' THEN UPDATE public.leads SET status = 'em_contato' WHERE id = v_lead.id; END IF;
      IF NOT EXISTS (SELECT 1 FROM public.alertas WHERE lead_id = v_lead.id AND status = 'aberto' AND criado_em > now() - interval '2 hours') THEN
        INSERT INTO public.alertas (tipo, quantidade, campanha_nome, status, lead_id, telefone, nome_contato, texto)
        VALUES ('whatsapp', 1, 'Respondeu no WhatsApp', 'aberto', v_lead.id, v_tel, coalesce(v_lead.nome, v_nome), left(v_txt, 300));
      END IF;
    END IF;
    -- a atividade automática não deve "assumir" o lead para ninguém
    IF v_lead.responsavel_id IS NULL THEN UPDATE public.leads SET responsavel_id = NULL, assumido_em = NULL WHERE id = v_lead.id; END IF;
  ELSE
    -- número novo escreveu: avisa (1 alerta por número a cada 24h)
    IF NOT EXISTS (SELECT 1 FROM public.alertas WHERE telefone = v_tel AND criado_em > now() - interval '24 hours') THEN
      INSERT INTO public.alertas (tipo, quantidade, campanha_nome, status, telefone, nome_contato, texto)
      VALUES ('whatsapp', 1, 'Nova conversa no WhatsApp', 'aberto', v_tel, v_nome, left(v_txt, 300));
    END IF;
  END IF;
  RETURN jsonb_build_object('ok', true);
END $$;
REVOKE ALL ON FUNCTION public.wa_webhook(jsonb) FROM public;
GRANT EXECUTE ON FUNCTION public.wa_webhook(jsonb) TO anon, authenticated;
