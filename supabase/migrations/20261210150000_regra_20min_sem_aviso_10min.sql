-- Regra dos 20 minutos (pedido do dono, 10/12):
--  * acaba o aviso "cliente esperando há 10 min" e os "outros avisos" do atendimento;
--    só avisa transferência, pré-agendamento/teste de mecha, cancelamento/lembrete e erro do sistema;
--  * A) a equipe estava atendendo (sem transferência aberta) e a cliente ficou 20 min sem resposta:
--       a IA reassume; se for algo que ela não resolve, transfere e a cliente recebe a resposta padrão;
--  * B) conversa transferida pela IA (assunto específico) e a cliente ficou 20 min sem resposta:
--       a cliente recebe UMA vez a resposta padrão e a conversa continua com a equipe;
--  * fora do horário a resposta padrão diz quando a equipe volta (ex.: "amanhã a partir das 9h").
-- Sem DROP/DELETE: o cron antigo é só desativado.

-- 1) Configuração ------------------------------------------------------------------------------
insert into public.config_bot (chave, valor, descricao) values
  ('minutos_sem_resposta_equipe', '20'::jsonb,
   'Minutos que a cliente pode ficar sem resposta da equipe antes da IA reassumir (ou mandar a resposta padrão, se a conversa foi transferida)'),
  ('regra_20min_desde', to_jsonb(now()),
   'Só vale para mensagens de clientes depois desta data (evita disparo em massa na ativação)'),
  ('resposta_padrao_equipe', jsonb_build_object(
     'aberto', 'Oi! Nossa equipe está finalizando um atendimento e já te responde, tá? Obrigada pela paciência 💕',
     'fechado', 'Oi! Estamos fora do horário de atendimento agora, mas nossa equipe te responde {quando}, tá? Obrigada pela paciência 💕'),
   'Resposta padrão quando a cliente espera 20 min por um assunto que só a equipe resolve. {quando} = próxima abertura do salão'),
  ('avisos_desligados', '["cliente_esperando", "outros"]'::jsonb,
   'Categorias de aviso que não são mais enviadas para a equipe')
on conflict (chave) do update set valor = excluded.valor, descricao = excluded.descricao, atualizado_em = now()
  where public.config_bot.chave <> 'regra_20min_desde';

-- 2) Desliga o aviso de 10 min (cron fica guardado, só inativo) --------------------------------
select cron.alter_job(jobid, active := false) from cron.job where jobname = 'cbk-cliente-esperando';

-- 3) Registro das ações da regra -------------------------------------------------------------
create table if not exists public.atendimento_sem_resposta (
  id          bigint generated always as identity primary key,
  conversa_id uuid not null references public.conversas(id) on delete cascade,
  handoff_id  bigint,
  acao        text not null check (acao in ('retomou', 'resposta_padrao')),
  mensagem_id bigint,
  criado_em   timestamptz not null default now()
);
create unique index if not exists atendimento_sem_resposta_handoff_uq
  on public.atendimento_sem_resposta (handoff_id) where acao = 'resposta_padrao' and handoff_id is not null;
create index if not exists atendimento_sem_resposta_conv_idx on public.atendimento_sem_resposta (conversa_id, criado_em desc);
alter table public.atendimento_sem_resposta enable row level security;
revoke all on public.atendimento_sem_resposta from anon, authenticated;

-- 4) Mensagem que não conta como resposta da equipe ------------------------------------------
create or replace function public.eh_resposta_padrao(p_raw jsonb)
returns boolean language sql immutable set search_path = '' as $$
  select coalesce(p_raw ->> 'tipo', '') = 'resposta_padrao';
$$;

