-- 10/12 (casos reais do dia):
-- 1) Helia: tinha selagem 14h30 com a Elaine e pediu "posso ir às 14h?". A consulta de horários
--    contou o agendamento DA PRÓPRIA CLIENTE como ocupado e a IA respondeu "14h não está livre".
--    Agora, quando a consulta sabe a conversa (belasis_horarios_disponiveis_conversa, usada pela IA)
--    ou quando a IA remarca, o horário da própria cliente (Belasis e pré-agendamentos dela) não bloqueia.
-- 2) Lore: a IA disse "não tem vaga pro teste de mecha" (só a Karol faz e a agenda dela estava cheia;
--    a equipe passou para o Adley). Fluxo combinado com o salão: o teste é pré-agendado na agenda da
--    Karol no dia/horário que a cliente pedir, mesmo com a agenda cheia (sobreposição), e a Emilly é
--    avisada para definir quem faz. Usa a regra já existente "encaixe com agenda cheia" e um aviso próprio
--    (categoria teste_mecha, Emilly + monitoramento) na tabela "Quem recebe cada aviso".
-- 3) Lore: "sábado sem vaga pras luzes" (só a Karol faz; a equipe encaixou). Serviço que só uma
--    profissional faz e sem horário livre no dia: a consulta devolve a orientação de NÃO dizer que não tem
--    vaga e transferir (agenda) para a equipe ver encaixe.

-- conversa cujo horário próprio não deve bloquear (vale só dentro da chamada atual)
create or replace function public.conversa_ignorada()
returns uuid
language sql
stable
set search_path to ''
as $function$
  select nullif(current_setting('cbk.ignorar_conversa', true), '')::uuid;
$function$;

create or replace function public.agendamento_da_conversa_ignorada(p_cliente_id integer)
returns boolean
language sql
stable
set search_path to ''
as $function$
  select public.conversa_ignorada() is not null
     and p_cliente_id in (select public.belasis_clientes_da_conversa(public.conversa_ignorada()));
$function$;

-- 1a) profissional livre: ignora o horário da própria cliente
do $$
declare
  d text := pg_get_functiondef('public.belasis_profissional_livre(integer,date,time,integer)'::regprocedure);
  a1 constant text := $a$where a.data = p_data and a.status not in ('disconfirm', 'removido')
                      and (it->>'profissional_id')::int = p_pid
                      and (it->>'inicio')::time < pedido.fim and (it->>'fim')::time > pedido.ini)$a$;
  b1 constant text := $a$where a.data = p_data and a.status not in ('disconfirm', 'removido')
                      and (it->>'profissional_id')::int = p_pid
                      and (it->>'inicio')::time < pedido.fim and (it->>'fim')::time > pedido.ini
                      and not public.agendamento_da_conversa_ignorada(a.cliente_id))$a$;
  a2 constant text := $a$and pa.id <> all (public.pre_ignorados())$a$;
  b2 constant text := $a$and pa.id <> all (public.pre_ignorados())
                      and pa.conversa_id is distinct from public.conversa_ignorada()$a$;
  a3 constant text := $a$where g.ini < pedido.fim and g.ini + passo.p > pedido.ini and g.lbl <> 'available')$a$;
  b3 constant text := $a$where g.ini < pedido.fim and g.ini + passo.p > pedido.ini and g.lbl <> 'available'
                            and not exists (select 1 from public.belasis_agendamentos a2, jsonb_array_elements(a2.itens) it2
                                             where a2.data = p_data and a2.status not in ('disconfirm', 'removido')
                                               and (it2->>'profissional_id')::int = p_pid
                                               and public.agendamento_da_conversa_ignorada(a2.cliente_id)
                                               and (it2->>'inicio')::time <= g.ini and (it2->>'fim')::time >= g.ini + passo.p))$a$;
begin
  if position('agendamento_da_conversa_ignorada' in d) > 0 then return; end if;
  if position(a1 in d) = 0 or position(a2 in d) = 0 or position(a3 in d) = 0 then
    raise exception 'trecho de belasis_profissional_livre não encontrado';
  end if;
  execute replace(replace(replace(d, a1, b1), a2, b2), a3, b3);
end $$;

-- 1b) consulta de horários que sabe a conversa (a IA usa esta)
create or replace function public.belasis_horarios_disponiveis_conversa(p_servico text, p_data date, p_profissional text default null,
                                                                       p_limite integer default 30, p_hora time default null, p_conversa_id uuid default null)
