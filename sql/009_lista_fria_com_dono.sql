CREATE OR REPLACE FUNCTION public.leads_before_update()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path TO 'public' AS $function$
BEGIN
  IF auth.uid() IS NOT NULL AND NOT public.has_role(auth.uid(), 'admin')
     AND coalesce(current_setting('my7.rpc', true), '') <> '1' THEN
    NEW.score := OLD.score;
    NEW.classe := OLD.classe;
    NEW.sdr_id := OLD.sdr_id; NEW.closer_id := OLD.closer_id;
    NEW.valor_fechado := OLD.valor_fechado; NEW.fechado_em := OLD.fechado_em;
    IF NEW.responsavel_id IS DISTINCT FROM OLD.responsavel_id
       AND NOT (OLD.responsavel_id IS NULL AND NEW.responsavel_id = auth.uid()) THEN
      NEW.responsavel_id := OLD.responsavel_id;
    END IF;
  END IF;
  IF NEW.responsavel_id IS DISTINCT FROM OLD.responsavel_id THEN
    NEW.assumido_em := CASE WHEN NEW.responsavel_id IS NULL THEN NULL ELSE now() END;
  END IF;
  -- Lead da Lista fria que ganha dono entra no Funil
  IF NEW.responsavel_id IS NOT NULL AND NEW.responsavel_id IS DISTINCT FROM OLD.responsavel_id
     AND OLD.status = 'lista_fria' AND NEW.status = 'lista_fria' THEN
    NEW.status := CASE WHEN EXISTS (SELECT 1 FROM public.atividades a WHERE a.lead_id = NEW.id AND a.tipo <> 'nota')
                       THEN 'primeiro_contato' ELSE 'novo' END;
  END IF;
  IF NEW.status IS DISTINCT FROM OLD.status THEN
    NEW.status_alterado_em := now();
    IF OLD.status = 'lista_fria' THEN NEW.reativado_em := now(); END IF;
  END IF;
  RETURN NEW;
END $function$;

CREATE OR REPLACE FUNCTION public.mover_para_lista_fria()
RETURNS int LANGUAGE plpgsql SECURITY DEFINER SET search_path TO 'public' AS $$
DECLARE n int;
BEGIN
  PERFORM set_config('my7.rpc', '1', true);
  UPDATE public.leads l SET status = 'lista_fria'
  WHERE l.status IN ('novo','primeiro_contato','segundo_contato','em_contato')
    AND l.responsavel_id IS NULL  -- lead com dono não volta sozinho
    AND greatest(l.created_at, coalesce(l.reativado_em, l.created_at)) < now() - interval '5 days'
    AND NOT EXISTS (SELECT 1 FROM public.atividades a WHERE a.lead_id = l.id
                    AND (a.tipo = 'resposta_lead' OR (a.tipo = 'ligacao' AND a.resultado = 'atendeu')));
  GET DIAGNOSTICS n = ROW_COUNT;
  RETURN n;
END $$;

-- Efeito de cada ação registrada no lead (antes só aparecia na tela e sumia ao recarregar)
CREATE OR REPLACE FUNCTION public.atividades_after_insert()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path TO 'public' AS $$
BEGIN
  PERFORM set_config('my7.rpc', '1', true);
  UPDATE public.leads l SET
    responsavel_id = coalesce(l.responsavel_id, NEW.user_id),
    primeiro_contato_em = CASE WHEN NEW.tipo <> 'nota' THEN coalesce(l.primeiro_contato_em, NEW.created_at) ELSE l.primeiro_contato_em END,
    status = CASE
      WHEN NEW.tipo = 'resposta_lead' AND NEW.resultado = 'sem_interesse' THEN 'perdido'
      WHEN NEW.tipo = 'reuniao_agendada' THEN 'reuniao'
      WHEN (NEW.resultado = 'atendeu' OR NEW.tipo = 'resposta_lead') AND l.status IN ('novo','lista_fria') THEN 'em_contato'
      WHEN NEW.resultado = 'numero_errado' AND l.status = 'lista_fria' THEN 'perdido'
      WHEN NEW.tipo <> 'nota' AND l.status = 'lista_fria' THEN 'primeiro_contato'
      ELSE l.status END
  WHERE l.id = NEW.lead_id;
  PERFORM set_config('my7.rpc', '', true);
  RETURN NEW;
END $$;
REVOKE ALL ON FUNCTION public.atividades_after_insert() FROM public, anon, authenticated;
DROP TRIGGER IF EXISTS atividades_after_insert_trg ON public.atividades;
CREATE TRIGGER atividades_after_insert_trg AFTER INSERT ON public.atividades FOR EACH ROW EXECUTE FUNCTION public.atividades_after_insert();


-- Cópia de segurança dos leads antes da mudança
CREATE TABLE public.bkp_leads_20261214 AS SELECT * FROM public.leads;
ALTER TABLE public.bkp_leads_20261214 ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.bkp_leads_20261214 FROM anon, authenticated;

-- Traz para o Funil os leads da Lista fria que já têm dono
UPDATE public.leads l SET status = CASE
    WHEN EXISTS (SELECT 1 FROM public.atividades a WHERE a.lead_id=l.id AND a.resultado='numero_errado')
     AND NOT EXISTS (SELECT 1 FROM public.atividades a WHERE a.lead_id=l.id AND (a.tipo='resposta_lead' OR a.resultado='atendeu')) THEN 'perdido'
    WHEN EXISTS (SELECT 1 FROM public.atividades a WHERE a.lead_id=l.id AND a.tipo<>'nota') THEN 'primeiro_contato'
    ELSE 'novo' END
WHERE l.status='lista_fria' AND l.responsavel_id IS NOT NULL;
