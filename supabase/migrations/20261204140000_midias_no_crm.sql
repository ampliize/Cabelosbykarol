-- 04/12 (pedido do salão): ver, ouvir e baixar no CRM as fotos, áudios, figurinhas, vídeos e
-- documentos que a cliente manda, sem precisar abrir o WhatsApp.
-- Antes o sistema não guardava o arquivo (só o tipo da mensagem). Agora:
-- * o n8n (CBK · WA Entrada) pega o arquivo que chega junto com a mensagem e manda para a Edge
--   Function cbk-midia, que grava no bucket privado "midias" e preenche mensagens.media_path;
-- * o CRM abre o arquivo por link temporário (só logins autorizados no painel);
-- * guarda por 1 ano: todo dia a cbk-midia apaga o que passou de 365 dias.

alter table public.mensagens add column if not exists media_path text;
alter table public.mensagens add column if not exists media_mime text;
alter table public.mensagens add column if not exists media_bytes integer;

insert into storage.buckets (id, name, public, file_size_limit)
values ('midias', 'midias', false, 52428800)
on conflict (id) do nothing;

create policy "midias: painel le" on storage.objects for select to authenticated
  using (bucket_id = 'midias' and public.painel_autorizado());

insert into public.config_bot (chave, valor, descricao)
values ('midias_dias_guardar', '365'::jsonb, 'Dias que fotos/áudios/vídeos/documentos das clientes ficam guardados para o CRM')
on conflict (chave) do nothing;

-- chamado pela Edge Function depois de gravar o arquivo
create or replace function public.registrar_midia(p_mensagem_id bigint, p_path text, p_mime text, p_bytes integer)
returns void
language sql
set search_path to ''
as $function$
  update public.mensagens set media_path = p_path, media_mime = left(p_mime, 100), media_bytes = p_bytes
   where id = p_mensagem_id;
$function$;
revoke all on function public.registrar_midia(bigint, text, text, integer) from public, anon, authenticated;

-- a Edge Function precisa do id da conversa para montar a pasta
create or replace function public.midia_destino(p_mensagem_id bigint)
returns jsonb
language sql
stable
set search_path to ''
as $function$
  select jsonb_build_object('conversa_id', m.conversa_id, 'tipo', m.tipo, 'texto', m.texto)
    from public.mensagens m where m.id = p_mensagem_id;
$function$;
revoke all on function public.midia_destino(bigint) from public, anon, authenticated;

-- arquivos vencidos (para a limpeza diária)
create or replace function public.midias_vencidas(p_limite integer default 500)
returns table (mensagem_id bigint, media_path text)
language sql
stable
security definer
set search_path to ''
as $function$
  select m.id, m.media_path from public.mensagens m
   where m.media_path is not null
     and m.criado_em < now() - make_interval(days => coalesce((public.cfg('midias_dias_guardar'))::int, 365))
   order by m.id limit p_limite;
$function$;
revoke all on function public.midias_vencidas(integer) from public, anon, authenticated;

create or replace function public.midias_marcar_apagadas(p_ids bigint[])
returns void
language sql
set search_path to ''
as $function$
  update public.mensagens set media_path = null where id = any (p_ids);
$function$;
revoke all on function public.midias_marcar_apagadas(bigint[]) from public, anon, authenticated;

-- painel_conversa devolve o arquivo de cada mensagem
do $$
declare
  d text := pg_get_functiondef('public.painel_conversa(uuid)'::regprocedure);
  a constant text := $a$'envio', m.raw ->> 'envio', 'erro_envio', m.raw ->> 'erro')$a$;
  b constant text := $a$'envio', m.raw ->> 'envio', 'erro_envio', m.raw ->> 'erro',
                                            'media_path', m.media_path, 'media_mime', m.media_mime)$a$;
begin
  if position(b in d) > 0 then return; end if;
  if position(a in d) = 0 then raise exception 'trecho de painel_conversa não encontrado'; end if;
  execute replace(d, a, b);
end $$;

-- limpeza diária (03:30 de Maceió = 06:30 UTC)
select cron.schedule('cbk-midias-limpeza', '30 6 * * *', $$
  select net.http_post(
    url := 'https://cuofrppbluatjniserio.supabase.co/functions/v1/cbk-midia',
    body := '{"acao":"limpar"}'::jsonb,
    headers := jsonb_build_object('Content-Type', 'application/json', 'x-cbk-secret',
               (select decrypted_secret from vault.decrypted_secrets where name = 'n8n_webhook_retomada_secret' limit 1)),
    timeout_milliseconds := 60000)
$$);

-- a Edge Function usa o service_role
grant execute on function public.registrar_midia(bigint, text, text, integer) to service_role;
grant execute on function public.midia_destino(bigint) to service_role;
grant execute on function public.midias_vencidas(integer) to service_role;
grant execute on function public.midias_marcar_apagadas(bigint[]) to service_role;
