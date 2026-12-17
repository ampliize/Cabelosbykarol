-- Intervalo sem horário na grade do Belasis (ex.: almoço da profissional das 12h às 13h30)
-- era tratado como livre por belasis_profissional_livre; o Belasis recusava o lançamento
-- com "Profissional com conflito de horário". Agora todo minuto do pedido precisa estar
-- dentro de algum horário da grade (mesma regra que belasis_agenda_aberta já usa).
do $$
declare
  v_def text := pg_get_functiondef('public.belasis_profissional_livre(integer,date,time,integer)'::regprocedure);
  v_marca text := 'minutos as (';
  a1 text := '  conflito as (';
  b1 text := '  minutos as (select (p_ini + make_interval(mins => m))::time t from generate_series(0, greatest(p_dur, 15) - 1, 5) m),' || chr(10) || '  conflito as (';
  a2 text := '    else exists (select 1 from g, pedido where g.ini <= pedido.ini)';
  b2 text := '    when exists (select 1 from minutos where not exists (select 1 from g, passo where g.ini <= minutos.t and minutos.t < g.ini + passo.p)) then false' || chr(10) || a2;
begin
  if position(v_marca in v_def) > 0 then return; end if;
  if position(a1 in v_def) = 0 or position(a2 in v_def) = 0 then
    raise exception 'trecho de belasis_profissional_livre não encontrado';
  end if;
  execute replace(replace(v_def, a1, b1), a2, b2);
end $$;