returns jsonb
language plpgsql
set search_path to ''
as $function$
declare
  r      jsonb;
  v_serv integer;
  v_regra public.belasis_servico_regras;
begin
  if p_conversa_id is not null then perform set_config('cbk.ignorar_conversa', p_conversa_id::text, true); end if;
  r := public.belasis_horarios_disponiveis(p_servico, p_data, p_profissional, p_limite, p_hora);
  -- 3) serviço de uma profissional só, sem horário livre: não dizer "não tem vaga"
  if coalesce((r->>'ok')::boolean, false) and jsonb_array_length(coalesce(r->'horarios_livres', '[]')) = 0
     and not coalesce((r->'horario_pedido'->>'livre')::boolean, false) then
    v_serv := public.belasis_resolver_servico(p_servico);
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

-- 1c) remarcação pela IA também não esbarra no horário da própria cliente
do $$
declare
  d text := pg_get_functiondef('public.agendar_whatsapp(uuid,text,date,time,text,text,text,boolean,text,date,boolean,boolean)'::regprocedure);
  a constant text := 'begin' || chr(10);
  b constant text := 'begin' || chr(10) || $a$  if p_remarcar then perform set_config('cbk.ignorar_conversa', p_conversa_id::text, true); end if;  -- horário próprio não bloqueia a remarcação
$a$;
begin
  if position('cbk.ignorar_conversa' in d) > 0 then return; end if;
  if position(a in d) = 0 then raise exception 'begin de agendar_whatsapp não encontrado'; end if;
  execute overlay(d placing b from position(a in d) for length(a));
end $$;

-- 2a) teste de mecha: pré-agenda na agenda da Karol mesmo cheia (regra de encaixe já existente)
update public.belasis_servico_regras r set encaixe_agenda_cheia = true
  from public.belasis_servicos s
 where s.id = r.servico_id and s.descricao ilike 'teste de mecha%';

-- 2b) aviso próprio do teste de mecha
create or replace function public.categoria_aviso(p_tipo text, p_motivo text, p_resumo text)
returns text
language sql
immutable
set search_path to ''
as $function$
  select case
    when p_tipo = 'erro_sistema' then 'erro_sistema'
    when p_tipo in ('pre_agendamento', 'pre_agendamento_lancado', 'pre_agendamento_falhou')
         and coalesce(p_resumo, '') ilike '%teste de mecha%' then 'teste_mecha'
    when p_tipo in ('pre_agendamento', 'pre_agendamento_lancado', 'pre_agendamento_falhou') then 'pre_agendamento'
    when p_tipo = 'cancelamento_cliente' then 'cancelamento'
    when p_tipo = 'retorno_lembrete' then 'lembrete'
    when p_tipo = 'problema_atendimento' and coalesce(p_resumo, '') like 'CLIENTE ESPERANDO%' then 'cliente_esperando'
    when p_tipo in ('transferencia', 'duvida_agente') then case
      when p_motivo = 'agenda' then 'transf_agenda'
      when p_motivo = 'orcamento_visual' then 'transf_foto'
      when p_motivo = 'fora_escopo' then 'transf_pagamento'
      when p_motivo in ('pedido_cliente', 'opt_out') then 'transf_pediu_equipe'
      when p_motivo = 'reclamacao' then 'transf_reclamacao'
      else 'transf_duvida' end
    else 'outros' end;
$function$;

