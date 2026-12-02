-- 02/12 (auditoria): a IA respondia em conversas internas e a foto de comprovante.
-- 1) Config `numeros_internos`: telefones de quem trabalha no salão (identificados pelo conteúdo das
--    conversas: Karol, Adley, manicure Jessica). A mensagem fica registrada no CRM, mas a IA ignora.
--    Os telefones são lidos das conversas (não ficam neste arquivo).
-- 2) triagem_documento: depois que a equipe manda chave pix / pede sinal, uma FOTO da cliente
--    (comprovante) também vai para a equipe; antes só texto e documento eram considerados.

insert into public.config_bot (chave, valor, descricao)
select 'numeros_internos', coalesce(jsonb_agg(distinct c.telefone), '[]'::jsonb),
       'Telefones da equipe/salão: mensagens registradas, a IA não responde'
  from public.conversas c
 where left(c.id::text, 8) in ('4547248c', '0660ce5d', '6e89883b')
on conflict (chave) do update set valor = (select jsonb_agg(distinct v) from jsonb_array_elements(public.config_bot.valor || excluded.valor) v),
                                  descricao = excluded.descricao, atualizado_em = now();

do $$
declare d text;
begin
  d := pg_get_functiondef('public.registrar_mensagem_entrada(text,text,boolean,text,text,text,text,text,jsonb)'::regprocedure);
  if position('numero_interno' in d) = 0 then
    d := replace(d,
$x$  if not coalesce((public.cfg('bot_ativo'))::boolean, false) then
    v_resultado := jsonb_build_object('acao', 'ignorar', 'motivo', 'bot_desligado');$x$,
$x$  if coalesce(public.cfg('numeros_internos'), '[]'::jsonb) ? v_tel then
    v_resultado := jsonb_build_object('acao', 'ignorar', 'motivo', 'numero_interno');
  elsif not coalesce((public.cfg('bot_ativo'))::boolean, false) then
    v_resultado := jsonb_build_object('acao', 'ignorar', 'motivo', 'bot_desligado');$x$);
    if position('numero_interno' in d) = 0 then raise exception 'registrar_mensagem_entrada: trecho não encontrado'; end if;
    execute d;
  end if;

  d := pg_get_functiondef('public.triagem_documento(uuid)'::regprocedure);
  if position('v_midia' in d) = 0 then
    d := replace(d, $x$  v_motivo text := null;$x$, $x$  v_motivo text := null;
  v_midia  boolean := false;$x$);
    d := replace(d, $x$    if m.tipo = 'document' then$x$, $x$    v_midia := v_midia or m.tipo in ('image', 'document');
    if m.tipo = 'document' then$x$);
    d := replace(d, $x$        and btrim(v_lote) <> '' then$x$, $x$        and (btrim(v_lote) <> '' or v_midia) then$x$);
    if (length(d) - length(replace(d, 'v_midia', ''))) / 7 <> 4 then raise exception 'triagem_documento: trechos não encontrados'; end if;
    execute d;
  end if;
end $$;
