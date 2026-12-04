-- 04/12 (pedido do salão): a lista "Com a equipe" da Visão geral não dizia o motivo e virava uma
-- lista grande sem ordem. painel_com_equipe() devolve cada conversa com a equipe com: motivo da
-- transferência (ou "equipe assumiu"), resumo, se a cliente está esperando resposta (última
-- mensagem dela, não classificada como encerramento/propaganda) e há quanto tempo.
-- O CRM agrupa por motivo e põe quem espera há mais tempo no topo.

create or replace function public.painel_com_equipe()
returns jsonb
language plpgsql
stable security definer
set search_path to ''
as $function$
begin
  if not public.painel_autorizado() then raise exception 'acesso_negado' using errcode = '42501'; end if;
  return (select coalesce(jsonb_agg(x order by (x->>'esperando')::boolean desc, x->>'esperando_desde', x->>'ultima_em' desc), '[]'::jsonb) from (
    select jsonb_build_object(
             'id', c.id, 'nome', coalesce(nullif(c.nome, ''), c.push_name, 'Cliente'), 'telefone', c.telefone,
             'status', c.status, 'pausado_ate', c.pausado_ate,
             'motivo', h.motivo, 'resumo', h.resumo, 'transferida_em', h.criado_em,
             'ultima_autor', u.autor, 'ultima_em', u.criado_em, 'ultimo_texto', left(coalesce(u.texto, '[' || u.tipo || ']'), 120),
             'esperando', (u.autor = 'cliente' and not public.pendencia_dispensada(c.id)),
             'esperando_desde', case when u.autor = 'cliente' and not public.pendencia_dispensada(c.id)
                                     then (select min(m.criado_em) from public.mensagens m
                                            where m.conversa_id = c.id and m.autor = 'cliente'
                                              and m.id > coalesce((select max(r.id) from public.mensagens r
                                                                   where r.conversa_id = c.id and r.autor in ('humano', 'bot')), 0)) end) x
      from public.conversas c
      left join lateral (select h.motivo, h.resumo, h.criado_em from public.handoffs h
                          where h.conversa_id = c.id and h.resolvido_em is null order by h.id desc limit 1) h on true
      left join lateral (select m.autor, m.criado_em, m.texto, m.tipo from public.mensagens m
                          where m.conversa_id = c.id and m.autor in ('cliente', 'humano', 'bot')
                          order by m.id desc limit 1) u on true
     where c.status <> 'bot') q);
end;
$function$;
revoke all on function public.painel_com_equipe() from public, anon;
grant execute on function public.painel_com_equipe() to authenticated;
