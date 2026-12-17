-- Etiquetas do WhatsApp Business e bolinha verde (não lida)
-- Regra do salão (17/12): a IA só atende conversas SEM etiqueta. A equipe coloca e tira
-- as etiquetas à mão; quando a etiqueta sai, a cliente volta para a IA.
-- Quando a IA passa a conversa para a equipe, a conversa fica marcada como não lida.

-- 1) Estado das etiquetas por conversa (alimentado pelo evento LABELS_ASSOCIATION da Evolution)
create table if not exists public.conversa_etiquetas (
  chat_jid   text not null,
  label_id   text not null,
  criado_em  timestamptz not null default now(),
  primary key (chat_jid, label_id)
);
alter table public.conversa_etiquetas enable row level security;

-- o WhatsApp pode identificar a conversa pelo LID em vez do número
alter table public.conversas add column if not exists whatsapp_lid text;
create index if not exists conversas_whatsapp_lid_idx on public.conversas (whatsapp_lid) where whatsapp_lid is not null;

create or replace function public.registrar_etiqueta(p_chat text, p_label text, p_tipo text)
returns jsonb
language plpgsql
security definer
set search_path to ''
as $$
begin
  if p_chat is null or p_label is null then
    return jsonb_build_object('ok', false, 'motivo', 'dados_incompletos');
  end if;
  if p_tipo = 'add' then
    insert into public.conversa_etiquetas (chat_jid, label_id) values (p_chat, p_label)
    on conflict do nothing;
  elsif p_tipo = 'remove' then
    delete from public.conversa_etiquetas where chat_jid = p_chat and label_id = p_label;
  else
    return jsonb_build_object('ok', false, 'motivo', 'tipo_desconhecido');
  end if;
  return jsonb_build_object('ok', true);
end;
$$;

create or replace function public.gravar_lid(p_telefone text, p_lid text)
returns boolean
language sql
security definer
set search_path to ''
as $$
  with u as (
    update public.conversas set whatsapp_lid = p_lid
     where p_lid like '%@lid' and telefone = p_telefone and whatsapp_lid is distinct from p_lid
    returning 1)
  select exists (select 1 from u);
$$;

create or replace function public.conversa_tem_etiqueta(p_conversa_id uuid)
returns boolean
language sql
stable
security definer
set search_path to ''
as $$
  select exists (
    select 1
      from public.conversas c
      join public.conversa_etiquetas e
        on e.chat_jid in (c.whatsapp_jid, c.whatsapp_lid, c.telefone || '@s.whatsapp.net')
     where c.id = p_conversa_id);
$$;

-- 2) Marcar como não lida: chama o n8n (CBK · WA Marcar não lida), que espera os envios e marca
insert into public.config_bot (chave, valor)
values ('n8n_webhook_nao_lida_url', to_jsonb('https://n8n-n8n.dgwpoe.easypanel.host/webhook/cbk-nao-lida-9t4w6z'::text))
on conflict (chave) do update set valor = excluded.valor;

create or replace function public.marcar_nao_lida(p_conversa_id uuid, p_esperar_s integer default 20)
returns boolean
language plpgsql
security definer
set search_path to ''
as $$
declare
  v_url    text := public.cfg('n8n_webhook_nao_lida_url') #>> '{}';
  v_secret text;
begin
  select decrypted_secret into v_secret from vault.decrypted_secrets where name = 'n8n_webhook_retomada_secret' limit 1;
  if v_url is null or v_secret is null or p_conversa_id is null then return false; end if;
  perform net.http_post(
    url     := v_url,
    body    := jsonb_build_object('conversa_id', p_conversa_id, 'esperar_s', coalesce(p_esperar_s, 20)),
    headers := jsonb_build_object('Content-Type', 'application/json', 'x-cbk-secret', v_secret),
    timeout_milliseconds := 10000);
  return true;
end;
$$;

-- 3) Ajustes nas funções existentes (patch no lugar, idempotente)
do $$
declare
  v_def text;
  a text; b text;
begin
  -- iniciar_handoff: depois de avisar a equipe, marca como não lida
  v_def := pg_get_functiondef('public.iniciar_handoff(uuid,text,text)'::regprocedure);
  if position('marcar_nao_lida' in v_def) = 0 then
    a := '  update public.handoffs set notificado_em = now() where id = v_handoff_id;';
    if position(a in v_def) = 0 then raise exception 'trecho de iniciar_handoff não encontrado'; end if;
    b := a || chr(10) || '  perform public.marcar_nao_lida(p_conversa_id, 20);';
    execute replace(v_def, a, b);
  end if;

  -- enviar_resposta_padrao: não envia para conversa com etiqueta; depois do envio, marca de novo como não lida
  v_def := pg_get_functiondef('public.enviar_resposta_padrao(uuid,bigint)'::regprocedure);
  if position('conversa_tem_etiqueta' in v_def) = 0 then
    a := '  if c.id is null or c.bot_desativado then return false; end if;';
    if position(a in v_def) = 0 or position('    timeout_milliseconds := 10000);' in v_def) = 0 then
      raise exception 'trecho de enviar_resposta_padrao não encontrado';
    end if;
    b := a || chr(10) || '  if public.conversa_tem_etiqueta(c.id) then return false; end if;';
    v_def := replace(v_def, a, b);
    a := '    timeout_milliseconds := 10000);';
    b := a || chr(10) || '  perform public.marcar_nao_lida(c.id, 30);';
    execute replace(v_def, a, b);
  end if;

  -- verificar_envio: a IA não envia nada em conversa com etiqueta
  v_def := pg_get_functiondef('public.verificar_envio(uuid)'::regprocedure);
  if position('conversa_tem_etiqueta' in v_def) = 0 then
    a := 'if v_conv.status <> ''bot'' then';
    if position(a in v_def) = 0 then raise exception 'trecho de verificar_envio não encontrado'; end if;
    b := 'if public.conversa_tem_etiqueta(p_conversa_id) then' || chr(10)
      || '    return jsonb_build_object(''permitido'', false, ''motivo'', ''conversa_com_etiqueta'');' || chr(10)
      || '  end if;' || chr(10) || chr(10) || '  ' || a;
    execute replace(v_def, a, b);
  end if;
end $$;
