-- 04/12 (pedido do salão): Configurações → "Quem recebe cada aviso". Uma tabela com os tipos de
-- aviso nas linhas e as pessoas da equipe nas colunas; marca quem recebe o quê. Pessoa marcada como
-- "só com o salão aberto" não recebe fora do horário.
-- * config avisos_destinatarios = {"categorias": {cat: [telefone...]}, "so_salao_aberto": [telefone...]}
-- * categoria_aviso(tipo, motivo, resumo) traduz o aviso técnico na categoria da tabela.
-- * encaminhar_para_responsavel usa a tabela primeiro; se a categoria não tiver ninguém (ou só quem
--   está fora do horário), cai na regra antiga (roteamento_avisos / equipe / gerência), para nenhum
--   aviso se perder.
-- * A tabela começa igual à regra de hoje (calculada com o salão aberto), então nada muda até alguém
--   editar. Só a administração (logins com acesso ao faturamento) salva.

create or replace function public.categoria_aviso(p_tipo text, p_motivo text, p_resumo text)
returns text
language sql
immutable
set search_path to ''
as $function$
  select case
    when p_tipo = 'erro_sistema' then 'erro_sistema'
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
    {"id":"transf_agenda","nome":"Problema de agenda","desc":"Transferência: encaixe, comanda com vários serviços, mudar algo que a equipe marcou"},
    {"id":"pre_agendamento","nome":"Pré-agendamento da IA","desc":"A IA pré-agendou (ou não conseguiu lançar no Belasis)"},
    {"id":"cancelamento","nome":"Cancelamento pela cliente","desc":"A cliente desmarcou pelo WhatsApp"},
    {"id":"lembrete","nome":"Resposta ao lembrete","desc":"A cliente quer remarcar, não vai ou vai atrasar (confirmação não avisa)"},
    {"id":"cliente_esperando","nome":"Cliente esperando há 10 min","desc":"A equipe está atendendo e a cliente ficou sem resposta"},
    {"id":"outros","nome":"Outros avisos do atendimento","desc":"Demais alertas do atendimento"},
    {"id":"erro_sistema","nome":"Erro do sistema","desc":"Falha técnica na automação"}
  ]'::jsonb;
$function$;

-- destinatários pela tabela (null = usar a regra antiga)
create or replace function public.rotear_avisos_tabela(p_tipo text, p_motivo text, p_resumo text, p_em timestamptz default now())
returns jsonb
language plpgsql
stable
set search_path to ''
as $function$
declare
  v_cfg  jsonb := public.cfg('avisos_destinatarios');
  v_tels jsonb;
  v_dest jsonb;
begin
  if jsonb_typeof(public.cfg('encaminhar_somente_para')) = 'array' and jsonb_array_length(public.cfg('encaminhar_somente_para')) > 0 then return null; end if;
  if jsonb_typeof(v_cfg) <> 'object' then return null; end if;
  v_tels := v_cfg -> 'categorias' -> public.categoria_aviso(p_tipo, p_motivo, p_resumo);
  if jsonb_typeof(v_tels) <> 'array' then return null; end if;
  select coalesce(jsonb_agg(jsonb_build_object('nome', coalesce(e.nome, 'Equipe'), 'telefone', t.tel)), '[]'::jsonb) into v_dest
    from (select distinct t from jsonb_array_elements_text(v_tels) t) t(tel)
    left join public.equipe e on e.telefone = t.tel
   where (e.id is null or e.ativo)
     and (public.salao_aberto(p_em) or not coalesce(v_cfg -> 'so_salao_aberto', '[]'::jsonb) ? t.tel);
  if jsonb_array_length(v_dest) = 0 then return null; end if;
  return v_dest;
end;
$function$;

do $$
declare
  d text := pg_get_functiondef('public.encaminhar_para_responsavel(text,uuid,text,text,text,bigint)'::regprocedure);
  a constant text := $a$v_dest := coalesce(public.rotear_avisos(p_tipo, p_motivo), public.destinatarios_encaminhamento(p_tipo));$a$;
  b constant text := $a$v_dest := coalesce(public.rotear_avisos_tabela(p_tipo, p_motivo, p_resumo),
                     public.rotear_avisos(p_tipo, p_motivo), public.destinatarios_encaminhamento(p_tipo));$a$;
begin
  if position(b in d) > 0 then return; end if;
  if position(a in d) = 0 then raise exception 'trecho de encaminhar_para_responsavel não encontrado'; end if;
  execute replace(d, a, b);
end $$;

-- semente: a regra de hoje, calculada numa terça às 11h (salão aberto)
do $$
declare
  v_em  timestamptz := (date_trunc('week', now() at time zone 'America/Maceio') + interval '8 days 11 hours') at time zone 'America/Maceio';
  v_cat jsonb := '{}'::jsonb;
  r     record;
  v_d   jsonb;
