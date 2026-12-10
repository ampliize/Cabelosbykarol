-- CRM: "agente volta em X min" passa a seguir a regra dos 20 min (antes mostrava a pausa de 120 min).
-- ia_volta_em = 1ª mensagem da cliente sem resposta + minutos_sem_resposta_equipe;
-- null quando a IA não volta sozinha (transferida, sem agente) ou quando não há cliente esperando.

create or replace function public.ia_volta_em(p_conversa_id uuid)
returns timestamptz language sql stable set search_path = '' as $$
  select case
    when cv.status = 'bot' or cv.bot_desativado then null
    when exists (select 1 from public.handoffs h where h.conversa_id = cv.id and h.resolvido_em is null) then null
    when public.pendencia_dispensada(cv.id) then null
    else (select min(m.criado_em) from public.mensagens m
           where m.conversa_id = cv.id and m.autor = 'cliente'
             and m.id > coalesce((select max(r.id) from public.mensagens r
                                   where r.conversa_id = cv.id and r.autor in ('humano', 'bot')
                                     and not public.eh_resposta_padrao(r.raw)), 0))
         + make_interval(mins => coalesce((public.cfg('minutos_sem_resposta_equipe'))::int, 20))
  end
  from public.conversas cv where cv.id = p_conversa_id;
$$;

do $$
declare d text; f text;
begin
  foreach f in array array['public.painel_conversas(text, text)', 'public.painel_conversa(uuid)'] loop
    d := pg_get_functiondef(f::regprocedure);
    if position('ia_volta_em' in d) = 0 then
      if position('''pausado_ate'', c.pausado_ate,' in d) = 0 then raise exception '%: trecho não encontrado', f; end if;
      execute replace(d, '''pausado_ate'', c.pausado_ate,', '''pausado_ate'', c.pausado_ate, ''ia_volta_em'', public.ia_volta_em(c.id),');
    end if;
  end loop;

  -- Indicador "Equipe respondeu em até X min": rótulo e conta usam os mesmos 20 min
  d := pg_get_functiondef('public.dashboard_dados'::regproc);
  if position('minutos_sem_resposta_equipe' in d) = 0 then
    if position('''minutos_retorno'', coalesce((public.cfg(''devolver_ao_bot_apos_minutos''))::int, 3)' in d) = 0
       or position('coalesce((public.cfg(''minutos_espera_handoff''))::int, 3)' in d) = 0 then
      raise exception 'dashboard_dados: trecho não encontrado';
    end if;
    d := replace(d, '''minutos_retorno'', coalesce((public.cfg(''devolver_ao_bot_apos_minutos''))::int, 3)',
                    '''minutos_retorno'', coalesce((public.cfg(''minutos_sem_resposta_equipe''))::int, 20)');
    d := replace(d, 'coalesce((public.cfg(''minutos_espera_handoff''))::int, 3)',
                    'coalesce((public.cfg(''minutos_sem_resposta_equipe''))::int, 20)');
    execute d;
  end if;
end $$;