-- 5) Quando o salão abre de novo, em texto ("hoje a partir das 9h", "amanhã...", "na terça...") --
create or replace function public.proxima_abertura_texto(p_em timestamptz default now())
returns text language plpgsql stable set search_path = '' as $$
declare
  v_local timestamp := p_em at time zone coalesce(public.cfg('fuso_horario') #>> '{}', 'America/Maceio');
  v_dias  text[] := array['dom','seg','ter','qua','qui','sex','sab'];
  v_nomes text[] := array['no domingo','na segunda','na terça','na quarta','na quinta','na sexta','no sábado'];
  v_dia   date;
  v_faixa jsonb;
  v_ini   time;
  v_hora  text;
begin
  for d in 0..10 loop
    v_dia := v_local::date + d;
    v_faixa := public.cfg('horario_funcionamento') -> v_dias[extract(dow from v_dia)::int + 1];
    continue when v_faixa is null or jsonb_typeof(v_faixa) <> 'array';
    continue when jsonb_typeof(public.cfg('dias_fechados')) = 'array'
                  and public.cfg('dias_fechados') ? to_char(v_dia, 'YYYY-MM-DD');
    v_ini := (v_faixa ->> 0)::time;
    continue when d = 0 and v_local::time >= v_ini;
    v_hora := extract(hour from v_ini)::int || 'h' || case when extract(minute from v_ini) > 0 then to_char(v_ini, 'MI') else '' end;
    return case d when 0 then 'hoje' when 1 then 'amanhã' else v_nomes[extract(dow from v_dia)::int + 1] end
           || ' a partir das ' || v_hora;
  end loop;
  return 'assim que o salão abrir';
end;
$$;

create or replace function public.texto_resposta_padrao(p_em timestamptz default now())
returns text language sql stable set search_path = '' as $$
  select case when public.salao_aberto(p_em)
              then coalesce(public.cfg('resposta_padrao_equipe') ->> 'aberto',
                            'Oi! Nossa equipe está finalizando um atendimento e já te responde, tá? Obrigada pela paciência 💕')
              else replace(coalesce(public.cfg('resposta_padrao_equipe') ->> 'fechado',
                            'Oi! Estamos fora do horário de atendimento agora, mas nossa equipe te responde {quando}, tá? Obrigada pela paciência 💕'),
                           '{quando}', public.proxima_abertura_texto(p_em)) end;
$$;

-- 6) Envia a resposta padrão (uma vez por transferência) -------------------------------------
create or replace function public.enviar_resposta_padrao(p_conversa_id uuid, p_handoff_id bigint)
returns boolean language plpgsql security definer set search_path = '' as $$
declare
  c        public.conversas;
  v_url    text := public.cfg('n8n_webhook_crm_enviar_url') #>> '{}';
  v_secret text;
  v_texto  text;
  v_msg    bigint;
begin
  if p_handoff_id is null then return false; end if;
  if exists (select 1 from public.atendimento_sem_resposta a
              where a.handoff_id = p_handoff_id and a.acao = 'resposta_padrao') then return false; end if;
  select * into c from public.conversas where id = p_conversa_id;
  if c.id is null or c.bot_desativado then return false; end if;
  if not coalesce((public.cfg('bot_ativo'))::boolean, false) then return false; end if;
  if coalesce((public.cfg('modo_piloto'))::boolean, false)
     and not coalesce(public.cfg('whitelist_piloto'), '[]'::jsonb) ? c.telefone then return false; end if;
  select decrypted_secret into v_secret from vault.decrypted_secrets where name = 'n8n_webhook_retomada_secret' limit 1;
  if v_url is null or v_secret is null then return false; end if;

  v_texto := public.texto_resposta_padrao(now());
  insert into public.mensagens (conversa_id, direcao, autor, tipo, texto, raw, processada_em)
  values (c.id, 'out', 'bot', 'text', v_texto,
          jsonb_build_object('origem', 'crm', 'tipo', 'resposta_padrao', 'envio', 'enviando', 'enviado_por', 'automatico'), now())
  returning id into v_msg;
  update public.conversas set ultima_msg_em = now() where id = c.id;
  insert into public.atendimento_sem_resposta (conversa_id, handoff_id, acao, mensagem_id)
  values (c.id, p_handoff_id, 'resposta_padrao', v_msg);

  perform net.http_post(
    url     := v_url,
    body    := jsonb_build_object('evento', 'crm_enviar', 'conversa_id', c.id, 'telefone', c.telefone, 'texto', v_texto,
                                  'mensagem_id', v_msg, 'enviado_por', 'automatico'),
    headers := jsonb_build_object('Content-Type', 'application/json', 'x-cbk-secret', v_secret),
    timeout_milliseconds := 10000);
  return true;
end;
$$;
revoke all on function public.enviar_resposta_padrao(uuid, bigint) from public, anon, authenticated;

