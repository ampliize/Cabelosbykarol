-- Caso Raquel (10/12): manutenção pedida para 05/01 respondida como "ocupado" porque a grade
-- de horários livres daquele dia não estava carregada (só ia até 16 dias à frente), e a segunda
-- resposta foi barrada como repetida sem ninguém ser avisado.
-- 1) belasis_iniciar_sync('livres_longe'): grade do 17º ao 45º dia (sem domingo e segunda).
-- 2) cron belasis-livres-longe 02h20 e 14h20 (Maceió).
-- 3) consultar_horarios: dia sem grade carregada não é "ocupado": busca o dia na hora e orienta transferir.
-- 4) resposta barrada como repetida avisa a equipe (transferência por incerteza).
-- (Aplicada no banco em outra conversa; arquivo salvo aqui a partir do histórico de migrações.)

create or replace function public.belasis_iniciar_sync(p_tipo text default 'completa'::text)
returns jsonb language plpgsql set search_path to '' as $function$
declare
  hoje   date := (now() at time zone 'America/Maceio')::date;
  v_suf  text := p_tipo || to_char(clock_timestamp(), 'YYYYMMDDHH24MISS');
  v_ini  date;
  v_fim  date;
  e      record;
  n      integer;
  d      date;
begin
  if p_tipo not in ('completa', 'catalogo', 'agenda', 'agora', 'clientes', 'livres', 'livres_longe') then
    raise exception 'tipo inválido: %', p_tipo;
  end if;
  if coalesce(public.cfg('belasis_modo') #>> '{}', 'desligado') = 'desligado' then
    return jsonb_build_object('ok', false, 'motivo', 'belasis_desligado');
  end if;
  if exists (select 1 from public.belasis_rodadas
              where tipo = p_tipo and finalizada_em is null and iniciada_em > now() - interval '2 hours') then
    return jsonb_build_object('ok', false, 'motivo', 'ciclo_anterior_em_andamento');
  end if;

  if p_tipo = 'completa' then v_ini := hoje - 365; v_fim := hoje + 60;
  elsif p_tipo = 'agenda' then v_ini := hoje - 30; v_fim := hoje + 90;
  elsif p_tipo = 'agora' then v_ini := hoje - 1; v_fim := hoje + 2;
  end if;

  insert into public.belasis_rodadas (sufixo, tipo, janela_ini, janela_fim) values (v_suf, p_tipo, v_ini, v_fim);

  if p_tipo in ('completa', 'catalogo') then
    perform public.belasis_enfileirar('servicos:1#' || v_suf, '/inventory/services', '{"limit":100,"page":1}');
    perform public.belasis_enfileirar('profissionais:1#' || v_suf, '/employees', '{"limit":100,"page":1}');
  end if;
  if p_tipo in ('completa', 'clientes') then
    perform public.belasis_enfileirar('clientes:1#' || v_suf, '/clients', '{"limit":100,"page":1}');
  end if;
  if p_tipo in ('completa', 'agenda', 'agora') then
    perform public.belasis_enfileirar('agenda:1#' || v_suf, '/schedule_groups',
      jsonb_build_object('limit', 100, 'page', 1, 'start_date', v_ini, 'end_date', v_fim));
  end if;
  if p_tipo = 'livres' then
    for e in select id from public.belasis_profissionais_que_atendem() id loop
      for n in 0 .. 4 loop
        d := hoje + n;
        if extract(dow from d) not in (0, 1) then
          perform public.belasis_enfileirar('livres:' || e.id || ':' || d || '#' || v_suf,
                                            '/employees/' || e.id || '/free_times', jsonb_build_object('date', d));
        end if;
      end loop;
    end loop;
  end if;
  if p_tipo = 'livres_longe' then
    for e in select id from public.belasis_profissionais_que_atendem() id loop
      for n in 17 .. 45 loop
        d := hoje + n;
        if extract(dow from d) not in (0, 1) then
          perform public.belasis_enfileirar('livres:' || e.id || ':' || d || '#' || v_suf,
                                            '/employees/' || e.id || '/free_times', jsonb_build_object('date', d));
        end if;
      end loop;
    end loop;
  end if;
  return jsonb_build_object('ok', true, 'rodada', v_suf);
end;
$function$;

select cron.unschedule('belasis-livres-longe') where exists (select 1 from cron.job where jobname = 'belasis-livres-longe');
select cron.schedule('belasis-livres-longe', '20 5,17 * * *', $$select public.belasis_iniciar_sync('livres_longe'::text)$$);

create or replace function public.belasis_horarios_disponiveis_conversa(p_servico text, p_data date, p_profissional text default null::text,
  p_limite integer default 30, p_hora time without time zone default null::time without time zone, p_conversa_id uuid default null::uuid)
returns jsonb language plpgsql set search_path to '' as $function$
declare
  r       jsonb;
  v_serv  integer;
  v_regra public.belasis_servico_regras;
  v_pids  integer[];
  v_sem_agenda boolean := false;
  p       integer;
begin
  if p_conversa_id is not null then perform set_config('cbk.ignorar_conversa', p_conversa_id::text, true); end if;
  r := public.belasis_horarios_disponiveis(p_servico, p_data, p_profissional, p_limite, p_hora);
  v_serv := public.belasis_resolver_servico(p_servico);

  if coalesce((r->>'ok')::boolean, false) and v_serv is not null
     and p_data >= (now() at time zone 'America/Maceio')::date then
    select array_agg(distinct q.profissional_id) into v_pids from public.belasis_quem_faz(v_serv) q;
    v_sem_agenda := coalesce(array_length(v_pids, 1), 0) > 0
      and not exists (select 1 from public.belasis_horarios_livres h where h.data = p_data and h.profissional_id = any (v_pids));
  end if;

  if v_sem_agenda then
    foreach p in array v_pids loop
      perform public.belasis_enfileirar('livres:' || p || ':' || p_data || '#sobdemanda' || to_char(now(), 'YYYYMMDDHH24'),
                                        '/employees/' || p || '/free_times', jsonb_build_object('date', p_data));
    end loop;
    return r - 'horarios_livres' - 'mais_proximos' - 'observacao' - 'horario_pedido'
      || jsonb_build_object('agenda_carregada', false, 'horarios_livres', '[]'::jsonb,
           'observacao', 'A agenda desse dia ainda não foi carregada. Isso NÃO significa que está ocupado.',
           'orientacao',
           'A agenda desse dia ainda não foi carregada (a lista vazia NÃO quer dizer que está lotado). '
           || 'NÃO diga que está ocupado, que não tem vaga, nem sugira outro dia por causa disso. '
           || 'Se a cliente ainda não disse o horário, pergunte. Com dia e horário definidos, transfira (agenda) com o resumo '
           || '"Quer ' || coalesce(r->>'servico', p_servico) || ' em ' || coalesce(r->>'data', p_data::text)
           || coalesce(' às ' || public.hora_curta(p_hora), '') || ': agenda desse dia ainda não carregada no agente, confirmar vaga".');
  end if;

  if coalesce((r->>'ok')::boolean, false) and jsonb_array_length(coalesce(r->'horarios_livres', '[]')) = 0
     and not coalesce((r->'horario_pedido'->>'livre')::boolean, false) then
    select * into v_regra from public.belasis_servico_regras where servico_id = v_serv;
    if v_regra.quem = 'unica' and not coalesce(v_regra.encaixe_agenda_cheia, false) then
      r := r || jsonb_build_object('orientacao',
        'Só uma profissional faz este serviço e a agenda dela está cheia nesse dia. NÃO diga que não tem vaga. '
        || 'Pergunte o dia e horário que a cliente quer (se ainda não disse) e transfira (agenda) com o resumo '
        || '"Quer ' || coalesce(r->>'servico', p_servico) || ' em ' || coalesce(r->>'data', p_data::text)
        || coalesce(' às ' || (r->'horario_pedido'->>'hora'), '') || ': agenda cheia, ver encaixe ou outra profissional".');
    end if;
  end if;
  return r;
end;
$function$;

create or replace function public.execucao_repetida_avisar_equipe()
returns trigger language plpgsql security definer set search_path to '' as $function$
declare v_ult_cliente bigint; v_ult_resposta bigint;
begin
  if coalesce(btrim(new.saida), '') = '' or new.conversa_id is null then return null; end if;
  if not public.resposta_repetida(new.conversa_id, new.saida) then return null; end if;
  if not exists (select 1 from public.conversas c where c.id = new.conversa_id and c.status = 'bot' and not c.bot_desativado) then return null; end if;
  if exists (select 1 from public.mensagens m where m.conversa_id = new.conversa_id and m.direcao = 'in' and m.processada_em is null) then return null; end if;
  select max(id) into v_ult_cliente from public.mensagens where conversa_id = new.conversa_id and autor = 'cliente';
  select max(id) into v_ult_resposta from public.mensagens where conversa_id = new.conversa_id and autor in ('bot', 'humano');
  if v_ult_cliente is null or v_ult_cliente <= coalesce(v_ult_resposta, 0) then return null; end if;
  begin
    perform public.iniciar_handoff(new.conversa_id, 'incerteza',
      'O agente ficou sem saída e NÃO respondeu (ia repetir a última resposta). Cliente escreveu: "'
      || left(coalesce(new.entrada, ''), 200) || '". Resposta que seria repetida: "' || left(new.saida, 200) || '"');
  exception when others then
    raise warning 'execucao_repetida_avisar_equipe: %', sqlerrm;
  end;
  return null;
end;
$function$;
revoke execute on function public.execucao_repetida_avisar_equipe() from public, anon, authenticated;

drop trigger if exists execucoes_repetida_avisar on public.execucoes_agente;
create trigger execucoes_repetida_avisar after insert on public.execucoes_agente
  for each row execute function public.execucao_repetida_avisar_equipe();
