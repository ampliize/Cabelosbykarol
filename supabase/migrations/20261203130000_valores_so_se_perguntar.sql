-- 03/12 (pedido do salão): a IA nunca fala valores, a não ser que a cliente pergunte.
-- Exceções mantidas a pedido do salão: o texto oficial do mega hair (id 57, com "a partir de
-- R$ 2.500") e o aviso da taxa de R$ 70 ao retirar num dia e aplicar em outro (id 65).
-- Nas respostas que misturam "se fazemos" com preço, a orientação diz para só passar o valor se
-- a cliente perguntou.

update public.kb_itens
   set resposta = resposta || ' ORIENTAÇÃO: só diga os valores se ela perguntou preço/valor/quanto custa; senão responda só se fazemos e como funciona.',
       atualizado_em = now()
 where id in (63, 66, 67, 73, 74)
   and resposta not like '%só diga os valores se ela perguntou%';

update public.kb_itens
   set resposta = resposta || ' ORIENTAÇÃO: os valores de retirada (R$ 120 / R$ 200) só se ela perguntar; a taxa de R$ 70 avise sempre que ela pedir para retirar num dia e aplicar em outro.',
       atualizado_em = now()
 where id = 65
   and resposta not like '%taxa de R$ 70 avise sempre%';
