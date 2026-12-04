-- 04/12 (pedido do salão): a IA deve aprender com o atendimento da equipe, sempre com aprovação.
-- Toda noite (23:30 de Maceió):
-- 1) aprendizado_disparar() junta os pares "cliente perguntou → equipe respondeu" do dia (conversas
--    em que a equipe escreveu) e a lista do que a IA já sabe (perguntas da base), e manda para o n8n.
-- 2) O n8n (CBK · Equipe Notificar, webhook aprender) pede à OpenAI sugestões de aprendizado e grava
--    com registrar_aprendizados(): respostas novas para a base (kb) e notas de jeito de atender (estilo).
-- 3) No CRM (Configurações → Aprendizados da IA), a Ampliize e o dono aprovam (podendo editar) ou recusam.
--    Aprovado tipo kb → vira item da base de conhecimento (consultado pela IA na hora).
--    Aprovado tipo estilo → entra no texto "jeito da equipe" que vai no prompt da IA.
-- Nada entra na IA sem aprovação. Sugestões não devem levar nome, telefone ou dado pessoal de cliente.

create table if not exists public.aprendizados (
  id            bigint generated always as identity primary key,
  dia           date not null,
  tipo          text not null check (tipo in ('kb', 'estilo')),
  categoria     text,
  pergunta      text,
  resposta      text not null,
  motivo        text,
  exemplo       text,
  estado        text not null default 'pendente' check (estado in ('pendente', 'aprovado', 'recusado')),
  decidido_por  text,
  decidido_em   timestamptz,
  kb_item_id    bigint,
  criado_em     timestamptz not null default now()
);
create index if not exists aprendizados_estado_idx on public.aprendizados (estado, criado_em desc);
alter table public.aprendizados enable row level security;

insert into public.config_bot (chave, valor, descricao)
values ('n8n_webhook_aprender_url', '"https://n8n-n8n.dgwpoe.easypanel.host/webhook/cbk-aprender-3w8n5t"'::jsonb,
        'Webhook do n8n que gera as sugestões de aprendizado a partir do atendimento da equipe')
on conflict (chave) do nothing;

-- pares do dia: mensagens da cliente seguidas da resposta da equipe
create or replace function public.aprendizado_lote(p_dia date)
returns jsonb
language sql
stable
set search_path to ''
as $function$
  with resp as (
    select h.conversa_id, h.id, h.texto resposta,
           (select string_agg(coalesce(c.texto, '[' || c.tipo || ']'), ' / ' order by c.id)
              from public.mensagens c
             where c.conversa_id = h.conversa_id and c.autor = 'cliente' and c.id < h.id
               and c.id > coalesce((select max(x.id) from public.mensagens x
                                     where x.conversa_id = h.conversa_id and x.id < h.id and x.autor in ('humano', 'bot')), 0)) pergunta
      from public.mensagens h
     where h.autor = 'humano' and nullif(btrim(h.texto), '') is not null
       and h.criado_em >= p_dia::timestamp at time zone 'America/Maceio'
       and h.criado_em < (p_dia + 1)::timestamp at time zone 'America/Maceio'
  )
  select jsonb_build_object(
    'dia', p_dia,
    'pares', coalesce((select jsonb_agg(jsonb_build_object('cliente', left(r.pergunta, 400), 'equipe', left(r.resposta, 600)) order by r.id)
                         from (select * from resp where pergunta is not null and length(resposta) >= 12 order by id limit 120) r), '[]'::jsonb),
    'base_atual', coalesce((select jsonb_agg(k.pergunta order by k.id) from public.kb_itens k where k.ativo and k.aprovado), '[]'::jsonb),
    'estilo_atual', coalesce((select jsonb_agg(a.resposta order by a.id) from public.aprendizados a where a.tipo = 'estilo' and a.estado = 'aprovado'), '[]'::jsonb),
    'pendentes', coalesce((select jsonb_agg(coalesce(a.pergunta, a.resposta)) from public.aprendizados a where a.estado = 'pendente'), '[]'::jsonb));
$function$;

create or replace function public.aprendizado_disparar(p_dia date default null)
returns jsonb
language plpgsql
security definer
set search_path to ''
as $function$
declare
  v_dia    date := coalesce(p_dia, (now() at time zone 'America/Maceio')::date);
  v_url    text := public.cfg('n8n_webhook_aprender_url') #>> '{}';
  v_secret text;
  v_lote   jsonb := public.aprendizado_lote(v_dia);
begin
  if jsonb_array_length(v_lote -> 'pares') < 3 then return jsonb_build_object('ok', false, 'motivo', 'poucas_respostas_da_equipe'); end if;
  select decrypted_secret into v_secret from vault.decrypted_secrets where name = 'n8n_webhook_retomada_secret' limit 1;
  if v_url is null or v_secret is null then return jsonb_build_object('ok', false, 'motivo', 'nao_configurado'); end if;
  perform net.http_post(url := v_url, body := v_lote,
    headers := jsonb_build_object('Content-Type', 'application/json', 'x-cbk-secret', v_secret), timeout_milliseconds := 10000);
  return jsonb_build_object('ok', true, 'pares', jsonb_array_length(v_lote -> 'pares'));
end;
$function$;
revoke all on function public.aprendizado_disparar(date) from public, anon, authenticated;

