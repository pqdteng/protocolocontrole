-- =====================================================================
-- ENSAIO da fase 16 (Certo/Errado na importação do Anki). Rode ANTES de fase16_anki_certo_errado.sql.
-- Aplica tudo, confere e desfaz no final: nada fica gravado.
-- Esperado: CERTO E ERRADO DO ANKI TESTES OK
-- =====================================================================
begin;

do $$ begin
  if not exists (select 1 from information_schema.columns where table_schema = 'public' and table_name = 'flashcards' and column_name = 'origem_chave')
  then raise exception 'Rode antes a fase15_importar_anki.sql.'; end if;
end $$;

lock table public.flashcards in access exclusive mode;   -- ninguém revisa no meio da conferência (dura poucos segundos)
-- Foto dos cards que já existem, para conferir no fim que nenhum mudou
create temp table t_foto on commit drop as
select count(*) as n, coalesce(md5(string_agg(md5(public.card_json(f)::text), '' order by f.id)), '') as soma from public.flashcards f;

-- Grava um lote (até 300 cards). Novidade: quando vem o gabarito, o card entra como Certo/Errado.
-- Sem gabarito, continua igual à fase 15 (o site atual segue funcionando).
create or replace function public.importar_flashcards(p_importacao uuid, p_itens jsonb) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  uid uuid := public.exigir_acesso();
  v_hoje date := public.hoje_br();
  v_limite int := case when public.eh_premium() then 5000 else least(5000, public.limite_cards_gratis()) end;
  v_lote int; v_validos int; v_novos int; v_total int;
begin
  if p_importacao is null then raise exception 'Importação inválida.'; end if;
  if p_itens is null or jsonb_typeof(p_itens) <> 'array' then raise exception 'Importação inválida.'; end if;
  v_lote := jsonb_array_length(p_itens);
  if v_lote > 300 then raise exception 'Lote grande demais (até 300 cards por vez).'; end if;
  perform pg_advisory_xact_lock(hashtext(uid::text));

  with bruto as (
    select x.n, left(btrim(coalesce(x.i ->> 'k', '')), 201) as chave,
           public.limpar_card(x.i ->> 'f', 1001) as frente, public.limpar_card(x.i ->> 'v', 2001) as verso,
           public.limpar_texto(x.i ->> 'm', 120) as materia, public.limpar_texto(x.i ->> 't', 500) as topico,
           case when x.i ->> 'p' ~ '^20[0-9]{2}-(0[1-9]|1[0-2])-(0[1-9]|1[0-9]|2[0-8])$'
                  or x.i ->> 'p' ~ '^20[0-9]{2}-(0[13-9]|1[0-2])-(29|30)$'
                  or x.i ->> 'p' ~ '^20[0-9]{2}-(0[13578]|1[02])-31$'
                then (x.i ->> 'p')::date
                when x.i ->> 'p' ~ '^20[0-9]{2}-02-29$' then ((left(x.i ->> 'p', 4)) || '-02-28')::date end as proxima,
           case when x.i ->> 'i' ~ '^[0-9]{1,6}$' then least((x.i ->> 'i')::int, 3650) else 0 end as intervalo,
           case when x.i ->> 'r' ~ '^[0-9]{1,6}$' then (x.i ->> 'r')::int else 0 end as revisoes,
           case when x.i ->> 'a' ~ '^[0-9]{1,6}$' then (x.i ->> 'a')::int else 0 end as acertos,
           case when x.i ->> 'g' in ('true', 'false') then (x.i ->> 'g')::boolean end as gab   -- só no Certo/Errado: true = CERTO
      from jsonb_array_elements(p_itens) with ordinality as x(i, n)
  ), validos as (
    select b.*, row_number() over (partition by b.chave order by b.n) as vez_chave,
           row_number() over (partition by b.frente, b.verso, b.gab order by b.n) as vez_texto
      from bruto b
     where char_length(b.chave) between 1 and 200 and char_length(b.frente) between 1 and 1000 and char_length(b.verso) <= 2000
       and (b.verso <> '' or b.gab is not null)   -- no Certo/Errado a explicação é opcional
  ), novos as (
    select v.* from validos v
     where v.vez_chave = 1 and v.vez_texto = 1
       and not exists (select 1 from public.flashcards f where f.user_id = uid and f.origem_chave = v.chave)
       and not exists (select 1 from public.flashcards f where f.user_id = uid and f.frente = v.frente and f.verso = v.verso and f.gabarito is not distinct from v.gab)
  ), gravados as (
    insert into public.flashcards (user_id, tipo, frente, verso, gabarito, materia, topico, proxima_revisao, intervalo_dias, revisoes, acertos,
                                   origem_chave, importacao_id, importado_em)
    select uid, case when gab is null then 'pergunta' else 'certo_errado' end, frente, verso, gab, materia, topico,
           least(greatest(coalesce(proxima, v_hoje), v_hoje), v_hoje + 3650),
           case when revisoes > 0 then intervalo else 0 end, revisoes, least(acertos, revisoes),
           chave, p_importacao, now()
      from novos order by n
    returning 1
  )
  select (select count(*) from validos), (select count(*) from gravados) into v_validos, v_novos;

  select count(*) into v_total from public.flashcards where user_id = uid;
  if v_novos > 0 and v_total > v_limite then   -- desfaz este lote inteiro
    raise exception 'Estes cards passam do limite de % flashcards da sua conta. Escolha menos baralhos.', v_limite;
  end if;
  return jsonb_build_object('status', 'sucesso', 'importados', v_novos, 'repetidos', v_validos - v_novos,
                            'recusados', v_lote - v_validos, 'total', v_total);
