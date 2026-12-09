-- MY7 CRM — 001 · schema base (reconstruído em 09/12/2026 a partir do código do CRM)
-- O banco original (Lovable Cloud) foi pausado; este arquivo recria o que o CRM espera.
-- Ordem: 001 -> 002 -> 003 -> 004 (com ADMIN dinâmico) -> 005.

CREATE EXTENSION IF NOT EXISTS pg_net;
CREATE EXTENSION IF NOT EXISTS pg_cron;
CREATE EXTENSION IF NOT EXISTS supabase_vault;

-- ============ PERFIS E PAPÉIS ============
CREATE TABLE IF NOT EXISTS public.profiles (
  id uuid PRIMARY KEY REFERENCES auth.users(id) ON DELETE CASCADE,
  nome text NOT NULL DEFAULT '',
  email text,
  avatar jsonb,
  ativo boolean NOT NULL DEFAULT false,
  created_at timestamptz NOT NULL DEFAULT now()
);
ALTER TABLE public.profiles ENABLE ROW LEVEL SECURITY;

CREATE TABLE IF NOT EXISTS public.user_roles (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  user_id uuid NOT NULL REFERENCES auth.users(id) ON DELETE CASCADE,
  role text NOT NULL,
  created_at timestamptz NOT NULL DEFAULT now(),
  UNIQUE (user_id, role)
);
ALTER TABLE public.user_roles ENABLE ROW LEVEL SECURITY;

CREATE OR REPLACE FUNCTION public.has_role(uid uuid, r text)
RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER SET search_path TO 'public' AS $$
  SELECT EXISTS (SELECT 1 FROM public.user_roles WHERE user_id = uid AND role = r)
$$;

-- cria o perfil quando alguém se cadastra (nasce inativo, sem papel: o admin libera)
CREATE OR REPLACE FUNCTION public.handle_new_user()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path TO 'public' AS $$
BEGIN
  INSERT INTO public.profiles (id, nome, email)
  VALUES (NEW.id, left(coalesce(nullif(NEW.raw_user_meta_data->>'nome', ''), split_part(NEW.email, '@', 1)), 120), NEW.email)
  ON CONFLICT (id) DO NOTHING;
  RETURN NEW;
END $$;
DROP TRIGGER IF EXISTS on_auth_user_created ON auth.users;
CREATE TRIGGER on_auth_user_created AFTER INSERT ON auth.users FOR EACH ROW EXECUTE FUNCTION public.handle_new_user();

DROP POLICY IF EXISTS "Todos veem perfis" ON public.profiles;
CREATE POLICY "Todos veem perfis" ON public.profiles FOR SELECT TO authenticated USING (true);
DROP POLICY IF EXISTS "Edita o proprio perfil" ON public.profiles;
CREATE POLICY "Edita o proprio perfil" ON public.profiles FOR UPDATE TO authenticated USING (id = auth.uid()) WITH CHECK (id = auth.uid());
-- o usuário só altera nome e avatar (nunca "ativo")
REVOKE UPDATE ON public.profiles FROM authenticated;
GRANT UPDATE (nome, avatar) ON public.profiles TO authenticated;

DROP POLICY IF EXISTS "Le o proprio papel" ON public.user_roles;
CREATE POLICY "Le o proprio papel" ON public.user_roles FOR SELECT TO authenticated USING (user_id = auth.uid() OR public.has_role(auth.uid(), 'admin'));
REVOKE INSERT, UPDATE, DELETE ON public.user_roles FROM authenticated;

-- ============ LEADS ============
CREATE TABLE IF NOT EXISTS public.leads (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  created_at timestamptz NOT NULL DEFAULT now(),
  nome text NOT NULL,
  whatsapp text NOT NULL,
  cargo text, segmento text, faturamento text, instagram text,
  score int NOT NULL DEFAULT 0,
  classe text NOT NULL DEFAULT 'D' CHECK (classe IN ('A','B','C','D')),
  status text NOT NULL DEFAULT 'novo',
  completo boolean NOT NULL DEFAULT false,
  ultima_etapa int NOT NULL DEFAULT 1,
  origem text NOT NULL DEFAULT 'hero',
  utm_source text, utm_medium text, utm_campaign text, utm_content text, utm_term text,
  responsavel_id uuid REFERENCES public.profiles(id) ON DELETE SET NULL,
  assumido_em timestamptz,
  primeiro_contato_em timestamptz,
  status_alterado_em timestamptz NOT NULL DEFAULT now(),
  reativado_em timestamptz,
  notas text,
  mensagem_sugerida text,
  mensagem_gerada_em timestamptz
);
ALTER TABLE public.leads ENABLE ROW LEVEL SECURITY;
CREATE INDEX IF NOT EXISTS leads_status_idx ON public.leads (status);
CREATE INDEX IF NOT EXISTS leads_resp_idx ON public.leads (responsavel_id);
CREATE INDEX IF NOT EXISTS leads_whatsapp_idx ON public.leads (whatsapp);

