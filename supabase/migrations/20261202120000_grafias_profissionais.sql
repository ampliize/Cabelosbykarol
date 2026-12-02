-- 02/12 (auditoria das respostas da IA): o agente não reconhecia como as clientes chamam algumas
-- profissionais. Ex.: "manutenção com a Carol" → "a Carol não aparece como profissional pra esse
-- serviço". Nova config `grafias_profissionais` (grafia da cliente → nome curto usado no salão),
-- aplicada antes da busca em belasis_resolver_profissional.

insert into public.config_bot (chave, valor, descricao)
values ('grafias_profissionais',
        '{"carol":"karol","carolzinha":"karol","ely":"eli","elly":"eli","larissa":"lari","lary":"lari","larisa":"lari","adler":"adley","adlai":"adley","adely":"adley","adelie":"adley","adly":"adley"}'::jsonb,
        'Como as clientes escrevem/falam o nome da profissional → nome curto no salão (minúsculas, sem acento)')
on conflict (chave) do update set valor = excluded.valor, descricao = excluded.descricao, atualizado_em = now();

create or replace function public.belasis_resolver_profissional(p_nome text)
returns integer
language sql
stable
set search_path to ''
as $function$
  with n0 as (select lower(extensions.unaccent(btrim(coalesce(p_nome, '')))) v),
       n as (select coalesce(public.cfg('grafias_profissionais') ->> n0.v, n0.v) v from n0)
  select p.id
    from public.belasis_profissionais p, n
   where p.ativo and n.v <> '' and p.nome <> 'Ateliê'
     and (lower(extensions.unaccent(public.belasis_nome_curto(p.apelido, p.apelido_belasis, p.nome))) = n.v
          or lower(extensions.unaccent(coalesce(p.apelido, ''))) = n.v
          or lower(extensions.unaccent(split_part(p.nome, ' ', 1))) = n.v
          or lower(extensions.unaccent(public.belasis_nome_curto(p.apelido, p.apelido_belasis, p.nome))) like n.v || '%')
   order by (lower(extensions.unaccent(public.belasis_nome_curto(p.apelido, p.apelido_belasis, p.nome))) = n.v) desc, p.id
   limit 1;
$function$;
