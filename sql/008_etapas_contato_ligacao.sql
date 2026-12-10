-- Novas etapas do funil: primeiro_contato, segundo_contato, ligacao_agendada (status é texto livre, sem trava)
ALTER TABLE public.leads ADD COLUMN IF NOT EXISTS status_antes_ligacao text;

-- Lista fria: 1º/2º contato também contam como "ainda sem contato efetivo". Ligação agendada fica de fora.
CREATE OR REPLACE FUNCTION public.mover_para_lista_fria()
RETURNS int LANGUAGE plpgsql SECURITY DEFINER SET search_path TO 'public' AS $$
DECLARE n int;
BEGIN
  PERFORM set_config('my7.rpc', '1', true);
  UPDATE public.leads l SET status = 'lista_fria'
  WHERE l.status IN ('novo','primeiro_contato','segundo_contato','em_contato')
    AND greatest(l.created_at, coalesce(l.reativado_em, l.created_at)) < now() - interval '5 days'
    AND NOT EXISTS (SELECT 1 FROM public.atividades a WHERE a.lead_id = l.id
                    AND (a.tipo = 'resposta_lead' OR (a.tipo = 'ligacao' AND a.resultado = 'atendeu')));
  GET DIAGNOSTICS n = ROW_COUNT;
  RETURN n;
END $$;

-- Leads que já tinham ligação agendada passam para a coluna "Ligação agendada"
UPDATE public.leads SET status_antes_ligacao = status, status = 'ligacao_agendada'
WHERE ligacao_em IS NOT NULL AND status IN ('novo','primeiro_contato','segundo_contato','em_contato','proposta');