-- chamado pelo n8n com {"sugestoes":[{tipo, categoria, pergunta, resposta, motivo, exemplo}]}
create or replace function public.registrar_aprendizados(p_dia date, p_sugestoes jsonb)
returns integer
language plpgsql
set search_path to ''
as $function$
declare n integer;
begin
  insert into public.aprendizados (dia, tipo, categoria, pergunta, resposta, motivo, exemplo)
  select p_dia, s->>'tipo',
         case when s->>'categoria' in ('geral', 'horario', 'local', 'pagamento', 'politica', 'preco', 'servico') then s->>'categoria' else 'geral' end,
         left(nullif(btrim(s->>'pergunta'), ''), 300), left(btrim(s->>'resposta'), 1500), left(s->>'motivo', 300), left(s->>'exemplo', 800)
    from jsonb_array_elements(case when jsonb_typeof(p_sugestoes) = 'array' then p_sugestoes else '[]'::jsonb end) s
   where s->>'tipo' in ('kb', 'estilo') and nullif(btrim(s->>'resposta'), '') is not null
     and (s->>'tipo' = 'estilo' or nullif(btrim(s->>'pergunta'), '') is not null)
   limit 15;
  get diagnostics n = row_count;
  return n;
end;
$function$;
revoke all on function public.registrar_aprendizados(date, jsonb) from public, anon, authenticated;

-- texto "jeito da equipe" que vai no prompt (só aprovados)
create or replace function public.estilo_aprendido()
returns text
language sql
stable
set search_path to ''
as $function$
  select coalesce(string_agg('- ' || resposta, E'\n' order by id), '') from public.aprendizados where tipo = 'estilo' and estado = 'aprovado';
$function$;

create or replace function public.painel_aprendizados()
returns jsonb
language plpgsql
stable security definer
set search_path to ''
as $function$
begin
  if not public.painel_autorizado() then raise exception 'acesso_negado' using errcode = '42501'; end if;
  if not public.painel_financeiro() then return jsonb_build_object('pode_aprovar', false); end if;
  return jsonb_build_object('pode_aprovar', true,
    'pendentes', (select coalesce(jsonb_agg(jsonb_build_object('id', a.id, 'dia', a.dia, 'tipo', a.tipo, 'categoria', a.categoria,
                    'pergunta', a.pergunta, 'resposta', a.resposta, 'motivo', a.motivo, 'exemplo', a.exemplo) order by a.id), '[]'::jsonb)
                    from public.aprendizados a where a.estado = 'pendente'),
    'aprovados', (select coalesce(jsonb_agg(jsonb_build_object('id', a.id, 'tipo', a.tipo, 'pergunta', a.pergunta, 'resposta', a.resposta,
                    'decidido_em', a.decidido_em, 'decidido_por', a.decidido_por) order by a.decidido_em desc), '[]'::jsonb)
                    from (select * from public.aprendizados where estado = 'aprovado' order by decidido_em desc limit 50) a));
end;
$function$;
revoke all on function public.painel_aprendizados() from public, anon;
grant execute on function public.painel_aprendizados() to authenticated;

create or replace function public.painel_decidir_aprendizado(p_id bigint, p_aprovar boolean, p_pergunta text default null, p_resposta text default null)
returns jsonb
language plpgsql
security definer
set search_path to ''
as $function$
declare
  a    public.aprendizados;
  v_kb bigint;
begin
  if not public.painel_autorizado() then raise exception 'acesso_negado' using errcode = '42501'; end if;
  if not public.painel_financeiro() then raise exception 'acesso_restrito' using errcode = '42501'; end if;
  select * into a from public.aprendizados where id = p_id and estado = 'pendente' for update;
  if a.id is null then return jsonb_build_object('ok', false, 'erro', 'Sugestão não encontrada ou já decidida.'); end if;
  if not p_aprovar then
    update public.aprendizados set estado = 'recusado', decidido_em = now(), decidido_por = auth.jwt() ->> 'email' where id = a.id;
    return jsonb_build_object('ok', true);
  end if;
  a.pergunta := coalesce(nullif(btrim(p_pergunta), ''), a.pergunta);
  a.resposta := coalesce(nullif(btrim(p_resposta), ''), a.resposta);
  if a.tipo = 'kb' then
    insert into public.kb_itens (categoria, pergunta, resposta, fonte, aprovado, ativo)
    values (coalesce(a.categoria, 'geral'), a.pergunta, a.resposta, 'aprendido_equipe', true, true)
    returning id into v_kb;
  end if;
  update public.aprendizados
     set estado = 'aprovado', pergunta = a.pergunta, resposta = a.resposta, kb_item_id = v_kb,
         decidido_em = now(), decidido_por = auth.jwt() ->> 'email'
   where id = a.id;
  return jsonb_build_object('ok', true, 'kb_item_id', v_kb);
end;
$function$;
revoke all on function public.painel_decidir_aprendizado(bigint, boolean, text, text) from public, anon;
grant execute on function public.painel_decidir_aprendizado(bigint, boolean, text, text) to authenticated;

select cron.schedule('cbk-aprender-com-equipe', '30 2 * * *', $$select public.aprendizado_disparar(((now() - interval '6 hours') at time zone 'America/Maceio')::date)$$);
