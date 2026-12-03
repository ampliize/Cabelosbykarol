-- 03/12 (alerta "Registrar entrada — statement timeout"): o banco travou entre 19:55 e 20:05 UTC.
-- Causa: a sincronização com o Belasis regravava TODAS as linhas a cada leitura, mesmo sem mudança
-- (agendamentos: 8 mil linhas e 7 milhões de regravações; clientes: 4 mil linhas e 4,5 milhões),
-- gerando ~40 MB de WAL a cada 5 min e esgotando o disco/IO. Além disso, a fila (263 mil linhas)
-- era lida inteira sem índice várias vezes por minuto (belasis_proximos e belasis_finalizar_rodadas).
--
-- 1) Os upserts só regravam a linha quando algo mudou (IS DISTINCT FROM).
-- 2) Como "atualizado_em" deixava de marcar "visto nesta rodada", a rodada passa a saber o que foi
--    visto pelas próprias respostas guardadas na fila (serviços/profissionais já guardavam; agenda
--    passa a guardar só a lista de ids). Sem a lista completa, não desativa/remove nada.
-- 3) Índices para a fila e as rodadas.
-- 4) "sincronizado_em" do CRM vem da última rodada de agenda concluída.

create index if not exists belasis_fila_rodada_idx on public.belasis_fila (split_part(chave, '#', 2));
create index if not exists belasis_fila_processando_idx on public.belasis_fila (id) where estado = 'processando';
create index if not exists belasis_rodadas_abertas_idx on public.belasis_rodadas (iniciada_em) where finalizada_em is null;
create index if not exists belasis_rodadas_finalizada_idx on public.belasis_rodadas (finalizada_em desc);

-- 1) e 2) belasis_registrar_resposta: guarda ids da agenda; upserts só quando mudou
do $$
declare
  d text := pg_get_functiondef('public.belasis_registrar_resposta(bigint,integer,jsonb,text)'::regprocedure);
  procedure_par text[][] := array[
    array[$a$resposta = case when chave like 'servicos:%' or chave like 'profissionais:%' or chave like 'raw:%' then p_resposta else null end$a$,
          $a$resposta = case when chave like 'servicos:%' or chave like 'profissionais:%' or chave like 'raw:%' then p_resposta
                           when chave like 'agenda:%' and p_status between 200 and 299 then
                             (select coalesce(jsonb_agg(x->'id'), '[]'::jsonb)
                                from jsonb_array_elements(case when jsonb_typeof(p_resposta) = 'array' then p_resposta
                                                               else coalesce(p_resposta->'data', '[]'::jsonb) end) x
                               where x ? 'id')
                           else null end$a$],
    array[$a$group_id = excluded.group_id, favorito = excluded.favorito, atualizado_em = now();$a$,
          $a$group_id = excluded.group_id, favorito = excluded.favorito, atualizado_em = now()
     where (s.descricao, s.preco_cents, s.duracao_min, s.ativo, s.online, s.group_id, s.favorito)
           is distinct from (excluded.descricao, excluded.preco_cents, excluded.duracao_min, excluded.ativo,
                             excluded.online, excluded.group_id, excluded.favorito);$a$],
    array[$a$on conflict (id) do update set nome = excluded.nome, ativo = excluded.ativo, atualizado_em = now();$a$,
          $a$on conflict (id) do update set nome = excluded.nome, ativo = excluded.ativo, atualizado_em = now()
     where (g.nome, g.ativo) is distinct from (excluded.nome, excluded.ativo);$a$],
    array[$a$profissao = excluded.profissao, ativo = excluded.ativo, atualizado_em = now();$a$,
          $a$profissao = excluded.profissao, ativo = excluded.ativo, atualizado_em = now()
     where (p.nome, p.apelido_belasis, p.profissao, p.ativo)
           is distinct from (excluded.nome, excluded.apelido_belasis, excluded.profissao, excluded.ativo);$a$],
    array[$a$where profissional_id = split_part(v_base, ':', 2)::int and pg = 1;$a$,
          $a$where profissional_id = split_part(v_base, ':', 2)::int and pg = 1 and ativo
       and servico_id not in (select (x->>'id')::int from jsonb_array_elements(dados) x where x ? 'id');$a$],
    array[$a$on conflict (profissional_id, servico_id) do update set ativo = true, atualizado_em = now();$a$,
          $a$on conflict (profissional_id, servico_id) do update set ativo = true, atualizado_em = now() where not v.ativo;$a$],
    array[$a$aniversario = excluded.aniversario, ativo = excluded.ativo, atualizado_em = now();$a$,
          $a$aniversario = excluded.aniversario, ativo = excluded.ativo, atualizado_em = now()
     where (c.primeiro_nome, c.telefones, c.aniversario, c.ativo)
           is distinct from (excluded.primeiro_nome, excluded.telefones, excluded.aniversario, excluded.ativo);$a$],
    array[$a$observacao = excluded.observacao, itens = excluded.itens, atualizado_em = now();$a$,
          $a$observacao = excluded.observacao, itens = excluded.itens, atualizado_em = now()
     where (a.cliente_id, a.data, a.status, a.observacao, a.itens)
           is distinct from (excluded.cliente_id, excluded.data, excluded.status, excluded.observacao, excluded.itens);$a$]];
  i int;