-- 7) A regra, rodando a cada minuto ----------------------------------------------------------
create or replace function public.atender_cliente_sem_resposta()
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  c            record;
  v_min        integer := coalesce((public.cfg('minutos_sem_resposta_equipe'))::int, 20);
  v_desde      timestamptz := coalesce((public.cfg('regra_20min_desde') #>> '{}')::timestamptz, now());
  v_url        text := public.cfg('n8n_webhook_retomada_url') #>> '{}';
  v_secret     text;
  v_bot_ativo  boolean := coalesce((public.cfg('bot_ativo'))::boolean, false);
  v_piloto     boolean := coalesce((public.cfg('modo_piloto'))::boolean, false);
  v_whitelist  jsonb   := coalesce(public.cfg('whitelist_piloto'), '[]'::jsonb);
  v_reab       jsonb;
  v_req        bigint;
  v_retomadas  integer := 0;
  v_padrao     integer := 0;
begin
  if not v_bot_ativo then return jsonb_build_object('retomadas', 0, 'respostas_padrao', 0); end if;
  select decrypted_secret into v_secret from vault.decrypted_secrets where name = 'n8n_webhook_retomada_secret' limit 1;

  for c in
    select cv.id, cv.telefone, cv.nome, cv.push_name, cv.belasis_cliente_id, cv.status, h.id handoff_id, p.desde
      from public.conversas cv
      left join lateral (select h.id from public.handoffs h
                          where h.conversa_id = cv.id and h.resolvido_em is null order by h.id desc limit 1) h on true
      cross join lateral (
        select min(m.criado_em) desde
          from public.mensagens m
         where m.conversa_id = cv.id and m.autor = 'cliente'
           and m.id > coalesce((select max(r.id) from public.mensagens r
                                 where r.conversa_id = cv.id and r.autor in ('humano', 'bot')
                                   and not public.eh_resposta_padrao(r.raw)), 0)) p
     where cv.status in ('humano_assumiu', 'aguardando_humano')
       and not cv.bot_desativado
       and (not v_piloto or v_whitelist ? cv.telefone)
       and p.desde is not null
       and p.desde < now() - make_interval(mins => v_min)
       and p.desde > greatest(v_desde, now() - interval '12 hours')
     order by p.desde
     for update of cv skip locked
  loop
    continue when public.so_encerramento(c.id) or public.pendencia_dispensada(c.id);

    if c.handoff_id is not null then
      -- B) transferida: só a resposta padrão, uma vez; continua com a equipe
      if public.enviar_resposta_padrao(c.id, c.handoff_id) then v_padrao := v_padrao + 1; end if;
      continue;
    end if;

    -- A) a equipe estava atendendo e parou de responder: a IA reassume
    update public.conversas set status = 'bot', pausado_ate = null where id = c.id;
    v_reab := public.reabrir_mensagens_pendentes(c.id);
    v_req := null;
    if (v_reab->>'pendentes')::int > 0 and v_url is not null and v_secret is not null then
      select net.http_post(
               url     := v_url,
               body    := jsonb_build_object(
                            'evento', 'retomada', 'origem', 'humano_sem_resposta',
                            'conversa_id', c.id, 'mensagem_id', (v_reab->>'ultima_mensagem_id')::bigint,
                            'telefone', c.telefone, 'nome', coalesce(c.nome, c.push_name),
                            'belasis_cliente_id', c.belasis_cliente_id, 'pendentes', (v_reab->>'pendentes')::int),
               headers := jsonb_build_object('Content-Type', 'application/json', 'x-cbk-secret', v_secret),
               timeout_milliseconds := 5000) into v_req;
    end if;
    insert into public.retomadas_bot (conversa_id, origem, mensagens_pendentes, ultima_mensagem_id, webhook_request_id)
    values (c.id, 'humano_inativo', (v_reab->>'pendentes')::int, (v_reab->>'ultima_mensagem_id')::bigint, v_req);
    insert into public.atendimento_sem_resposta (conversa_id, acao) values (c.id, 'retomou');
    v_retomadas := v_retomadas + 1;
  end loop;

  return jsonb_build_object('retomadas', v_retomadas, 'respostas_padrao', v_padrao);
end;
$$;
revoke all on function public.atender_cliente_sem_resposta() from public, anon, authenticated;

select cron.schedule('cbk-sem-resposta-equipe', '* * * * *', 'select public.atender_cliente_sem_resposta()');

