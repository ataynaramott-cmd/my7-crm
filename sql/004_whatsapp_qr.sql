-- 004 · WhatsApp por QR code (WAHA rodando no computador/servidor do usuário)
-- O WAHA envia eventos (message.any, session.status) para /rest/v1/rpc/wa_webhook
-- com os cabeçalhos "apikey" (chave publicável) e "x-my7-token" (segredo guardado em wa_config).
-- Já aplicado no banco via query_database; este arquivo é documentação.

-- Nova origem e novo resultado de atividade
DO $$ DECLARE c text; BEGIN
  SELECT conname INTO c FROM pg_constraint WHERE conrelid = 'public.atividades'::regclass AND contype = 'c'
    AND pg_get_constraintdef(oid) LIKE '%visualizada_sem_resposta%';
  IF c IS NOT NULL THEN EXECUTE format('ALTER TABLE public.atividades DROP CONSTRAINT %I', c); END IF;
END $$;
ALTER TABLE public.atividades ADD CONSTRAINT atividades_tipo_resultado_check CHECK (
  (tipo = 'ligacao' AND resultado IN ('atendeu','nao_atendeu','caixa_postal','numero_errado'))
  OR (tipo = 'whatsapp' AND resultado IN ('enviada','visualizada_sem_resposta'))
  OR (tipo = 'resposta_lead' AND resultado IN ('interessado','pediu_mais_info','sem_interesse','pediu_retorno_depois','respondeu_whatsapp'))
  OR (tipo IN ('email','reuniao_agendada','nota') AND resultado IS NULL));

-- Alertas passam a carregar o contato da conversa
ALTER TABLE public.alertas ADD COLUMN IF NOT EXISTS telefone text, ADD COLUMN IF NOT EXISTS nome_contato text, ADD COLUMN IF NOT EXISTS texto text;

-- Configuração (segredo) — sem políticas: ninguém lê pela API
CREATE TABLE IF NOT EXISTS public.wa_config (id text PRIMARY KEY CHECK (id = 'principal'), token text NOT NULL, criar_alerta_desconhecido boolean NOT NULL DEFAULT true);
ALTER TABLE public.wa_config ENABLE ROW LEVEL SECURITY;

-- Estado da conexão (o CRM mostra)
CREATE TABLE IF NOT EXISTS public.wa_conexao (
  id text PRIMARY KEY CHECK (id = 'principal'),
  status text NOT NULL DEFAULT 'DESCONECTADO',
  numero text, nome text,
  painel_url text NOT NULL DEFAULT 'http://localhost:3000/dashboard',
  ultimo_evento_em timestamptz, atualizado_em timestamptz NOT NULL DEFAULT now());
ALTER TABLE public.wa_conexao ENABLE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS "Equipe ve conexao" ON public.wa_conexao;
CREATE POLICY "Equipe ve conexao" ON public.wa_conexao FOR SELECT USING (public.is_team_member(auth.uid()));
INSERT INTO public.wa_conexao (id) VALUES ('principal') ON CONFLICT DO NOTHING;

-- Mensagens (só de leads ou de contatos novos que escreveram; conversas pessoais com não-leads não são guardadas)
CREATE TABLE IF NOT EXISTS public.wa_mensagens (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  wa_id text UNIQUE,
  lead_id uuid REFERENCES public.leads(id) ON DELETE CASCADE,
  telefone text, nome text,
  direcao text NOT NULL CHECK (direcao IN ('in','out')),
  texto text, midia boolean NOT NULL DEFAULT false,
  criado_em timestamptz NOT NULL DEFAULT now());
CREATE INDEX IF NOT EXISTS wa_mensagens_lead_idx ON public.wa_mensagens (lead_id, criado_em DESC);
CREATE INDEX IF NOT EXISTS wa_mensagens_tel_idx ON public.wa_mensagens (telefone) WHERE lead_id IS NULL;
ALTER TABLE public.wa_mensagens ENABLE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS "Equipe ve mensagens" ON public.wa_mensagens;
CREATE POLICY "Equipe ve mensagens" ON public.wa_mensagens FOR SELECT USING (
  CASE WHEN lead_id IS NULL THEN public.is_team_member(auth.uid())
       ELSE EXISTS (SELECT 1 FROM public.leads l WHERE l.id = lead_id AND public.pode_ver_lead(l.responsavel_id)) END);
DO $$ BEGIN ALTER PUBLICATION supabase_realtime ADD TABLE public.wa_mensagens; EXCEPTION WHEN duplicate_object THEN NULL; END $$;
DO $$ BEGIN ALTER PUBLICATION supabase_realtime ADD TABLE public.wa_conexao; EXCEPTION WHEN duplicate_object THEN NULL; END $$;