-- ============ ATIVIDADES ============
CREATE TABLE IF NOT EXISTS public.atividades (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  lead_id uuid NOT NULL REFERENCES public.leads(id) ON DELETE CASCADE,
  user_id uuid NOT NULL DEFAULT auth.uid(),
  tipo text NOT NULL,
  resultado text,
  descricao text CHECK (descricao IS NULL OR char_length(descricao) <= 2000),
  dia_cadencia int NOT NULL DEFAULT 1,
  created_at timestamptz NOT NULL DEFAULT now()
);
ALTER TABLE public.atividades ENABLE ROW LEVEL SECURITY;
CREATE INDEX IF NOT EXISTS atividades_lead_idx ON public.atividades (lead_id, created_at DESC);

-- ============ ALERTAS ============
CREATE TABLE IF NOT EXISTS public.alertas (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  tipo text NOT NULL DEFAULT 'whatsapp',
  quantidade int NOT NULL DEFAULT 1,
  campanha_nome text,
  status text NOT NULL DEFAULT 'aberto' CHECK (status IN ('aberto','atendido','dispensado')),
  lead_id uuid REFERENCES public.leads(id) ON DELETE SET NULL,
  criado_em timestamptz NOT NULL DEFAULT now()
);
ALTER TABLE public.alertas ENABLE ROW LEVEL SECURITY;

-- ============ PONTUAÇÃO ============
CREATE OR REPLACE FUNCTION public.calc_lead_score(p_nome text, p_wa text, p_cargo text, p_seg text, p_fat text, p_ig text)
RETURNS int LANGUAGE plpgsql IMMUTABLE AS $$
DECLARE s int := 10;
BEGIN
  IF p_ig IS NOT NULL THEN s := s + 10; END IF;
  IF p_cargo IS NOT NULL THEN s := s + 10; END IF;
  IF p_seg IS NOT NULL THEN s := s + 15; END IF;
  IF p_fat IS NOT NULL THEN
    s := s + CASE
      WHEN p_fat ~* '(100|200|300|500|mil[hõ]|milh)' THEN 45
      WHEN p_fat ~* '(50|30|20)' THEN 30
      WHEN p_fat ~* '(10|15)' THEN 20
      ELSE 10 END;
  END IF;
  RETURN least(100, s);
END $$;

CREATE OR REPLACE FUNCTION public.calc_lead_classe(p_score int)
RETURNS text LANGUAGE sql IMMUTABLE AS $$
  SELECT CASE WHEN p_score >= 75 THEN 'A' WHEN p_score >= 50 THEN 'B' WHEN p_score >= 30 THEN 'C' ELSE 'D' END
$$;

-- ============ LISTA FRIA (cadência de 5 dias sem contato) ============
CREATE OR REPLACE FUNCTION public.mover_para_lista_fria()
RETURNS int LANGUAGE plpgsql SECURITY DEFINER SET search_path TO 'public' AS $$
DECLARE n int;
BEGIN
  PERFORM set_config('my7.rpc', '1', true);
  UPDATE public.leads l SET status = 'lista_fria'
  WHERE l.status IN ('novo','em_contato')
    AND greatest(l.created_at, coalesce(l.reativado_em, l.created_at)) < now() - interval '5 days'
    AND NOT EXISTS (SELECT 1 FROM public.atividades a WHERE a.lead_id = l.id
                    AND (a.tipo = 'resposta_lead' OR (a.tipo = 'ligacao' AND a.resultado = 'atendeu')));
  GET DIAGNOSTICS n = ROW_COUNT;
  RETURN n;
END $$;

-- ============ AÇÕES DO CRM ============
CREATE OR REPLACE FUNCTION public.criar_lead_manual(
  p_nome text, p_whatsapp text, p_cargo text DEFAULT NULL, p_segmento text DEFAULT NULL, p_faturamento text DEFAULT NULL,
  p_instagram text DEFAULT NULL, p_origem text DEFAULT 'manual', p_campanha text DEFAULT NULL, p_alerta uuid DEFAULT NULL, p_obs text DEFAULT NULL)
