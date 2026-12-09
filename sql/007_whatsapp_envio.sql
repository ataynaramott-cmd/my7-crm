-- 007: envio de mensagens pelo CRM (fila). O programa no computador de cada pessoa busca a fila e envia.
CREATE TABLE IF NOT EXISTS public.wa_fila (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  user_id uuid NOT NULL REFERENCES auth.users(id) ON DELETE CASCADE,
  lead_id uuid REFERENCES public.leads(id) ON DELETE SET NULL,
  telefone text NOT NULL,
  texto text NOT NULL CHECK (char_length(texto) BETWEEN 1 AND 1000),
  status text NOT NULL DEFAULT 'pendente' CHECK (status IN ('pendente','enviando','enviada','erro')),
  erro text,
  criado_em timestamptz NOT NULL DEFAULT now(),
  enviado_em timestamptz
);
CREATE INDEX IF NOT EXISTS wa_fila_user_status_idx ON public.wa_fila (user_id, status, criado_em);
ALTER TABLE public.wa_fila ENABLE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS "Ve a propria fila" ON public.wa_fila;
CREATE POLICY "Ve a propria fila" ON public.wa_fila FOR SELECT USING (user_id = auth.uid() OR public.has_role(auth.uid(), 'admin'));
DO $$ BEGIN ALTER PUBLICATION supabase_realtime ADD TABLE public.wa_fila; EXCEPTION WHEN duplicate_object THEN NULL; END $$;

-- coloca uma mensagem na fila (limite diário por pessoa)
CREATE OR REPLACE FUNCTION public.wa_enfileirar(p_lead uuid, p_texto text) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE v_tel text; v_n int; v_id uuid; v_txt text := btrim(coalesce(p_texto, '')); v_st text;
  LIMITE constant int := 30;
BEGIN
  IF auth.uid() IS NULL OR NOT public.is_team_member(auth.uid()) THEN RAISE EXCEPTION 'Sem permissão'; END IF;
  IF v_txt = '' THEN RAISE EXCEPTION 'Escreva a mensagem'; END IF;
  IF char_length(v_txt) > 1000 THEN RAISE EXCEPTION 'Mensagem muito longa (máx. 1000 caracteres)'; END IF;
  SELECT status INTO v_st FROM public.wa_sessoes WHERE user_id = auth.uid();
  IF v_st IS DISTINCT FROM 'WORKING' THEN RAISE EXCEPTION 'Seu WhatsApp não está conectado. Abra o iniciar.bat no seu computador.'; END IF;
  SELECT whatsapp INTO v_tel FROM public.leads WHERE id = p_lead;
  IF v_tel IS NULL OR v_tel !~ '^[0-9]{10,13}$' THEN RAISE EXCEPTION 'Este lead não tem WhatsApp válido'; END IF;
  SELECT count(*) INTO v_n FROM public.wa_fila WHERE user_id = auth.uid() AND status <> 'erro'
    AND criado_em >= (date_trunc('day', now() AT TIME ZONE 'America/Sao_Paulo') AT TIME ZONE 'America/Sao_Paulo');
  IF v_n >= LIMITE THEN RAISE EXCEPTION 'Limite de % envios por dia pelo CRM atingido. Isso protege seu número de bloqueio.', LIMITE; END IF;
  INSERT INTO public.wa_fila (user_id, lead_id, telefone, texto) VALUES (auth.uid(), p_lead, v_tel, v_txt) RETURNING id INTO v_id;
  RETURN jsonb_build_object('ok', true, 'id', v_id, 'hoje', v_n + 1, 'limite', LIMITE);
END $$;
REVOKE ALL ON FUNCTION public.wa_enfileirar(uuid, text) FROM public, anon;
GRANT EXECUTE ON FUNCTION public.wa_enfileirar(uuid, text) TO authenticated;

-- usado pelo programa (autentica pelo token da pessoa, como o wa_webhook): pega a próxima mensagem
CREATE OR REPLACE FUNCTION public.wa_fila_pegar() RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE hdr json := nullif(current_setting('request.headers', true), '')::json; v_user uuid; r public.wa_fila;
BEGIN
  IF hdr IS NULL OR coalesce(hdr->>'x-my7-token', '') = '' THEN RAISE EXCEPTION 'nao autorizado'; END IF;
  SELECT user_id INTO v_user FROM public.wa_sessoes WHERE token = hdr->>'x-my7-token';
  IF v_user IS NULL THEN RAISE EXCEPTION 'nao autorizado'; END IF;
  -- mensagens paradas (programa desligado) não saem horas depois
  UPDATE public.wa_fila SET status = 'erro', erro = 'Não enviada: o programa estava desligado. Envie de novo.'
    WHERE user_id = v_user AND ((status = 'pendente' AND criado_em < now() - interval '15 minutes') OR (status = 'enviando' AND criado_em < now() - interval '5 minutes'));
  SELECT * INTO r FROM public.wa_fila WHERE user_id = v_user AND status = 'pendente' ORDER BY criado_em LIMIT 1 FOR UPDATE SKIP LOCKED;
  IF r.id IS NULL THEN RETURN NULL; END IF;
  UPDATE public.wa_fila SET status = 'enviando' WHERE id = r.id;
  RETURN jsonb_build_object('id', r.id, 'telefone', r.telefone, 'texto', r.texto);
END $$;
REVOKE ALL ON FUNCTION public.wa_fila_pegar() FROM public;
GRANT EXECUTE ON FUNCTION public.wa_fila_pegar() TO anon, authenticated;

CREATE OR REPLACE FUNCTION public.wa_fila_resultado(p_id uuid, p_ok boolean, p_erro text DEFAULT NULL) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE hdr json := nullif(current_setting('request.headers', true), '')::json; v_user uuid;
BEGIN
  IF hdr IS NULL OR coalesce(hdr->>'x-my7-token', '') = '' THEN RAISE EXCEPTION 'nao autorizado'; END IF;
  SELECT user_id INTO v_user FROM public.wa_sessoes WHERE token = hdr->>'x-my7-token';
  IF v_user IS NULL THEN RAISE EXCEPTION 'nao autorizado'; END IF;
  UPDATE public.wa_fila SET status = CASE WHEN p_ok THEN 'enviada' ELSE 'erro' END, erro = CASE WHEN p_ok THEN NULL ELSE left(coalesce(p_erro, 'Falha ao enviar'), 300) END,
    enviado_em = CASE WHEN p_ok THEN now() END WHERE id = p_id AND user_id = v_user;
  RETURN jsonb_build_object('ok', true);
END $$;
REVOKE ALL ON FUNCTION public.wa_fila_resultado(uuid, boolean, text) FROM public;
GRANT EXECUTE ON FUNCTION public.wa_fila_resultado(uuid, boolean, text) TO anon, authenticated;
