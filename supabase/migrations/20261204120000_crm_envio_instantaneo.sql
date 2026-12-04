-- 04/12 (pedido do salão): mensagem enviada pelo CRM tem que aparecer na hora, como no WhatsApp.
-- Antes: CRM → n8n → Evolution → eco do WhatsApp → n8n → banco. A mensagem só aparecia no CRM
-- quando o eco voltava (minutos, ou nunca se o eco falhasse).
-- Agora:
-- 1) painel_enviar_mensagem grava a mensagem na hora (raw.origem = 'crm', raw.envio = 'enviando').
-- 2) O n8n, depois de enviar pela Evolution, chama crm_registrar_envio: 'enviada' (com o id do
--    WhatsApp) ou 'falhou' (com o erro), e o CRM mostra o estado.
-- 3) O eco do WhatsApp encontra a mensagem já gravada e não duplica.
-- 4) painel_conversa devolve o estado do envio; painel_conversa_versao é a consulta leve que o CRM
--    faz a cada 2 s para saber se a conversa aberta mudou.

create or replace function public.painel_enviar_mensagem(p_conversa_id uuid, p_texto text)
returns jsonb
language plpgsql
security definer
set search_path to ''
as $function$
declare
  c        public.conversas;
  v_url    text := public.cfg('n8n_webhook_crm_enviar_url') #>> '{}';
  v_secret text;
  v_texto  text := btrim(coalesce(p_texto, ''));
  v_email  text := coalesce(auth.jwt() ->> 'email', 'painel');
  v_msg    bigint;
  v_req    bigint;
begin
  if not public.painel_autorizado() then raise exception 'acesso_negado' using errcode = '42501'; end if;
  if v_texto = '' then return jsonb_build_object('ok', false, 'erro', 'Escreva a mensagem.'); end if;
  if length(v_texto) > 4000 then return jsonb_build_object('ok', false, 'erro', 'Mensagem muito longa.'); end if;
  select * into c from public.conversas where id = p_conversa_id;
  if c.id is null then return jsonb_build_object('ok', false, 'erro', 'Conversa não encontrada.'); end if;
  select decrypted_secret into v_secret from vault.decrypted_secrets where name = 'n8n_webhook_retomada_secret' limit 1;
  if v_url is null or v_secret is null then return jsonb_build_object('ok', false, 'erro', 'Envio pelo painel não configurado.'); end if;

  insert into public.mensagens (conversa_id, direcao, autor, tipo, texto, raw, processada_em)
  values (c.id, 'out', 'humano', 'text', v_texto,
          jsonb_build_object('origem', 'crm', 'envio', 'enviando', 'enviado_por', v_email), now())
  returning id into v_msg;

  update public.conversas
     set status = 'humano_assumiu',
         ultima_msg_em = now(),
         pausado_ate = greatest(coalesce(pausado_ate, now()),
                                now() + make_interval(mins => coalesce((public.cfg('devolver_ao_bot_apos_minutos'))::int, 5)))
   where id = c.id;
  update public.handoffs set atendido_por = coalesce(atendido_por, 'painel') where conversa_id = c.id and resolvido_em is null;

  select net.http_post(
           url     := v_url,
           body    := jsonb_build_object('evento', 'crm_enviar', 'conversa_id', c.id, 'telefone', c.telefone, 'texto', v_texto,
                                         'mensagem_id', v_msg, 'enviado_por', v_email),
           headers := jsonb_build_object('Content-Type', 'application/json', 'x-cbk-secret', v_secret),
           timeout_milliseconds := 10000) into v_req;
  return jsonb_build_object('ok', true, 'mensagem_id', v_msg, 'request_id', v_req);
end;
$function$;

