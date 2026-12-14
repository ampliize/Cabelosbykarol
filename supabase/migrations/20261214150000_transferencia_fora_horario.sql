-- Transferência da IA com o salão fechado: a cliente recebe em ~1 min um aviso
-- de que a informação será verificada, em vez de esperar 20 min por uma mensagem
-- que prometia resposta só no próximo expediente. Com o salão aberto nada muda.
-- Transferência por opt_out nunca recebe resposta automática.
do $$
declare
  v_def text := pg_get_functiondef('public.atender_cliente_sem_resposta()'::regprocedure);
  v_marca text := 'h.motivo handoff_motivo';
  t text[][] := array[
    array['select h.id from public.handoffs h',
          'select h.id, h.motivo from public.handoffs h'],
    array['h.id handoff_id, p.desde',
          'h.id handoff_id, h.motivo handoff_motivo, p.desde'],
    array['and p.desde < now() - make_interval(mins => v_min)',
          'and p.desde < now() - make_interval(mins => case when h.id is not null and not public.salao_aberto(now()) then 1 else v_min end)'],
    array['if c.handoff_id is not null then',
          'if c.handoff_id is not null then' || chr(10) || '      continue when c.handoff_motivo = ''opt_out'';']
  ];
  i int;
begin
  if position(v_marca in v_def) = 0 then
    for i in 1 .. array_length(t, 1) loop
      if position(t[i][1] in v_def) = 0 then
        raise exception 'trecho % de atender_cliente_sem_resposta não encontrado', i;
      end if;
      v_def := replace(v_def, t[i][1], t[i][2]);
    end loop;
    execute v_def;
  end if;
end $$;

update public.config_bot
   set valor = jsonb_set(valor, '{fechado}',
         to_jsonb('Só um minutinho que vou verificar com a equipe e já te retorno, tá? Obrigada pela paciência 💕'::text)),
       atualizado_em = now()
 where chave = 'resposta_padrao_equipe';