end $$;

revoke all on function public.importar_flashcards(uuid, jsonb) from public, anon;
grant execute on function public.importar_flashcards(uuid, jsonb) to authenticated;

-- ===================== TESTES =====================
do $$ begin
  if (select soma from t_foto) is distinct from (select coalesce(md5(string_agg(md5(public.card_json(f)::text), '' order by f.id)), '') from public.flashcards f)
  then raise exception 'FALHOU: algum card que já existia mudou'; end if;
end $$;

create or replace function public.t_ok(cond boolean, nome text) returns text language plpgsql as $$
begin
  if not coalesce(cond, false) then raise exception 'FALHOU: %', nome; end if;
  return 'ok';
end $$;
create or replace function public.t_erro(sql text, trecho text) returns text language plpgsql as $$
begin
  begin
    execute sql;
  exception when others then
    if sqlerrm like '%' || trecho || '%' then return 'ok'; end if;
    raise exception 'FALHOU: esperava "%" e veio "%"', trecho, sqlerrm;
  end;
  raise exception 'FALHOU: aceitou o que devia recusar (%)', trecho;
end $$;
grant execute on function public.t_ok(boolean, text), public.t_erro(text, text) to authenticated;
grant execute on function public.hoje_br() to authenticated;   -- só para as conferências abaixo

insert into auth.users (id, email, raw_user_meta_data) values
  ('00000000-0000-0000-0000-0000000f1601', 'ankice1@ex.com', '{"nickname":"AnkiCE1"}'),
  ('00000000-0000-0000-0000-0000000f1602', 'ankice2@ex.com', '{"nickname":"AnkiCE2"}');
update public.perfis set expira_em = now() + interval '1 year' where id = '00000000-0000-0000-0000-0000000f1601';
update public.perfis set expira_em = now() - interval '1 day' where id = '00000000-0000-0000-0000-0000000f1602';
create temp table t_r (nome text primary key, r jsonb) on commit drop;
grant all on t_r to authenticated;

set local role authenticated;
set local request.jwt.claim.sub = '00000000-0000-0000-0000-0000000f1601';

select public.salvar_flashcard('{"tipo":"certo_errado","frente":"feito à mão","verso":"","gabarito":true}');
insert into t_r select 'lote', public.importar_flashcards('00000000-0000-0000-0000-00000000b001', jsonb_build_array(
  jsonb_build_object('k', 'c1:0', 'f', 'afirmação certa',  'v', 'explicação', 'g', true, 'm', 'AFO', 't', 'Créditos', 'p', to_char(public.hoje_br() + 45, 'YYYY-MM-DD'), 'i', 60, 'r', 9, 'a', 8),
  jsonb_build_object('k', 'c2:0', 'f', 'afirmação errada', 'v', '', 'g', false),
  jsonb_build_object('k', 'c3:0', 'f', 'pergunta comum',   'v', 'resposta'),
  jsonb_build_object('k', 'c4:0', 'f', 'pergunta vazia',   'v', ''),
  jsonb_build_object('k', 'c5:0', 'f', 'gabarito inválido', 'v', 'r', 'g', 'talvez'),
  jsonb_build_object('k', 'c6:0', 'f', 'feito à mão',      'v', '', 'g', true),
  jsonb_build_object('k', 'c7:0', 'f', 'feito à mão',      'v', '', 'g', false),
  jsonb_build_object('k', 'c8:0', 'f', 'afirmação longa',  'v', repeat('x', 2001), 'g', true)));
