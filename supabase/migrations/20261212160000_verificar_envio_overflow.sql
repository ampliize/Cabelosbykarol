-- verificar_envio: "integer out of range" quando a última mensagem do bot
-- na conversa tem mais de ~24,8 dias (milissegundos não cabem em integer).
-- Limita a diferença ao próprio intervalo antes de converter.
do $$
declare
  v_def text := pg_get_functiondef('public.verificar_envio(uuid)'::regprocedure);
  v_old text := '(extract(epoch from (clock_timestamp() - v_ultimo_out)) * 1000)::int';
  v_new text := 'least(extract(epoch from (clock_timestamp() - v_ultimo_out)) * 1000, v_intervalo)::int';
begin
  if position(v_new in v_def) > 0 then
    return;
  end if;
  if position(v_old in v_def) = 0 then
    raise exception 'trecho de verificar_envio não encontrado';
  end if;
  execute replace(v_def, v_old, v_new);
end $$;