begin
  if public.cfg('avisos_destinatarios') is not null then return; end if;
  for r in select * from (values
      ('transf_foto', 'transferencia', 'orcamento_visual'), ('transf_pagamento', 'transferencia', 'fora_escopo'),
      ('transf_pediu_equipe', 'transferencia', 'pedido_cliente'), ('transf_reclamacao', 'transferencia', 'reclamacao'),
      ('transf_duvida', 'duvida_agente', 'incerteza'), ('transf_agenda', 'duvida_agente', 'agenda'),
      ('pre_agendamento', 'pre_agendamento_lancado', null), ('cancelamento', 'cancelamento_cliente', null),
      ('lembrete', 'retorno_lembrete', null), ('cliente_esperando', 'problema_atendimento', 'agenda'),
      ('outros', 'sem_resposta_humana', null), ('erro_sistema', 'erro_sistema', null)) v(cat, tipo, motivo)
  loop
    v_d := coalesce(public.rotear_avisos(r.tipo, r.motivo, v_em), public.destinatarios_encaminhamento(r.tipo, v_em));
    v_cat := v_cat || jsonb_build_object(r.cat, (select coalesce(jsonb_agg(distinct x->>'telefone'), '[]'::jsonb) from jsonb_array_elements(v_d) x));
  end loop;
  -- a recepção (roteamento_avisos.agenda) recebe os avisos de agenda com o salão aberto
  -- (a data de referência pode cair num dia fechado, então garante aqui)
  v_cat := (select jsonb_object_agg(k, case when k in ('pre_agendamento', 'cancelamento', 'lembrete', 'cliente_esperando', 'transf_agenda')
                                            then (select jsonb_agg(distinct t) from jsonb_array_elements_text(v || coalesce(public.cfg('roteamento_avisos') -> 'agenda', '[]'::jsonb)) t)
                                            else v end) from jsonb_each(v_cat) e(k, v));
  insert into public.config_bot (chave, valor, descricao)
  values ('avisos_destinatarios',
          jsonb_build_object('categorias', v_cat,
                             'so_salao_aberto', coalesce(public.cfg('roteamento_avisos') -> 'agenda', '[]'::jsonb)),
          'Quem recebe cada tipo de aviso (Configurações → Quem recebe cada aviso)')
  on conflict (chave) do nothing;
end $$;

create or replace function public.painel_avisos()
returns jsonb
language plpgsql
stable security definer
set search_path to ''
as $function$
declare v_cfg jsonb := coalesce(public.cfg('avisos_destinatarios'), '{"categorias":{},"so_salao_aberto":[]}'::jsonb);
begin
  if not public.painel_autorizado() then raise exception 'acesso_negado' using errcode = '42501'; end if;
  return jsonb_build_object(
    'pode_editar', public.painel_financeiro(),
    'categorias', public.avisos_categorias(),
    'config', v_cfg,
    'pessoas', (select coalesce(jsonb_agg(jsonb_build_object('nome', p.nome, 'telefone', p.tel) order by p.ordem, p.nome), '[]'::jsonb)
                  from (select e.nome, e.telefone tel, coalesce(e.prioridade, 99) ordem from public.equipe e where e.ativo
                        union
                        select 'Número ' || right(t, 4), t, 100 from (
                          select distinct jsonb_array_elements_text(v) t from jsonb_each(coalesce(v_cfg -> 'categorias', '{}'::jsonb)) c(k, v)) z
                         where not exists (select 1 from public.equipe e where e.telefone = z.t and e.ativo)) p));
end;
$function$;
revoke all on function public.painel_avisos() from public, anon;
grant execute on function public.painel_avisos() to authenticated;

create or replace function public.painel_salvar_avisos(p_config jsonb)
returns jsonb
language plpgsql
security definer
set search_path to ''
as $function$
declare
  v_cats jsonb := '{}'::jsonb;
  c      jsonb;
begin
  if not public.painel_autorizado() then raise exception 'acesso_negado' using errcode = '42501'; end if;
  if not public.painel_financeiro() then raise exception 'acesso_restrito' using errcode = '42501'; end if;
  for c in select * from jsonb_array_elements(public.avisos_categorias()) loop
    v_cats := v_cats || jsonb_build_object(c->>'id', (
      select coalesce(jsonb_agg(distinct t), '[]'::jsonb)
        from jsonb_array_elements_text(coalesce(p_config -> 'categorias' -> (c->>'id'), '[]'::jsonb)) t
       where t ~ '^\d{10,15}$'));
  end loop;
  update public.config_bot
     set valor = jsonb_build_object('categorias', v_cats,
                   'so_salao_aberto', (select coalesce(jsonb_agg(distinct t), '[]'::jsonb)
                                         from jsonb_array_elements_text(coalesce(p_config -> 'so_salao_aberto', '[]'::jsonb)) t
                                        where t ~ '^\d{10,15}$')),
         atualizado_em = now()
   where chave = 'avisos_destinatarios';
  return jsonb_build_object('ok', true);
end;
$function$;
revoke all on function public.painel_salvar_avisos(jsonb) from public, anon;
grant execute on function public.painel_salvar_avisos(jsonb) to authenticated;
