-- 02/12 (auditoria): a IA respondia no meio de atendimentos da equipe. Ex.: equipe demorou 6 min,
-- a IA reassumiu e inventou um preço; IA mandou propaganda no mesmo minuto em que a equipe atendia.
-- Nos últimos 30 dias a IA reassumiu 2.183 vezes após 5 min sem a equipe escrever e só respondeu
-- 37 (quase sempre atravessando a equipe).
--
-- 1) Equipe atendendo → a IA fica 2 h fora da conversa (antes 5 min). O botão "Devolver ao agente"
--    no CRM continua devolvendo na hora.
-- 2) Rede de segurança: cliente esperando resposta da equipe há 10 min (salão aberto) → aviso no
--    WhatsApp da recepção/coordenação (uma vez por mensagem pendente).
-- 3) (n8n) "Registrar execução" passa a calcular equipe_entrou e "Tem resposta?" não envia se a
--    equipe escreveu depois do lote da cliente.

update public.config_bot set valor = '120'::jsonb, atualizado_em = now() where chave = 'devolver_ao_bot_apos_minutos';
update public.config_bot set valor = '120'::jsonb, atualizado_em = now() where chave = 'minutos_tolerancia_resposta_humana';

insert into public.config_bot (chave, valor, descricao)
values ('minutos_alerta_cliente_esperando', '10'::jsonb,
        'Equipe atendendo e a cliente sem resposta há X min (salão aberto) → aviso para a equipe')
on conflict (chave) do nothing;

create or replace function public.alertar_cliente_esperando()
returns integer
language plpgsql
security definer
set search_path to ''
as $function$
declare
  c     record;
  v_n   integer := 0;
  v_min integer := coalesce((public.cfg('minutos_alerta_cliente_esperando'))::int, 10);
begin
  if not public.salao_aberto(now()) then return 0; end if;
  for c in
    select cv.id, u.id ult_id, u.criado_em ult_em
      from public.conversas cv
      cross join lateral (select m.id, m.autor, m.criado_em from public.mensagens m
                           where m.conversa_id = cv.id and m.autor in ('cliente', 'humano', 'bot')
                           order by m.id desc limit 1) u
     where cv.status = 'humano_assumiu' and not cv.bot_desativado
       and u.autor = 'cliente'
       and u.criado_em < now() - make_interval(mins => v_min)
       and u.criado_em > now() - interval '12 hours'
       and not exists (select 1 from public.handoffs h where h.conversa_id = cv.id and h.resolvido_em is null)
       and not exists (select 1 from public.notificacoes_equipe n
                        where n.conversa_id = cv.id and n.motivo = 'agenda' and n.tipo = 'problema_atendimento'
                          and n.resumo like 'CLIENTE ESPERANDO%' and n.criado_em > u.criado_em)
  loop
    continue when public.so_encerramento(c.id);
    perform public.encaminhar_seguro('problema_atendimento', c.id, 'agenda',
      'CLIENTE ESPERANDO: a cliente está sem resposta há ' || v_min
      || ' min. A IA não entra porque a equipe está atendendo esta conversa. Responda ou use "Devolver ao agente" no CRM.');
    v_n := v_n + 1;
  end loop;
  return v_n;
end;
$function$;

select cron.schedule('cbk-cliente-esperando', '* * * * *', $$select public.alertar_cliente_esperando()$$);