RETURNS uuid LANGUAGE plpgsql SECURITY DEFINER SET search_path TO 'public' AS $$
DECLARE
  uid uuid := auth.uid();
  v_wa text := regexp_replace(coalesce(p_whatsapp, ''), '\D', '', 'g');
  v_nome text := left(trim(coalesce(p_nome, '')), 120);
  v_ig text := nullif(left(regexp_replace(trim(coalesce(p_instagram, '')), '^@', ''), 60), '');
  v_id uuid := gen_random_uuid();
  v_score int; v_origem text;
BEGIN
  IF uid IS NULL OR NOT public.is_team_member(uid) THEN RAISE EXCEPTION 'Sem permissão'; END IF;
  IF char_length(v_nome) < 2 THEN RAISE EXCEPTION 'Nome inválido'; END IF;
  IF length(v_wa) IN (10, 11) THEN v_wa := '55' || v_wa; END IF;
  v_wa := public.wa_norm(v_wa);
  IF v_wa IS NULL OR v_wa !~ '^55[0-9]{10,11}$' THEN RAISE EXCEPTION 'WhatsApp inválido'; END IF;
  v_origem := CASE WHEN p_origem IN ('manual','whatsapp','prospeccao','indicacao','instagram','anuncio') THEN p_origem ELSE 'manual' END;
  v_score := public.calc_lead_score(v_nome, v_wa, nullif(trim(p_cargo), ''), nullif(trim(p_segmento), ''), nullif(trim(p_faturamento), ''), v_ig);
  PERFORM set_config('my7.rpc', '1', true);
  INSERT INTO public.leads (id, nome, whatsapp, cargo, segmento, faturamento, instagram, score, classe, origem, utm_campaign, notas, completo, ultima_etapa, responsavel_id, assumido_em)
  VALUES (v_id, v_nome, v_wa, nullif(trim(p_cargo), ''), nullif(trim(p_segmento), ''), nullif(trim(p_faturamento), ''), v_ig, v_score,
          public.calc_lead_classe(v_score), v_origem, left(p_campanha, 120), left(nullif(trim(p_obs), ''), 2000), true, 6, uid, now());
  IF p_alerta IS NOT NULL THEN
    UPDATE public.alertas SET status = 'atendido', lead_id = v_id WHERE id = p_alerta AND status = 'aberto';
  END IF;
  RETURN v_id;
END $$;

CREATE OR REPLACE FUNCTION public.definir_ativo(p_user uuid, p_ativo boolean)
RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path TO 'public' AS $$
BEGIN
  IF NOT public.has_role(auth.uid(), 'admin') THEN RAISE EXCEPTION 'Apenas administradores'; END IF;
  IF p_user = auth.uid() THEN RAISE EXCEPTION 'Você não pode desativar a si mesmo'; END IF;
  UPDATE public.profiles SET ativo = coalesce(p_ativo, false) WHERE id = p_user;
END $$;

CREATE OR REPLACE FUNCTION public.fechar_alerta(p_alerta uuid, p_status text)
RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path TO 'public' AS $$
BEGIN
  IF auth.uid() IS NULL OR NOT public.is_team_member(auth.uid()) THEN RAISE EXCEPTION 'Sem permissão'; END IF;
  IF p_status NOT IN ('atendido','dispensado') THEN RAISE EXCEPTION 'Status inválido'; END IF;
  UPDATE public.alertas SET status = p_status WHERE id = p_alerta;
END $$;

-- (a integração com a "Carteira Alpha" não foi recriada: função vazia só para o 003 compilar)
CREATE OR REPLACE FUNCTION public.enviar_contrato_carteira()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path TO 'public' AS $$
BEGIN RETURN NEW; END $$;

-- (políticas de atividades/alertas e o gatilho de leads ficam na 005, que roda depois da 002)
-- ============ TEMPO REAL ============
DO $$ BEGIN ALTER PUBLICATION supabase_realtime ADD TABLE public.leads; EXCEPTION WHEN duplicate_object THEN NULL; END $$;
DO $$ BEGIN ALTER PUBLICATION supabase_realtime ADD TABLE public.atividades; EXCEPTION WHEN duplicate_object THEN NULL; END $$;
DO $$ BEGIN ALTER PUBLICATION supabase_realtime ADD TABLE public.alertas; EXCEPTION WHEN duplicate_object THEN NULL; END $$;
