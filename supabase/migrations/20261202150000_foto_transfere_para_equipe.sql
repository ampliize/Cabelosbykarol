-- 02/12 (pedido do salão): "sempre que o cliente mandar uma foto, pare o atendimento e notifique a
-- equipe". triagem_documento roda antes da IA (nó "Carregar contexto"); com foto no lote da cliente
-- abre transferência silenciosa (orcamento_visual) e a IA não responde. Como toda transferência,
-- a conversa só volta para a IA pelo botão "Devolver ao agente" no CRM.
-- Ordem: documento > texto de pagamento > equipe tratando pix > foto.

create or replace function public.triagem_documento(p_conversa_id uuid)
returns boolean
language plpgsql
set search_path to ''
as $function$
declare
  m         record;
  v_docs    text := null;
  v_lote    text := '';
  v_motivo  text := null;
  v_tipo_h  text := 'fora_escopo';
  v_midia   boolean := false;
  v_fotos   integer := 0;
  c_pag     constant text := '(pix|comprovante|\msinal\M|\mentrada\M|transferi|transfer[eê]ncia|dep[oó]sit|chave)';
begin
  for m in select autor, tipo, texto from public.mensagens where conversa_id = p_conversa_id order by id desc limit 15 loop
    exit when m.autor <> 'cliente';
    v_midia := v_midia or m.tipo in ('image', 'document');
    if m.tipo = 'image' then v_fotos := v_fotos + 1; end if;
    if m.tipo = 'document' then v_docs := concat_ws(', ', v_docs, coalesce(nullif(m.texto, ''), 'arquivo')); end if;
    v_lote := coalesce(m.texto, '') || ' ' || v_lote;
  end loop;

  if v_docs is not null then
    v_motivo := 'A cliente enviou documento (' || left(v_docs, 200) || '). Pode ser comprovante de pagamento: conferir e responder.';
  elsif lower(v_lote) ~ c_pag then
    v_motivo := 'Assunto de pagamento (pix/sinal/comprovante). A cliente escreveu: "' || left(btrim(v_lote), 220) || '"';
  elsif exists (select 1 from public.mensagens h
                 where h.conversa_id = p_conversa_id and h.autor = 'humano' and h.criado_em > now() - interval '6 hours'
                   and h.criado_em > coalesce((select max(x.resolvido_em) from public.handoffs x where x.conversa_id = p_conversa_id), '-infinity')
                   and lower(coalesce(h.texto, '')) ~ '(pix|chave|comprovante|\msinal\M|\mentrada\M)')
        and (btrim(v_lote) <> '' or v_midia) then
    v_motivo := 'A equipe está tratando pagamento com a cliente (pix/sinal). Ela respondeu: "' || left(btrim(v_lote), 220) || '"';
  elsif v_fotos > 0 then
    v_tipo_h := 'orcamento_visual';
    v_motivo := 'A cliente enviou ' || case when v_fotos = 1 then 'uma foto' else v_fotos || ' fotos' end
                || coalesce(nullif(' com o texto: "' || left(btrim(v_lote), 200) || '"', ' com o texto: ""'), '')
                || '. Veja a foto no WhatsApp e responda.';
  end if;

  if v_motivo is null then return false; end if;
  if exists (select 1 from public.handoffs where conversa_id = p_conversa_id and resolvido_em is null) then return true; end if;
  perform public.iniciar_handoff(p_conversa_id, v_tipo_h, v_motivo);
  return true;
end;
$function$;