-- Número no padrão do CRM: 55 + DDD + número; celular sempre com o 9
CREATE OR REPLACE FUNCTION public.wa_norm(p text) RETURNS text LANGUAGE sql IMMUTABLE AS $$
  SELECT CASE
    WHEN d IS NULL OR d = '' THEN NULL
    WHEN length(d) = 12 AND left(d, 2) = '55' AND substr(d, 5, 1) IN ('6','7','8','9') THEN left(d, 4) || '9' || substr(d, 5)
    ELSE d END
  FROM (SELECT regexp_replace(split_part(coalesce(p, ''), '@', 1), '\D', '', 'g') AS d) x $$;

-- Ao criar um lead, junta as mensagens que chegaram antes do cadastro
CREATE OR REPLACE FUNCTION public.leads_after_insert_wa() RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
BEGIN
  UPDATE public.wa_mensagens SET lead_id = NEW.id WHERE lead_id IS NULL AND telefone = NEW.whatsapp;
  RETURN NEW;
END $$;
DROP TRIGGER IF EXISTS leads_wa_link ON public.leads;
CREATE TRIGGER leads_wa_link AFTER INSERT ON public.leads FOR EACH ROW EXECUTE FUNCTION public.leads_after_insert_wa();

-- Webhook do WAHA
CREATE OR REPLACE FUNCTION public.wa_webhook(jsonb) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
  b jsonb := $1;
  hdr json := nullif(current_setting('request.headers', true), '')::json;
  cfg public.wa_config;
  ev text := b->>'event';
  p jsonb := b->'payload';
  v_me text; v_from_me boolean; v_jid text; v_tel text; v_nome text; v_txt text; v_lead public.leads; v_actor uuid; v_wa_id text; v_ts timestamptz;
  ADMIN uuid := (SELECT user_id FROM public.user_roles WHERE role = 'admin' ORDER BY created_at LIMIT 1);
BEGIN
  SELECT * INTO cfg FROM public.wa_config WHERE id = 'principal';
  IF cfg IS NULL OR hdr IS NULL OR coalesce(hdr->>'x-my7-token', '') <> cfg.token THEN RAISE EXCEPTION 'nao autorizado'; END IF;

  IF ev = 'session.status' THEN
    UPDATE public.wa_conexao SET status = coalesce(p->>'status', status),
      numero = coalesce(public.wa_norm(b->'me'->>'id'), numero), nome = coalesce(b->'me'->>'pushName', nome),
      ultimo_evento_em = now(), atualizado_em = now() WHERE id = 'principal';
    RETURN jsonb_build_object('ok', true);
  END IF;
  IF ev NOT IN ('message', 'message.any') OR p IS NULL THEN RETURN jsonb_build_object('ok', true, 'ignorado', ev); END IF;

  UPDATE public.wa_conexao SET status = 'WORKING', ultimo_evento_em = now(),
    numero = coalesce(public.wa_norm(b->'me'->>'id'), numero) WHERE id = 'principal' AND status <> 'WORKING';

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

  INSERT INTO public.wa_mensagens (wa_id, lead_id, telefone, nome, direcao, texto, midia, criado_em)
  VALUES (v_wa_id, v_lead.id, v_tel, CASE WHEN v_from_me THEN NULL ELSE v_nome END, CASE WHEN v_from_me THEN 'out' ELSE 'in' END,
          v_txt, coalesce((p->>'hasMedia')::boolean, false), v_ts)
  ON CONFLICT (wa_id) DO NOTHING;
  IF NOT FOUND THEN RETURN jsonb_build_object('ok', true, 'duplicada', true); END IF;

  PERFORM set_config('my7.rpc', '1', true);

  IF v_lead.id IS NOT NULL THEN
    v_actor := coalesce(v_lead.responsavel_id, ADMIN);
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
    IF cfg.criar_alerta_desconhecido AND NOT EXISTS (SELECT 1 FROM public.alertas WHERE telefone = v_tel AND criado_em > now() - interval '24 hours') THEN
      INSERT INTO public.alertas (tipo, quantidade, campanha_nome, status, telefone, nome_contato, texto)
      VALUES ('whatsapp', 1, 'Nova conversa no WhatsApp', 'aberto', v_tel, v_nome, left(v_txt, 300));
    END IF;
  END IF;
  RETURN jsonb_build_object('ok', true);
END $$;
REVOKE ALL ON FUNCTION public.wa_webhook(jsonb) FROM public;
GRANT EXECUTE ON FUNCTION public.wa_webhook(jsonb) TO anon, authenticated;

-- Admin troca o endereço do painel do QR code
CREATE OR REPLACE FUNCTION public.wa_set_painel(p_url text) RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
BEGIN
  IF NOT public.has_role(auth.uid(), 'admin') THEN RAISE EXCEPTION 'Sem permissão'; END IF;
  IF p_url !~ '^https?://[^\s"<>]{3,300}$' THEN RAISE EXCEPTION 'Endereço inválido'; END IF;
  UPDATE public.wa_conexao SET painel_url = p_url, atualizado_em = now() WHERE id = 'principal';
END $$;
GRANT EXECUTE ON FUNCTION public.wa_set_painel(text) TO authenticated;