create or replace function public.avisos_categorias()
returns jsonb
language sql
immutable
set search_path to ''
as $function$
  select '[
    {"id":"transf_foto","nome":"Foto ou vídeo da cliente","desc":"Transferência: a cliente mandou foto ou vídeo (orçamento)"},
    {"id":"transf_pagamento","nome":"Pagamento, documento ou negociação","desc":"Transferência: pix, comprovante, documento, desconto ou fora do escopo"},
    {"id":"transf_pediu_equipe","nome":"Cliente pediu a equipe","desc":"Transferência: pediu para falar com uma pessoa ou não quer IA"},
    {"id":"transf_reclamacao","nome":"Reclamação","desc":"Transferência: reclamação ou insatisfação"},
    {"id":"transf_duvida","nome":"Dúvida da IA ou indicação","desc":"Transferência: a IA não soube responder ou a cliente pediu indicação"},
    {"id":"transf_agenda","nome":"Problema de agenda ou encaixe","desc":"Transferência: encaixe, agenda cheia, comanda com vários serviços, mudar algo que a equipe marcou"},
    {"id":"teste_mecha","nome":"Teste de mecha","desc":"A IA pré-agendou um teste de mecha na agenda da Karol: definir quem faz"},
    {"id":"pre_agendamento","nome":"Pré-agendamento da IA","desc":"A IA pré-agendou (ou não conseguiu lançar no Belasis)"},
    {"id":"cancelamento","nome":"Cancelamento pela cliente","desc":"A cliente desmarcou pelo WhatsApp"},
    {"id":"lembrete","nome":"Resposta ao lembrete","desc":"A cliente quer remarcar, não vai ou vai atrasar (confirmação não avisa)"},
    {"id":"cliente_esperando","nome":"Cliente esperando há 10 min","desc":"A equipe está atendendo e a cliente ficou sem resposta"},
    {"id":"outros","nome":"Outros avisos do atendimento","desc":"Demais alertas do atendimento"},
    {"id":"erro_sistema","nome":"Erro do sistema","desc":"Falha técnica na automação"}
  ]'::jsonb;
$function$;

-- Emilly (gerência/geral) + monitoramento recebem o teste de mecha
update public.config_bot
   set valor = jsonb_set(valor, '{categorias,teste_mecha}', (
         select coalesce(jsonb_agg(distinct t), '[]'::jsonb)
           from jsonb_array_elements_text(coalesce(public.cfg('roteamento_avisos') -> 'geral', '[]'::jsonb)
                                          || coalesce(public.cfg('monitoramento_numeros'), '[]'::jsonb)) t)),
       atualizado_em = now()
 where chave = 'avisos_destinatarios' and not (valor -> 'categorias') ? 'teste_mecha';

-- texto do aviso do teste de mecha
do $$
declare
  d text := pg_get_functiondef('public.encaminhar_para_responsavel(text,uuid,text,text,text,bigint)'::regprocedure);
  a constant text := $a$v_dest := coalesce(public.rotear_avisos_tabela(p_tipo, p_motivo, p_resumo),$a$;
  b constant text := $a$if public.categoria_aviso(p_tipo, p_motivo, p_resumo) = 'teste_mecha' then
    p_resumo := 'TESTE DE MECHA pré-agendado na agenda da Karol (pode estar sobreposto). Defina quem vai fazer e confirme com a cliente.'
                || E'\n' || coalesce(p_resumo, '');
  end if;

  v_dest := coalesce(public.rotear_avisos_tabela(p_tipo, p_motivo, p_resumo),$a$;
begin
  if position('TESTE DE MECHA pré-agendado' in d) > 0 then return; end if;
  if position(a in d) = 0 then raise exception 'trecho de encaminhar_para_responsavel não encontrado'; end if;
  execute replace(d, a, b);
end $$;

-- 4) correção: em agendar_whatsapp o apelido "r" da consulta da profissional reserva colidia com a
--    variável "r" (record) da função e quebrava o agendamento de serviço feito por uma só profissional
--    (teste de mecha, luzes, avaliação) quando a cliente não dizia a profissional.
do $$
declare
  d text := pg_get_functiondef('public.agendar_whatsapp(uuid,text,date,time,text,text,text,boolean,text,date,boolean,boolean)'::regprocedure);
  a constant text := $a$select r.profissional_reserva_id from public.belasis_servico_regras r
        where r.servico_id = v_serv and r.profissional_reserva_id is not null
          and public.belasis_livre_servico(v_serv, v_unica, p_data, p_hora, v_dur) is false
          and public.belasis_livre_servico(v_serv, r.profissional_reserva_id, p_data, p_hora, v_dur) is not false), v_unica);$a$;
  b constant text := $a$select sr.profissional_reserva_id from public.belasis_servico_regras sr
        where sr.servico_id = v_serv and sr.profissional_reserva_id is not null
          and public.belasis_livre_servico(v_serv, v_unica, p_data, p_hora, v_dur) is false
          and public.belasis_livre_servico(v_serv, sr.profissional_reserva_id, p_data, p_hora, v_dur) is not false), v_unica);$a$;
begin
  if position(b in d) > 0 then return; end if;
  if position(a in d) = 0 then raise exception 'trecho da profissional reserva não encontrado'; end if;
  execute replace(d, a, b);
end $$;