begin
  if d like '%is distinct from (excluded.cliente_id%' then return; end if;  -- já aplicado
  for i in 1 .. array_length(procedure_par, 1) loop
    if position(procedure_par[i][1] in d) = 0 then
      raise exception 'trecho % não encontrado em belasis_registrar_resposta', i;
    end if;
    d := replace(d, procedure_par[i][1], procedure_par[i][2]);
  end loop;
  execute d;
end $$;

-- 2) e 3) belasis_finalizar_rodadas: usa o índice da rodada e os ids vistos nas respostas
create or replace function public.belasis_finalizar_rodadas()
returns integer
language plpgsql
set search_path to ''
as $function$
declare
  r       public.belasis_rodadas;
  n       integer := 0;
  v_ok    boolean;
  v_res   jsonb;
  c       integer;
begin
  for r in select * from public.belasis_rodadas where finalizada_em is null order by iniciada_em loop
    continue when exists (select 1 from public.belasis_fila
                           where split_part(chave, '#', 2) = r.sufixo and estado in ('pendente', 'processando'));
    v_res := '{}';

    -- serviços: desativa os que não vieram em nenhuma página desta rodada
    select bool_and(estado = 'ok' and resposta is not null) into v_ok from public.belasis_fila
     where split_part(chave, '#', 2) = r.sufixo and chave like 'servicos:%';
    if coalesce(v_ok, false) then
      update public.belasis_servicos s set ativo = false, atualizado_em = now()
       where s.ativo and s.atualizado_em < r.iniciada_em
         and not exists (select 1 from public.belasis_fila f
                           cross join lateral jsonb_array_elements(case when jsonb_typeof(f.resposta) = 'array' then f.resposta
                                                                         else coalesce(f.resposta->'data', '[]'::jsonb) end) x
                          where split_part(f.chave, '#', 2) = r.sufixo and f.chave like 'servicos:%'
                            and (x->>'id')::int = s.id);
      get diagnostics c = row_count; v_res := v_res || jsonb_build_object('servicos_desativados', c);
    end if;

    -- profissionais
    select bool_and(estado = 'ok' and resposta is not null) into v_ok from public.belasis_fila
     where split_part(chave, '#', 2) = r.sufixo and chave like 'profissionais:%';
    if coalesce(v_ok, false) then
      update public.belasis_profissionais p set ativo = false, atualizado_em = now()
       where p.ativo and p.atualizado_em < r.iniciada_em
         and not exists (select 1 from public.belasis_fila f
                           cross join lateral jsonb_array_elements(case when jsonb_typeof(f.resposta) = 'array' then f.resposta
                                                                         else coalesce(f.resposta->'data', '[]'::jsonb) end) x
                          where split_part(f.chave, '#', 2) = r.sufixo and f.chave like 'profissionais:%'
                            and (x->>'id')::int = p.id);
      get diagnostics c = row_count; v_res := v_res || jsonb_build_object('profissionais_desativadas', c);
    end if;

    -- agenda: remove da janela só o que não veio em nenhuma página (lista de ids guardada na fila)
    select bool_and(estado = 'ok' and jsonb_typeof(resposta) = 'array') into v_ok from public.belasis_fila
     where split_part(chave, '#', 2) = r.sufixo and chave like 'agenda:%';
    if coalesce(v_ok, false) and r.janela_ini is not null then
      update public.belasis_agendamentos a set status = 'removido', atualizado_em = now()
       where a.data between r.janela_ini and r.janela_fim and a.status <> 'removido' and a.atualizado_em < r.iniciada_em
         and not exists (select 1 from public.belasis_fila f
                           cross join lateral jsonb_array_elements(f.resposta) x
                          where split_part(f.chave, '#', 2) = r.sufixo and f.chave like 'agenda:%'
                            and (x #>> '{}')::int = a.id);
      get diagnostics c = row_count; v_res := v_res || jsonb_build_object('agendamentos_removidos', c);
    end if;

    v_res := v_res || jsonb_build_object(
      'leituras', (select count(*) from public.belasis_fila where split_part(chave, '#', 2) = r.sufixo),
      'erros', (select count(*) from public.belasis_fila where split_part(chave, '#', 2) = r.sufixo and estado = 'erro'));
    update public.belasis_rodadas set finalizada_em = now(), resumo = v_res where sufixo = r.sufixo;
    update public.belasis_fila set resposta = null where split_part(chave, '#', 2) = r.sufixo and resposta is not null;
    n := n + 1;
  end loop;
  return n;
end;
$function$;

-- 4) "sincronizado_em" = última rodada de agenda concluída (as linhas sem mudança não são mais regravadas)
do $$
declare
  f oid;
  d text;
  c_old constant text := '(select max(atualizado_em) from public.belasis_agendamentos)';
  c_new constant text := '(select max(finalizada_em) from public.belasis_rodadas where tipo in (''agenda'', ''agora'', ''completa''))';
begin
  for f in select p.oid from pg_proc p join pg_namespace n on n.oid = p.pronamespace
            where n.nspname = 'public' and p.prokind = 'f'
              and p.proname in ('dashboard_belasis_completo', 'dashboard_agenda_completo', 'agenda_atual_cliente') loop
    d := pg_get_functiondef(f);
    if position(c_old in d) > 0 then
      execute replace(d, c_old, c_new);
    end if;
  end loop;
end $$;
