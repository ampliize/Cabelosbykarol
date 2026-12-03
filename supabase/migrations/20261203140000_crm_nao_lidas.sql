-- 03/12 (pedido do salão): no CRM, mostrar as conversas com mensagens não lidas (como a bolinha
-- verde do WhatsApp).
-- Não lida = mensagem da cliente que chegou depois da última resposta (equipe ou IA) e depois da
-- última vez que alguém abriu a conversa no CRM (conversas.lida_em).
-- Ao criar a coluna, todas as conversas existentes começam como lidas (para não acender o histórico).

alter table public.conversas add column if not exists lida_em timestamptz;
update public.conversas set lida_em = now() where lida_em is null;

create or replace function public.conversa_nao_lidas(p_conversa_id uuid, p_lida_em timestamptz)
returns integer
language sql
stable
set search_path to ''
as $function$
  select count(*)::int
    from public.mensagens m
   where m.conversa_id = p_conversa_id and m.autor = 'cliente'
     and m.criado_em > coalesce(p_lida_em, '-infinity')
     and m.criado_em > coalesce((select max(r.criado_em) from public.mensagens r
                                  where r.conversa_id = p_conversa_id and r.autor in ('humano', 'bot')), '-infinity');
$function$;

create or replace function public.painel_marcar_lida(p_id uuid)
returns void
language plpgsql
security definer
set search_path to ''
as $function$
begin
  if not public.painel_autorizado() then raise exception 'acesso_negado' using errcode = '42501'; end if;
  update public.conversas set lida_em = now() where id = p_id;
end;
$function$;
revoke all on function public.painel_marcar_lida(uuid) from public, anon;
grant execute on function public.painel_marcar_lida(uuid) to authenticated;

create or replace function public.painel_conversas(p_filtro text default 'todas', p_busca text default null)
returns jsonb
language plpgsql
stable security definer
set search_path to ''
as $function$
begin
  if not public.painel_autorizado() then raise exception 'acesso_negado' using errcode = '42501'; end if;
  return (select coalesce(jsonb_agg(x order by x->>'ultima_msg_em' desc), '[]') from (
    select jsonb_build_object(
             'id', c.id, 'nome', coalesce(nullif(c.nome, ''), c.push_name, 'Cliente'), 'telefone', c.telefone,
             'status', c.status, 'pausado_ate', c.pausado_ate, 'bot_desativado', c.bot_desativado,
             'ultima_msg_em', c.ultima_msg_em, 'ultima_msg_cliente_em', c.ultima_msg_cliente_em,
             'nao_lidas', public.conversa_nao_lidas(c.id, c.lida_em),
             'ultimo_texto', (select left(coalesce(m.texto, '[' || m.tipo || ']'), 90) from public.mensagens m
                               where m.conversa_id = c.id order by m.id desc limit 1),
             'ultimo_autor', (select m.autor from public.mensagens m where m.conversa_id = c.id order by m.id desc limit 1),
             'handoff', (select jsonb_build_object('motivo', h.motivo, 'resumo', h.resumo, 'criado_em', h.criado_em)
                           from public.handoffs h where h.conversa_id = c.id and h.resolvido_em is null order by h.id desc limit 1),
             'pre_agendamentos', (select count(*) from public.pre_agendamentos p
                                   where p.conversa_id = c.id and p.estado <> 'cancelado' and p.data >= current_date)) x
      from public.conversas c
     where (p_filtro = 'todas'
            or (p_filtro = 'equipe' and c.status <> 'bot')
            or (p_filtro = 'aguardando' and c.status = 'aguardando_humano')
            or (p_filtro = 'nao_lidas' and public.conversa_nao_lidas(c.id, c.lida_em) > 0))
       and (nullif(btrim(coalesce(p_busca, '')), '') is null
            or c.telefone like '%' || regexp_replace(p_busca, '\D', '', 'g') || '%' and regexp_replace(p_busca, '\D', '', 'g') <> ''
            or coalesce(c.nome, c.push_name, '') ilike '%' || btrim(p_busca) || '%')
     order by c.ultima_msg_em desc nulls last
     limit 100) q);
end;
$function$;

-- total para o título da aba
create or replace function public.painel_total_nao_lidas()
returns integer
language plpgsql
stable security definer
set search_path to ''
as $function$
begin
  if not public.painel_autorizado() then raise exception 'acesso_negado' using errcode = '42501'; end if;
  return (select count(*)::int from public.conversas c
           where c.ultima_msg_cliente_em > now() - interval '30 days'
             and public.conversa_nao_lidas(c.id, c.lida_em) > 0);
end;
$function$;
revoke all on function public.painel_total_nao_lidas() from public, anon;
grant execute on function public.painel_total_nao_lidas() to authenticated;
