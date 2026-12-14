-- Leads do site oficial (my7assessoria.com.br): origem 'site'
ALTER TABLE public.leads ADD COLUMN IF NOT EXISTS email text;

CREATE OR REPLACE FUNCTION public.save_lead_site(
  p_id uuid, p_nome text, p_whatsapp text, p_email text DEFAULT NULL, p_empresa text DEFAULT NULL,
  p_funcao text DEFAULT NULL, p_faturamento text DEFAULT NULL,
  p_utm_source text DEFAULT NULL, p_utm_medium text DEFAULT NULL, p_utm_campaign text DEFAULT NULL,
  p_utm_content text DEFAULT NULL, p_utm_term text DEFAULT NULL, p_completo boolean DEFAULT false)
RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path TO 'public' AS $$
DECLARE
  clean CONSTANT text := '[<>{}`\\]';
  v_nome text := left(trim(regexp_replace(coalesce(p_nome,''), clean, '', 'g')), 120);
  v_wa text := regexp_replace(coalesce(p_whatsapp,''), '\D', '', 'g');
  v_email text := nullif(left(trim(regexp_replace(coalesce(p_email,''), clean, '', 'g')), 254), '');
  v_emp text := nullif(left(trim(regexp_replace(coalesce(p_empresa,''), clean, '', 'g')), 150), '');
  v_cargo text := nullif(left(trim(regexp_replace(coalesce(p_funcao,''), clean, '', 'g')), 120), '');
  v_fat text := nullif(left(trim(regexp_replace(coalesce(p_faturamento,''), clean, '', 'g')), 120), '');
  v_score int; u text[] := ARRAY[p_utm_source,p_utm_medium,p_utm_campaign,p_utm_content,p_utm_term];
BEGIN
  IF p_id IS NULL THEN RAISE EXCEPTION 'id obrigatório'; END IF;
  IF char_length(v_nome) < 2 THEN RAISE EXCEPTION 'Nome inválido'; END IF;
  IF v_wa !~ '^55[0-9]{10,11}$' THEN RAISE EXCEPTION 'WhatsApp inválido'; END IF;
  FOR i IN 1..5 LOOP u[i] := nullif(left(regexp_replace(coalesce(u[i],''), clean, '', 'g'), 120), ''); END LOOP;
  -- faixas do formulário do site
  v_score := 35 + CASE
    WHEN v_fat IS NULL THEN 0
    WHEN v_fat ~* '^(acima|100|150)' THEN 45
    WHEN v_fat ~* '^60' THEN 40
    WHEN v_fat ~* '^40' THEN 35
    WHEN v_fat ~* '^20' THEN 25
    ELSE 10 END;
  IF EXISTS (SELECT 1 FROM public.leads WHERE id = p_id) THEN
    UPDATE public.leads SET nome=v_nome, whatsapp=v_wa, email=v_email, empresa=v_emp, cargo=v_cargo,
      faturamento=v_fat, score=v_score, classe=public.calc_lead_classe(v_score),
      completo=coalesce(p_completo,false), ultima_etapa=CASE WHEN coalesce(p_completo,false) THEN 4 ELSE 3 END
    WHERE id=p_id AND origem='site' AND completo=false AND created_at > now() - interval '6 hours';
  ELSE
    IF (SELECT count(*) FROM public.leads WHERE whatsapp=v_wa AND created_at > now() - interval '24 hours') >= 3
       OR (SELECT count(*) FROM public.leads WHERE created_at > now() - interval '1 hour') >= 120 THEN
      RAISE EXCEPTION 'Muitos envios. Tente mais tarde.';
    END IF;
    INSERT INTO public.leads (id,nome,whatsapp,email,empresa,cargo,segmento,faturamento,score,classe,origem,
      utm_source,utm_medium,utm_campaign,utm_content,utm_term,completo,ultima_etapa)
    VALUES (p_id,v_nome,v_wa,v_email,v_emp,v_cargo,'Automotivo',v_fat,v_score,public.calc_lead_classe(v_score),'site',
      u[1],u[2],u[3],u[4],u[5],coalesce(p_completo,false),CASE WHEN coalesce(p_completo,false) THEN 4 ELSE 3 END);
  END IF;
END $$;
REVOKE ALL ON FUNCTION public.save_lead_site(uuid,text,text,text,text,text,text,text,text,text,text,text,boolean) FROM public;
GRANT EXECUTE ON FUNCTION public.save_lead_site(uuid,text,text,text,text,text,text,text,text,text,text,text,boolean) TO anon, authenticated;
