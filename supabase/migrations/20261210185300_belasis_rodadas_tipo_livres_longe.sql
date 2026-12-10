-- Correção da migração agenda_dia_nao_carregado: a tabela de rodadas recusava o tipo 'livres_longe'
-- (a carga do 17º ao 45º dia falhava, inclusive pelo cron belasis-livres-longe).
alter table public.belasis_rodadas drop constraint belasis_rodadas_tipo_check;
alter table public.belasis_rodadas add constraint belasis_rodadas_tipo_check
  check (tipo = any (array['completa', 'catalogo', 'agenda', 'agora', 'clientes', 'livres', 'livres_longe']));