-- chamado pelo n8n (CBK · Equipe Notificar) depois do envio pela Evolution
create or replace function public.crm_registrar_envio(p_mensagem_id bigint, p_ok boolean, p_message_id text default null, p_erro text default null)
returns void
language plpgsql
set search_path to ''
as $function$
begin
  if p_mensagem_id is null then return; end if;
  update public.mensagens m
     set raw = coalesce(m.raw, '{}'::jsonb)
               || jsonb_build_object('envio', case when p_ok then 'enviada' else 'falhou' end)
               || case when p_ok then '{}'::jsonb else jsonb_build_object('erro', left(coalesce(p_erro, 'falha no envio'), 300)) end,
         message_id = case when p_ok and m.message_id is null and nullif(p_message_id, '') is not null
                            and not exists (select 1 from public.mensagens x where x.message_id = p_message_id)
                           then p_message_id else m.message_id end
   where m.id = p_mensagem_id and m.raw ->> 'origem' = 'crm'
     -- se o eco do WhatsApp já confirmou, uma falha atrasada não desfaz
     and not (not p_ok and m.raw ->> 'envio' = 'enviada');
end;
$function$;
revoke all on function public.crm_registrar_envio(bigint, boolean, text, text) from public, anon, authenticated;

-- eco do WhatsApp: também reconhece a mensagem que o CRM já gravou
do $$
declare
  d text := pg_get_functiondef('public.registrar_mensagem_entrada(text,text,boolean,text,text,text,text,text,jsonb)'::regprocedure);
  a1 constant text := $a$where m.conversa_id = v_conv.id and m.autor = 'bot' and m.direcao = 'out'$a$;
  b1 constant text := $a$where m.conversa_id = v_conv.id and m.direcao = 'out'
       and (m.autor = 'bot' or (m.autor = 'humano' and m.raw ->> 'origem' = 'crm' and m.message_id is null))$a$;
  a2 constant text := $a$update public.mensagens set message_id = p_message_id$a$;
  b2 constant text := $a$update public.mensagens set message_id = p_message_id,
             raw = case when raw ->> 'origem' = 'crm' then raw || '{"envio":"enviada"}'::jsonb else raw end$a$;
begin
  if position(b1 in d) > 0 then return; end if;
  if position(a1 in d) = 0 or position(a2 in d) = 0 then raise exception 'trecho do eco não encontrado'; end if;
  execute replace(replace(d, a1, b1), a2, b2);
end $$;

-- estado do envio na conversa aberta
do $$
declare
  d text := pg_get_functiondef('public.painel_conversa(uuid)'::regprocedure);
  a constant text := $a$jsonb_build_object('em', m.criado_em, 'autor', m.autor, 'tipo', m.tipo, 'texto', m.texto)$a$;
  b constant text := $a$jsonb_build_object('id', m.id, 'em', m.criado_em, 'autor', m.autor, 'tipo', m.tipo, 'texto', m.texto,
                                            'envio', m.raw ->> 'envio', 'erro_envio', m.raw ->> 'erro')$a$;
begin
  if position(b in d) > 0 then return; end if;
  if position(a in d) = 0 then raise exception 'trecho de painel_conversa não encontrado'; end if;
  execute replace(d, a, b);
end $$;

-- consulta leve para o CRM saber se a conversa aberta mudou (a cada 2 s)
create or replace function public.painel_conversa_versao(p_id uuid)
returns text
language plpgsql
stable security definer
set search_path to ''
as $function$
begin
  if not public.painel_autorizado() then raise exception 'acesso_negado' using errcode = '42501'; end if;
  return (select concat_ws('|', c.status, c.pausado_ate, c.bot_desativado,
                           (select max(m.id) from public.mensagens m where m.conversa_id = c.id),
                           (select string_agg(coalesce(u.raw ->> 'envio', ''), ',' order by u.id)
                              from (select m.id, m.raw from public.mensagens m where m.conversa_id = c.id order by m.id desc limit 5) u),
                           (select count(*) from public.handoffs h where h.conversa_id = c.id and h.resolvido_em is null))
            from public.conversas c where c.id = p_id);
end;
$function$;
revoke all on function public.painel_conversa_versao(uuid) from public, anon;
grant execute on function public.painel_conversa_versao(uuid) to authenticated;