select public.t_ok((select (r ->> 'importados')::int = 5 and (r ->> 'repetidos')::int = 1 and (r ->> 'recusados')::int = 2 from t_r where nome = 'lote'), 'contagem do lote');
select public.t_ok((select tipo = 'certo_errado' and gabarito and verso = 'explicação' and proxima_revisao = public.hoje_br() + 45 and intervalo_dias = 60 and revisoes = 9 and acertos = 8
                      from public.flashcards where origem_chave = 'c1:0'), 'certo, com o andamento');
select public.t_ok((select tipo = 'certo_errado' and not gabarito and verso = '' and proxima_revisao = public.hoje_br() from public.flashcards where origem_chave = 'c2:0'), 'errado sem explicação');
select public.t_ok((select count(*) = 2 from public.flashcards where origem_chave in ('c3:0', 'c5:0') and tipo = 'pergunta' and gabarito is null), 'sem gabarito continua pergunta e resposta');
select public.t_ok((select not gabarito from public.flashcards where origem_chave = 'c7:0'), 'gabarito diferente não é repetido');
insert into t_r select 'denovo', public.importar_flashcards('00000000-0000-0000-0000-00000000b002',
  '[{"k":"c3:0","f":"pergunta comum","v":"","g":true}, {"k":"c1:0","f":"afirmação certa","v":"explicação","g":true}]');
select public.t_ok((select (r ->> 'importados')::int = 0 and (r ->> 'repetidos')::int = 2 from t_r where nome = 'denovo'), 'importar de novo não duplica');
select public.t_ok((select tipo = 'pergunta' and verso = 'resposta' from public.flashcards where origem_chave = 'c3:0'), 'importar de novo não muda o card');
select public.t_ok((select (public.revisar_flashcard(id, 'facil') -> 'card' ->> 'intervalo')::int = 120 from public.flashcards where origem_chave = 'c1:0'), 'revisão funciona');
insert into t_r select 'g' || l, public.importar_flashcards('00000000-0000-0000-0000-00000000b003',
  (select jsonb_agg(jsonb_build_object('k', 'm' || l || '_' || g, 'f', 'item ' || l || '_' || g, 'v', repeat('explicação ', 30), 'g', g % 2 = 0)) from generate_series(1, 200) g))
  from generate_series(1, 15) l;
select public.t_ok((select sum((r ->> 'importados')::int) = 3000 from t_r where nome ~ '^g[0-9]'), '3.000 cards em lotes');
select public.t_ok((select count(*) filter (where gabarito) = 1500 and count(*) filter (where not gabarito) = 1500 from public.flashcards where origem_chave ~ '^m'), 'gabaritos dos 3.000');
select public.t_ok((public.desfazer_importacao_cards('00000000-0000-0000-0000-00000000b003') ->> 'apagados')::int = 3000, 'desfaz');
select public.t_ok((select count(*) from public.flashcards) = 6, 'os outros cards ficam');
-- plano grátis continua com limite
set local request.jwt.claim.sub = '00000000-0000-0000-0000-0000000f1602';
select public.t_erro($$select public.importar_flashcards('00000000-0000-0000-0000-00000000b004',
  (select jsonb_agg(jsonb_build_object('k', 'z' || g, 'f', 'f' || g, 'v', '', 'g', true)) from generate_series(1, 101) g))$$, 'passam do limite de 100');
reset role;

do $$ begin
  if (select soma from t_foto) is distinct from (select coalesce(md5(string_agg(md5(public.card_json(f)::text), '' order by f.id)), '')
       from public.flashcards f where f.user_id not in ('00000000-0000-0000-0000-0000000f1601', '00000000-0000-0000-0000-0000000f1602'))
  then raise exception 'FALHOU: os testes mexeram em card de outro aluno'; end if;
end $$;

select (select n from t_foto) as cards_existentes_intactos, 'CERTO E ERRADO DO ANKI TESTES OK' as resultado;
rollback;
