-- 04/12 (pedido do salão):
-- A) Aviso "cliente esperando há 10 min" e a bolinha de não lida disparavam para encerramentos
--    ("Combinado", "Ok ✅", "Obrigada", figurinha, "Pronto, escovamos") e propaganda de empresas.
--    A regra fixa de palavras (so_encerramento) não dava conta. Agora a IA lê o fim da conversa e
--    classifica a última mensagem da cliente: encerramento | propaganda | pendente.
--    - classificar_pendencias() (cron a cada minuto): conversas cuja última mensagem é da cliente há
--      2+ min (até 12 h). Encerramento óbvio pela regra antiga → grava direto; o resto vai para o
--      n8n (CBK · Equipe Notificar, webhook classificar), que pergunta à OpenAI e chama
--      registrar_classificacao_pendencia().
--    - alertar_cliente_esperando() e conversa_nao_lidas() ignoram encerramento/propaganda.
--    - Sem classificação (IA fora do ar), vale o comportamento anterior: avisa (seguro).
-- B) Lembrete do Belasis: a cliente CONFIRMAR o horário já confirmado não gera aviso para a equipe.
--    Cancelar, remarcar e atraso continuam avisando.

create table if not exists public.pendencias_classificadas (
  mensagem_id     bigint primary key,
  conversa_id     uuid not null,
  categoria       text check (categoria in ('encerramento', 'propaganda', 'pendente')),
  motivo          text,
  origem          text not null default 'ia',
  pedido_em       timestamptz not null default now(),
  classificado_em timestamptz
);
create index if not exists pendencias_classificadas_conversa_idx on public.pendencias_classificadas (conversa_id, mensagem_id desc);
alter table public.pendencias_classificadas enable row level security;

insert into public.config_bot (chave, valor, descricao)
values ('n8n_webhook_classificar_url', '"https://n8n-n8n.dgwpoe.easypanel.host/webhook/cbk-classificar-7k3p9d"'::jsonb,
        'Webhook do n8n que classifica a última mensagem da cliente (encerramento/propaganda/pendente)')
on conflict (chave) do nothing;

create or replace function public.registrar_classificacao_pendencia(p_mensagem_id bigint, p_categoria text, p_motivo text default null)
returns void
language sql
set search_path to ''
as $function$
  update public.pendencias_classificadas
     set categoria = case when p_categoria in ('encerramento', 'propaganda', 'pendente') then p_categoria else 'pendente' end,
         motivo = left(p_motivo, 200), classificado_em = now()
   where mensagem_id = p_mensagem_id;
$function$;
revoke all on function public.registrar_classificacao_pendencia(bigint, text, text) from public, anon, authenticated;

create or replace function public.classificar_pendencias()
returns integer
language plpgsql
security definer
set search_path to ''
as $function$
declare
  c        record;
  v_n      integer := 0;
  v_url    text := public.cfg('n8n_webhook_classificar_url') #>> '{}';
  v_secret text;
  v_txt    text;
begin
  select decrypted_secret into v_secret from vault.decrypted_secrets where name = 'n8n_webhook_retomada_secret' limit 1;
  for c in
    select cv.id, u.id ult_id
      from public.conversas cv
      cross join lateral (select m.id, m.autor, m.criado_em from public.mensagens m
                           where m.conversa_id = cv.id and m.autor in ('cliente', 'humano', 'bot')
                           order by m.id desc limit 1) u
     where cv.ultima_msg_em > now() - interval '12 hours'
       and u.autor = 'cliente'
       and u.criado_em < now() - interval '2 minutes'
       and u.criado_em > now() - interval '12 hours'
       and not exists (select 1 from public.pendencias_classificadas p where p.mensagem_id = u.id)
     order by u.criado_em
     limit 15
  loop
    if public.so_encerramento(c.id) then
      insert into public.pendencias_classificadas (mensagem_id, conversa_id, categoria, motivo, origem, classificado_em)
      values (c.ult_id, c.id, 'encerramento', 'regra de palavras', 'regra', now()) on conflict do nothing;
      continue;
    end if;
    insert into public.pendencias_classificadas (mensagem_id, conversa_id) values (c.ult_id, c.id) on conflict do nothing;
    continue when v_url is null or v_secret is null;
    select string_agg(l, E'\n' order by id) into v_txt from (
      select m.id,
             case m.autor when 'cliente' then 'Cliente' when 'humano' then 'Equipe' when 'bot' then 'IA' else 'Sistema' end || ': '
             || coalesce(left(nullif(btrim(m.texto), ''), 300), '')
             || case when m.tipo <> 'text' then ' [' || case m.tipo when 'image' then 'foto' when 'audio' then 'áudio' when 'video' then 'vídeo'
                                                              when 'document' then 'documento' when 'sticker' then 'figurinha' else m.tipo end || ']' else '' end l
        from public.mensagens m where m.conversa_id = c.id order by m.id desc limit 10) x;
    perform net.http_post(
      url := v_url,
      body := jsonb_build_object('mensagem_id', c.ult_id, 'conversa_id', c.id, 'conversa', v_txt),
      headers := jsonb_build_object('Content-Type', 'application/json', 'x-cbk-secret', v_secret),
      timeout_milliseconds := 10000);
    v_n := v_n + 1;
  end loop;
  return v_n;
