-- 03/12 (pedido): só ampliize@gmail.com vê faturamento e números do salão no CRM.
-- Feito no banco (não só na tela):
-- * dashboard_ranking (faturamento, ticket, atendimentos por profissional): bloqueado para os demais.
-- * dashboard_belasis (Indicadores do salão): os demais recebem só a lista de pré-agendamentos da IA,
--   que a equipe usa para lançar/conferir no Belasis.
-- * dashboard_agenda e painel_funil: os demais recebem sem valores (preço, faturamento).
-- As funções originais viram *_completo, sem permissão para os logins; as novas, com o mesmo nome,
-- filtram pelo e-mail do login.

insert into public.config_bot (chave, valor, descricao)
values ('painel_acesso_financeiro', '["ampliize@gmail.com"]'::jsonb, 'E-mails que veem faturamento e números do salão no CRM')
on conflict (chave) do nothing;

create or replace function public.painel_financeiro()
returns boolean
language sql
stable security definer
set search_path to ''
as $function$
  select coalesce(auth.jwt() ->> 'role', '') = 'service_role'
      or session_user in ('postgres', 'supabase_admin')
      or coalesce(public.cfg('painel_acesso_financeiro'), '[]'::jsonb) ? lower(coalesce(auth.jwt() ->> 'email', ''));
$function$;

-- remove chaves de valor em qualquer nível do JSON
create or replace function public.jsonb_sem_valores(j jsonb)
returns jsonb
language plpgsql
immutable
set search_path to ''
as $function$
declare
  r jsonb; k text; v jsonb;
  c_chaves constant text[] := array['preco', 'faturamento', 'faturamento_previsto', 'faturamento_estimado', 'ticket_medio', 'gasto'];
begin
  if j is null then return null; end if;
  case jsonb_typeof(j)
  when 'object' then
    r := '{}'::jsonb;
    for k, v in select * from jsonb_each(j) loop
      continue when k = any (c_chaves);
      r := r || jsonb_build_object(k, public.jsonb_sem_valores(v));
    end loop;
    return r;
  when 'array' then
    return coalesce((select jsonb_agg(public.jsonb_sem_valores(e) order by o) from jsonb_array_elements(j) with ordinality t(e, o)), '[]'::jsonb);
  else
    return j;
  end case;
end;
$function$;

do $$
begin
  if to_regprocedure('public.dashboard_ranking_completo(date,date)') is null then
    alter function public.dashboard_ranking(date, date) rename to dashboard_ranking_completo;
  end if;
  if to_regprocedure('public.dashboard_belasis_completo(integer)') is null then
    alter function public.dashboard_belasis(integer) rename to dashboard_belasis_completo;
  end if;
  if to_regprocedure('public.dashboard_agenda_completo(date,date,integer,text)') is null then
    alter function public.dashboard_agenda(date, date, integer, text) rename to dashboard_agenda_completo;
  end if;
  if to_regprocedure('public.painel_funil_completo(integer)') is null then
    alter function public.painel_funil(integer) rename to painel_funil_completo;
  end if;
end $$;

revoke execute on function public.dashboard_ranking_completo(date, date) from public, anon, authenticated;
revoke execute on function public.dashboard_belasis_completo(integer) from public, anon, authenticated;
revoke execute on function public.dashboard_agenda_completo(date, date, integer, text) from public, anon, authenticated;
revoke execute on function public.painel_funil_completo(integer) from public, anon, authenticated;

create or replace function public.dashboard_ranking(p_ini date, p_fim date)
returns jsonb
language plpgsql
stable security definer
set search_path to ''
as $function$
begin
  if not public.painel_autorizado() then raise exception 'acesso_negado' using errcode = '42501'; end if;
  if not public.painel_financeiro() then raise exception 'acesso_restrito' using errcode = '42501'; end if;
  return public.dashboard_ranking_completo(p_ini, p_fim);
end;
$function$;

create or replace function public.dashboard_belasis(p_dias integer default 30)
returns jsonb
language plpgsql
stable security definer
set search_path to ''
as $function$
declare r jsonb;
begin
  r := public.dashboard_belasis_completo(p_dias);
  if public.painel_financeiro() then return r; end if;
  return jsonb_build_object('restrito', true,
                            'sincronizado_em', r -> 'sincronizado_em',
                            'fila_pendente', r -> 'fila_pendente',
                            'pre_agendamentos', public.jsonb_sem_valores(r -> 'pre_agendamentos'));
end;
$function$;

create or replace function public.dashboard_agenda(p_ini date, p_fim date, p_profissional integer default null, p_status text default null)
returns jsonb
language plpgsql
stable security definer
set search_path to ''
as $function$
declare r jsonb;
begin
  r := public.dashboard_agenda_completo(p_ini, p_fim, p_profissional, p_status);
  if public.painel_financeiro() then return r; end if;
  return public.jsonb_sem_valores(r);
end;
$function$;

create or replace function public.painel_funil(p_dias integer default 7)
returns jsonb
language plpgsql
stable security definer
set search_path to ''
as $function$
declare r jsonb;
begin
  r := public.painel_funil_completo(p_dias);
  if public.painel_financeiro() then return r; end if;
  return public.jsonb_sem_valores(r);
end;
$function$;

create or replace function public.painel_meu_acesso()
returns jsonb
language sql
stable security definer
set search_path to ''
as $function$
  select jsonb_build_object('financeiro', public.painel_financeiro());
$function$;

revoke all on function public.dashboard_ranking(date, date) from public, anon;
revoke all on function public.dashboard_belasis(integer) from public, anon;
revoke all on function public.dashboard_agenda(date, date, integer, text) from public, anon;
revoke all on function public.painel_funil(integer) from public, anon;
revoke all on function public.painel_meu_acesso() from public, anon;
grant execute on function public.dashboard_ranking(date, date) to authenticated;
grant execute on function public.dashboard_belasis(integer) to authenticated;
grant execute on function public.dashboard_agenda(date, date, integer, text) to authenticated;
grant execute on function public.painel_funil(integer) to authenticated;
grant execute on function public.painel_meu_acesso() to authenticated;