-- 8) Patches: avisos desligados, IA reassumiu e não resolve, resposta padrão não conta como resposta --
do $$
declare d text; v_old text; v_new text;
begin
  -- 8.1 encaminhar_para_responsavel: categoria desligada não gera aviso
  d := pg_get_functiondef('public.encaminhar_para_responsavel(text, uuid, text, text, text, bigint)'::regprocedure);
  v_new := 'if coalesce(public.cfg(''avisos_desligados''), ''[]''::jsonb) ? public.categoria_aviso(p_tipo, p_motivo, p_resumo) then';
  if position(v_new in d) = 0 then
    v_old := '  v_dest := coalesce(public.rotear_avisos_tabela(';
    if position(v_old in d) = 0 then raise exception 'encaminhar: trecho não encontrado'; end if;
    d := replace(d, v_old,
      '  ' || v_new || E'\n'
      || E'    return jsonb_build_object(''notificacao_id'', null, ''destinatarios'', ''[]''::jsonb, ''aviso_desligado'', true);\n'
      || E'  end if;\n\n'
      || v_old);
    execute d;
  end if;

  -- 8.2 iniciar_handoff: se a IA acabou de reassumir pela regra dos 20 min e transferiu, a cliente recebe a resposta padrão
  d := pg_get_functiondef('public.iniciar_handoff(uuid, text, text)'::regprocedure);
  v_new := 'perform public.enviar_resposta_padrao(p_conversa_id, v_handoff_id);';
  if position(v_new in d) = 0 then
    v_old := '  update public.handoffs set notificado_em = now() where id = v_handoff_id;';
    if position(v_old in d) = 0 then raise exception 'iniciar_handoff: trecho não encontrado'; end if;
    d := replace(d, v_old, v_old || E'\n\n'
      || E'  if exists (select 1 from public.atendimento_sem_resposta a\n'
      || E'              where a.conversa_id = p_conversa_id and a.acao = ''retomou'' and a.criado_em > now() - interval ''15 minutes'') then\n'
      || E'    ' || v_new || E'\n'
      || E'  end if;');
    execute d;
  end if;

  -- 8.3 reabrir_mensagens_pendentes: a resposta padrão não conta como resposta
  d := pg_get_functiondef('public.reabrir_mensagens_pendentes(uuid)'::regprocedure);
  v_new := 'and autor in (''humano'', ''bot'') and not public.eh_resposta_padrao(raw);';
  if position(v_new in d) = 0 then
    v_old := 'and autor in (''humano'', ''bot'');';
    if position(v_old in d) = 0 then raise exception 'reabrir: trecho não encontrado'; end if;
    d := replace(d, v_old, v_new);
    execute d;
  end if;

  -- 8.4 conversa_nao_lidas: idem
  d := pg_get_functiondef('public.conversa_nao_lidas(uuid, timestamptz)'::regprocedure);
  v_new := 'r.autor in (''humano'', ''bot'') and not public.eh_resposta_padrao(r.raw)), ''-infinity'')';
  if position(v_new in d) = 0 then
    v_old := 'r.autor in (''humano'', ''bot'')), ''-infinity'')';
    if position(v_old in d) = 0 then raise exception 'nao_lidas: trecho não encontrado'; end if;
    d := replace(d, v_old, v_new);
    execute d;
  end if;

  -- 8.5 painel_com_equipe: a cliente continua "esperando" mesmo depois da resposta padrão
  d := pg_get_functiondef('public.painel_com_equipe()'::regprocedure);
  if position('eh_resposta_padrao' in d) = 0 then
    v_old := E'r.autor in (''humano'', ''bot'')), 0)) end) x';
    if position(v_old in d) = 0 then raise exception 'com_equipe 1: trecho não encontrado'; end if;
    d := replace(d, v_old, E'r.autor in (''humano'', ''bot'') and not public.eh_resposta_padrao(r.raw)), 0)) end) x');
    v_old := E'where m.conversa_id = c.id and m.autor in (''cliente'', ''humano'', ''bot'')\n                          order by m.id desc limit 1) u on true';
    if position(v_old in d) = 0 then raise exception 'com_equipe 2: trecho não encontrado'; end if;
    d := replace(d, v_old, E'where m.conversa_id = c.id and m.autor in (''cliente'', ''humano'', ''bot'') and not public.eh_resposta_padrao(m.raw)\n                          order by m.id desc limit 1) u on true');
    execute d;
  end if;
end $$;

-- 9) Matriz de avisos no CRM sem as categorias desligadas ------------------------------------
create or replace function public.avisos_categorias()
returns jsonb language sql immutable set search_path = '' as $$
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
    {"id":"erro_sistema","nome":"Erro do sistema","desc":"Falha técnica na automação"}
  ]'::jsonb;
$$;