end;
$function$;
revoke all on function public.classificar_pendencias() from public, anon, authenticated;

-- é encerramento/propaganda? (pela classificação da última mensagem da cliente)
create or replace function public.pendencia_dispensada(p_conversa_id uuid)
returns boolean
language sql
stable
set search_path to ''
as $function$
  select exists (select 1 from public.pendencias_classificadas p
                  where p.conversa_id = p_conversa_id
                    and p.categoria in ('encerramento', 'propaganda')
                    and p.mensagem_id = (select max(m.id) from public.mensagens m
                                          where m.conversa_id = p_conversa_id and m.autor = 'cliente'));
$function$;

create or replace function public.conversa_nao_lidas(p_conversa_id uuid, p_lida_em timestamptz)
returns integer
language sql
stable
set search_path to ''
as $function$
  select case when public.pendencia_dispensada(p_conversa_id) then 0 else
    (select count(*)::int
       from public.mensagens m
      where m.conversa_id = p_conversa_id and m.autor = 'cliente'
        and m.criado_em > coalesce(p_lida_em, '-infinity')
        and m.criado_em > coalesce((select max(r.criado_em) from public.mensagens r
                                     where r.conversa_id = p_conversa_id and r.autor in ('humano', 'bot')), '-infinity')) end;
$function$;

do $$
declare
  d text := pg_get_functiondef('public.alertar_cliente_esperando()'::regprocedure);
  a constant text := $a$continue when public.so_encerramento(c.id);$a$;
  b constant text := $a$continue when public.so_encerramento(c.id) or public.pendencia_dispensada(c.id);$a$;
begin
  if position(b in d) > 0 then return; end if;
  if position(a in d) = 0 then raise exception 'trecho de alertar_cliente_esperando não encontrado'; end if;
  execute replace(d, a, b);
end $$;

select cron.schedule('cbk-classificar-pendencias', '* * * * *', $$select public.classificar_pendencias()$$);

-- B) confirmação de lembrete sem aviso
create or replace function public.registrar_retorno_lembrete(p_conversa_id uuid, p_resposta text, p_detalhe text default null)
returns jsonb
language plpgsql
set search_path to ''
as $function$
declare
  v_resp  text := lower(coalesce(p_resposta, ''));
  v_acao  text;
begin
  -- horário já confirmado e a cliente só confirmou presença: nada para a equipe fazer
  if v_resp = 'confirmou' then
    return jsonb_build_object('ok', true, 'aviso', 'nao_enviado', 'motivo', 'confirmacao_sem_acao');
  end if;
  v_acao := case v_resp
    when 'nao_vai'       then 'Cliente NÃO vai comparecer → cancelar/liberar o horário no Belasis.'
    when 'quer_remarcar' then 'Cliente quer REMARCAR → o agente está coletando a nova preferência.'
    when 'atraso'        then 'Cliente avisou ATRASO → avisar a profissional (tolerância 15 min; cancela após 20 min sem resposta).'
    else null end;
  if v_acao is null then
    return jsonb_build_object('ok', false, 'erro', 'resposta deve ser confirmou, nao_vai, quer_remarcar ou atraso');
  end if;

  return jsonb_build_object('ok', true) || public.encaminhar_para_responsavel(
    'retorno_lembrete', p_conversa_id, 'Resposta a mensagem do salão',
    v_acao || coalesce(E'\n' || p_detalhe, ''), null);
end;
$function$;
