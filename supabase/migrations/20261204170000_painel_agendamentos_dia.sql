-- 04/12 (pedido do salão): painel com os agendamentos feitos em cada dia, separando o que a equipe
-- lançou e o que a IA pré-agendou, com a lista de clientes e serviços. Sem nenhum valor (R$).
-- O Belasis não informa quando nem por quem o agendamento foi criado. Então:
-- * belasis_agendamentos.visto_em = quando a sincronização viu o agendamento pela primeira vez
--   (a leitura roda a cada poucos minutos; é a hora aproximada em que foi lançado);
-- * IA = pré-agendamentos da tabela pre_agendamentos (criados pela IA, lançados ou não no Belasis);
-- * equipe = agendamentos novos no Belasis que não vieram de um pré-agendamento da IA.
-- Para hoje (04/12), antes desta mudança, a estimativa usa o número do agendamento: os maiores que o
-- último agendamento de 03/12 contam como lançados hoje.

alter table public.belasis_agendamentos add column if not exists visto_em timestamptz;
alter table public.belasis_agendamentos alter column visto_em set default now();
create index if not exists belasis_agendamentos_visto_idx on public.belasis_agendamentos (visto_em);

update public.belasis_agendamentos
   set visto_em = timestamptz '2026-12-04 10:00:00+00'
 where visto_em is null
   and id > (select max(a.id) from public.belasis_agendamentos a where a.data <= date '2026-12-03');

create or replace function public.painel_agendamentos_dia(p_dia date default null)
returns jsonb
language plpgsql
stable security definer
set search_path to ''
as $function$
declare
  v_dia date := coalesce(p_dia, (now() at time zone 'America/Maceio')::date);
  v_ini timestamptz := v_dia::timestamp at time zone 'America/Maceio';
  v_fim timestamptz := (v_dia + 1)::timestamp at time zone 'America/Maceio';
  v_lista jsonb;
begin
  if not public.painel_autorizado() then raise exception 'acesso_negado' using errcode = '42501'; end if;

  with equipe as (
    select a.id, a.data, a.status, a.visto_em, a.cliente_id, a.itens
      from public.belasis_agendamentos a
     where a.visto_em >= v_ini and a.visto_em < v_fim
       and not exists (select 1 from public.pre_agendamentos p where p.belasis_agendamento_id = a.id)
  ), eq as (
    select jsonb_build_object(
             'origem', 'equipe',
             'cliente', coalesce(nullif(c.primeiro_nome, ''), 'Cliente'),
             'telefone', c.telefones[1],
             'servicos', (select string_agg(coalesce(s.descricao, 'Serviço'), ' + ' order by i->>'inicio')
                            from jsonb_array_elements(e.itens) i left join public.belasis_servicos s on s.id = (i->>'servico_id')::int),
             'profissionais', (select string_agg(distinct public.belasis_nome_curto(p.apelido, p.apelido_belasis, p.nome), ', ')
                                 from jsonb_array_elements(e.itens) i join public.belasis_profissionais p on p.id = (i->>'profissional_id')::int),
             'data', e.data,
             'hora', (select min(i->>'inicio') from jsonb_array_elements(e.itens) i),
             'situacao', case e.status when 'confirmed' then 'Confirmado' when 'unconfirmed' then 'Não confirmado'
                                       when 'waiting' then 'Cliente chegou' when 'disconfirm' then 'Cancelado ou faltou'
                                       when 'removido' then 'Removido' else e.status end,
             'lancado_em', e.visto_em) j
      from equipe e left join public.belasis_clientes c on c.id = e.cliente_id
  ), ia_g as (
    select p.conversa_id, max(p.belasis_agendamento_id) bel_id, string_agg(p.servico, ' + ' order by p.hora_inicio) servicos,
           string_agg(distinct p.profissional, ', ') profissionais, min(p.data) data, to_char(min(p.hora_inicio), 'HH24:MI') hora,
           bool_and(p.estado = 'cancelado') cancelado, bool_or(p.escrita_estado = 'falhou') falhou, min(p.criado_em) criado
      from public.pre_agendamentos p
     where p.criado_em >= v_ini and p.criado_em < v_fim
     group by p.conversa_id, coalesce(p.belasis_agendamento_id::text, p.comanda_id::text, p.id::text)
  ), ia as (
    select jsonb_build_object(
             'origem', 'ia',
             'cliente', coalesce(nullif(cv.nome, ''), cv.push_name, 'Cliente'),
             'telefone', cv.telefone,
             'servicos', g.servicos, 'profissionais', g.profissionais, 'data', g.data, 'hora', g.hora,
             'situacao', case when g.cancelado then 'Cancelado'
                              when g.bel_id is not null then coalesce(case a.status when 'confirmed' then 'Confirmado pela equipe'
                                      when 'unconfirmed' then 'No Belasis, aguardando confirmação' when 'disconfirm' then 'Cancelado ou faltou'
                                      when 'removido' then 'Removido' else a.status end, 'No Belasis')
                              when g.falhou then 'Não entrou no Belasis (lançar à mão)'
                              else 'Pré-agendado, aguardando lançamento' end,
             'lancado_em', g.criado) j
      from ia_g g join public.conversas cv on cv.id = g.conversa_id
      left join public.belasis_agendamentos a on a.id = g.bel_id
  )
  select coalesce(jsonb_agg(j order by j->>'lancado_em' desc), '[]'::jsonb) into v_lista
    from (select j from eq union all select j from ia) x;

  return jsonb_build_object(
    'dia', v_dia,
    'estimado', v_dia <= date '2026-12-04',
    'total', jsonb_array_length(v_lista),
    'equipe', (select count(*) from jsonb_array_elements(v_lista) e where e->>'origem' = 'equipe'),
    'ia', (select count(*) from jsonb_array_elements(v_lista) e where e->>'origem' = 'ia'),
    'lista', v_lista);
end;
$function$;
revoke all on function public.painel_agendamentos_dia(date) from public, anon;
grant execute on function public.painel_agendamentos_dia(date) to authenticated;
