-- =====================================================================
-- ENSAIO da fase 15 (importar flashcards do Anki). Rode ANTES de fase15_importar_anki.sql.
-- Aplica tudo, confere e desfaz no final: nada fica gravado.
-- Esperado: IMPORTAR DO ANKI TESTES OK
-- =====================================================================
begin;

lock table public.flashcards in access exclusive mode;   -- ninguém revisa no meio da conferência (dura poucos segundos)
-- Foto dos cards que já existem, para conferir no fim que nenhum mudou
create temp table t_foto on commit drop as
select count(*) as n, coalesce(md5(string_agg(md5(public.card_json(f)::text), '' order by f.id)), '') as soma from public.flashcards f;

-- 1. De onde veio o card (vazio nos cards criados na plataforma)
alter table public.flashcards add column if not exists origem_chave text;        -- identificador do card no Anki
alter table public.flashcards add column if not exists importacao_id uuid;       -- qual importação trouxe o card
alter table public.flashcards add column if not exists importado_em timestamptz;
create unique index if not exists flashcards_origem on public.flashcards (user_id, origem_chave) where origem_chave is not null;
create index if not exists flashcards_importacao on public.flashcards (user_id, importacao_id) where importacao_id is not null;

-- 2. Antes de importar: quanto cabe, o que já veio do Anki e qual foi a última importação
create or replace function public.situacao_importacao_cards() returns jsonb
language plpgsql stable security definer set search_path = '' as $$
declare uid uuid := public.exigir_acesso();
begin
  return jsonb_build_object('status', 'sucesso',
    'total', (select count(*) from public.flashcards where user_id = uid),
    'limite', case when public.eh_premium() then 5000 else least(5000, public.limite_cards_gratis()) end,
    'chaves', coalesce((select jsonb_agg(origem_chave) from public.flashcards where user_id = uid and origem_chave is not null), '[]'::jsonb),
    'ultima', (select jsonb_build_object('id', x.importacao_id, 'cards', x.cards, 'revisados', x.revisados,
                        'em', to_char(x.em at time zone 'America/Sao_Paulo', 'DD/MM/YYYY'))
                 from (select importacao_id, count(*) as cards, count(ultima_revisao) as revisados, max(importado_em) as em
                         from public.flashcards where user_id = uid and importacao_id is not null
                        group by importacao_id order by max(importado_em) desc, importacao_id limit 1) x));
end $$;

-- 3. Grava um lote (até 300 cards). A plataforma chama várias vezes com o mesmo p_importacao.
--    Card que já veio antes, ou com frente e verso iguais a um card do aluno, conta como repetido e não é tocado.
--    Nada é gravado em revisoes_flashcards: revisões do Anki não contam para sequência, ranking nem tempo.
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
           case when x.i ->> 'a' ~ '^[0-9]{1,6}$' then (x.i ->> 'a')::int else 0 end as acertos
      from jsonb_array_elements(p_itens) with ordinality as x(i, n)
  ), validos as (
    select b.*, row_number() over (partition by b.chave order by b.n) as vez_chave,
           row_number() over (partition by b.frente, b.verso order by b.n) as vez_texto
      from bruto b
     where char_length(b.chave) between 1 and 200 and char_length(b.frente) between 1 and 1000 and char_length(b.verso) between 1 and 2000
  ), novos as (
    select v.* from validos v
     where v.vez_chave = 1 and v.vez_texto = 1
       and not exists (select 1 from public.flashcards f where f.user_id = uid and f.origem_chave = v.chave)
       and not exists (select 1 from public.flashcards f where f.user_id = uid and f.frente = v.frente and f.verso = v.verso)
  ), gravados as (
    insert into public.flashcards (user_id, tipo, frente, verso, materia, topico, proxima_revisao, intervalo_dias, revisoes, acertos,
                                   origem_chave, importacao_id, importado_em)
    select uid, 'pergunta', frente, verso, materia, topico,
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

-- 4. Desfaz uma importação do próprio aluno. Devolve os arquivos de imagem ligados depois aos cards, para a plataforma apagar.
create or replace function public.desfazer_importacao_cards(p_importacao uuid) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  uid uuid := public.exigir_acesso();
  v_n int; v_desenhos jsonb; v_imagens jsonb;
begin
  perform pg_advisory_xact_lock(hashtext(uid::text));
  with fora as (
    delete from public.flashcards where user_id = uid and importacao_id = p_importacao returning desenho, imagens
  )
  select count(*), coalesce(jsonb_agg(desenho) filter (where desenho <> ''), '[]'::jsonb),
         coalesce(jsonb_agg(to_jsonb(imagens)) filter (where cardinality(imagens) > 0), '[]'::jsonb)
    into v_n, v_desenhos, v_imagens from fora;
  if v_n = 0 then raise exception 'Importação não encontrada.'; end if;
  return jsonb_build_object('status', 'sucesso', 'apagados', v_n, 'desenhos', v_desenhos, 'imagens', v_imagens);
end $$;

-- 5. "Fácil" nunca encurta um intervalo maior que 120 dias (acontece com cards vindos do Anki). O resto da regra não muda.
create or replace function public.revisar_flashcard(p_id bigint, p_resposta text) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  uid uuid := public.exigir_acesso();
  c public.flashcards%rowtype;
  novo int;
begin
  if p_resposta not in ('errei', 'dificil', 'facil') then raise exception 'Resposta inválida.'; end if;
  select * into c from public.flashcards where id = p_id and user_id = uid for update;
  if not found then raise exception 'Card não encontrado.'; end if;

  novo := case p_resposta
    when 'errei'   then 1
    when 'dificil' then greatest(3, c.intervalo_dias / 2)
    else (select coalesce(min(x), greatest(120, c.intervalo_dias)) from unnest(array[7, 15, 30, 60, 120]) x where x > c.intervalo_dias)
  end;

  update public.flashcards
     set intervalo_dias = novo, proxima_revisao = public.hoje_br() + novo,
         revisoes = revisoes + 1, acertos = acertos + (p_resposta <> 'errei')::int, ultima_revisao = now()
   where id = p_id
  returning * into c;
  insert into public.revisoes_flashcards (user_id, card_id, resposta) values (uid, p_id, p_resposta);

  return jsonb_build_object('status', 'sucesso', 'card', public.card_json(c));
end $$;

revoke all on function public.situacao_importacao_cards(), public.importar_flashcards(uuid, jsonb), public.desfazer_importacao_cards(uuid) from public, anon;
grant execute on function public.situacao_importacao_cards(), public.importar_flashcards(uuid, jsonb), public.desfazer_importacao_cards(uuid) to authenticated;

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
  ('00000000-0000-0000-0000-0000000f1501', 'anki1@ex.com', '{"nickname":"AnkiTeste1"}'),
  ('00000000-0000-0000-0000-0000000f1502', 'anki2@ex.com', '{"nickname":"AnkiTeste2"}');
update public.perfis set expira_em = now() + interval '1 year' where id = '00000000-0000-0000-0000-0000000f1501';
update public.perfis set expira_em = now() - interval '1 day' where id = '00000000-0000-0000-0000-0000000f1502';
create temp table t_r (nome text primary key, r jsonb) on commit drop;
grant all on t_r to authenticated;

set local role authenticated;
set local request.jwt.claim.sub = '00000000-0000-0000-0000-0000000f1501';

select public.salvar_flashcard('{"tipo":"pergunta","frente":"igual","verso":"igual"}');   -- card feito à mão, com texto igual a um do Anki
insert into t_r select 'lote1', public.importar_flashcards('00000000-0000-0000-0000-00000000a001', jsonb_build_array(
  jsonb_build_object('k', 'g1:0', 'f', 'em dia',   'v', 'r', 'm', 'Direito Constitucional', 't', 'Remédios', 'p', to_char(public.hoje_br() + 45, 'YYYY-MM-DD'), 'i', 60, 'r', 9, 'a', 8),
  jsonb_build_object('k', 'g2:0', 'f', 'atrasado', 'v', 'r', 'p', '2024-01-10', 'i', 200, 'r', 5, 'a', 50),
  jsonb_build_object('k', 'g3:0', 'f', 'novo',     'v', 'r', 'p', to_char(public.hoje_br() + 3, 'YYYY-MM-DD'), 'i', 99),
  jsonb_build_object('k', 'g4:0', 'f', 'igual',    'v', 'igual'),
  jsonb_build_object('k', 'g1:0', 'f', 'chave repetida', 'v', 'r'),
  jsonb_build_object('k', 'g5:0', 'f', repeat('x', 1001), 'v', 'r'),
  jsonb_build_object('k', 'g6:0', 'f', 'sem verso', 'v', ' '),
  jsonb_build_object('k', 'g7:0', 'f', 'data ruim', 'v', 'r', 'p', '2027-02-31')));
select public.t_ok((select (r ->> 'importados')::int = 4 and (r ->> 'repetidos')::int = 2 and (r ->> 'recusados')::int = 2 from t_r where nome = 'lote1'), 'contagem do lote');
select public.t_ok((select proxima_revisao = public.hoje_br() + 45 and intervalo_dias = 60 and revisoes = 9 and acertos = 8 and materia = 'Direito Constitucional' and topico = 'Remédios'
                      from public.flashcards where origem_chave = 'g1:0'), 'mantém o andamento');
select public.t_ok((select proxima_revisao = public.hoje_br() and intervalo_dias = 200 and acertos = 5 from public.flashcards where origem_chave = 'g2:0'), 'atrasado entra hoje');
select public.t_ok((select proxima_revisao = public.hoje_br() + 3 and intervalo_dias = 0 and revisoes = 0 from public.flashcards where origem_chave = 'g3:0'), 'novo no dia marcado');
select public.t_ok((select count(*) from public.revisoes_flashcards) = 0, 'não cria revisões');
select public.t_ok(jsonb_array_length(public.resumo_flashcards() -> 'diasRevisao') = 0, 'não conta para a sequência');

-- Fácil não encurta; a escada antiga continua igual
select public.t_ok((select (public.revisar_flashcard(id, 'facil') -> 'card' ->> 'intervalo')::int = 200 from public.flashcards where origem_chave = 'g2:0'), 'fácil com 200 dias continua 200');
select public.t_ok((select (public.revisar_flashcard(id, 'dificil') -> 'card' ->> 'intervalo')::int = 100 from public.flashcards where origem_chave = 'g2:0'), 'difícil vai para a metade');
select public.t_ok((select (public.revisar_flashcard(id, 'facil') -> 'card' ->> 'intervalo')::int = 7 from public.flashcards where frente = 'igual'), 'escada: 7');
select public.t_ok((select (public.revisar_flashcard(id, 'facil') -> 'card' ->> 'intervalo')::int = 15 from public.flashcards where frente = 'igual'), 'escada: 15');
select public.t_ok((select (public.revisar_flashcard(id, 'errei') -> 'card' ->> 'intervalo')::int = 1 from public.flashcards where frente = 'igual'), 'errei: 1');

-- Importar de novo não duplica nem apaga o progresso
insert into t_r select 'denovo', public.importar_flashcards('00000000-0000-0000-0000-00000000a009',
  '[{"k":"g2:0","f":"texto mudado no Anki","v":"r","p":"2024-01-10","i":5,"r":1,"a":1}]');
select public.t_ok((select (r ->> 'importados')::int = 0 and (r ->> 'repetidos')::int = 1 from t_r where nome = 'denovo'), 'repetido não entra');
select public.t_ok((select frente = 'atrasado' and intervalo_dias = 100 and revisoes = 7 from public.flashcards where origem_chave = 'g2:0'), 'repetido não muda o card');

-- 3.000 cards em lotes de 200, em outra importação
insert into t_r select 'g' || l, public.importar_flashcards('00000000-0000-0000-0000-00000000a002',
  (select jsonb_agg(jsonb_build_object('k', 'm' || l || '_' || g || ':0', 'f', 'pergunta ' || l || '_' || g, 'v', repeat('resposta ', 40),
                                       'p', to_char(public.hoje_br() + g, 'YYYY-MM-DD'), 'i', g, 'r', 3, 'a', 2)) from generate_series(1, 200) g))
  from generate_series(1, 15) l;
select public.t_ok((select sum((r ->> 'importados')::int) = 3000 from t_r where nome ~ '^g[0-9]'), '3.000 cards em lotes');

-- Limites e recusas
select public.t_erro($$select public.importar_flashcards('00000000-0000-0000-0000-00000000a003', (select jsonb_agg('{}'::jsonb) from generate_series(1, 301)))$$, 'Lote grande demais');
select public.t_erro($$select public.importar_flashcards(null, '[]')$$, 'Importação inválida');
select public.t_erro($$insert into public.flashcards (user_id, frente, verso) values (auth.uid(), 'a', 'b')$$, 'permission denied');

-- O outro aluno (plano grátis) não vê nem desfaz os cards do primeiro, e esbarra no limite dele
set local request.jwt.claim.sub = '00000000-0000-0000-0000-0000000f1502';
select public.t_ok(public.situacao_importacao_cards() -> 'ultima' = 'null'::jsonb and public.situacao_importacao_cards() -> 'chaves' = '[]'::jsonb, 'não vê a importação do outro');
select public.t_ok((public.situacao_importacao_cards() ->> 'limite')::int = 100, 'limite do plano grátis');
select public.t_erro($$select public.desfazer_importacao_cards('00000000-0000-0000-0000-00000000a002')$$, 'Importação não encontrada');
select public.t_erro($$select public.importar_flashcards('00000000-0000-0000-0000-00000000a004',
  (select jsonb_agg(jsonb_build_object('k', 'z' || g, 'f', 'f' || g, 'v', 'v')) from generate_series(1, 101) g))$$, 'passam do limite de 100');
select public.t_ok((select count(*) from public.flashcards) = 0, 'lote acima do limite não grava nada');

-- Desfazer: some só a última importação
set local request.jwt.claim.sub = '00000000-0000-0000-0000-0000000f1501';
select public.t_ok((public.situacao_importacao_cards() ->> 'total')::int = 3005 and jsonb_array_length(public.situacao_importacao_cards() -> 'chaves') = 3004, 'situação');
insert into t_r select 'desfeito', public.desfazer_importacao_cards('00000000-0000-0000-0000-00000000a002');
select public.t_ok((select (r ->> 'apagados')::int = 3000 from t_r where nome = 'desfeito'), 'desfaz a importação');
select public.t_ok((select count(*) from public.flashcards) = 5, 'os outros cards ficam');
select public.t_ok(public.situacao_importacao_cards() -> 'ultima' ->> 'cards' = '4' and public.situacao_importacao_cards() -> 'ultima' ->> 'revisados' = '1', 'a anterior volta a ser a última');
select public.t_ok((select count(*) from public.revisoes_flashcards) = 5, 'as revisões feitas aqui ficam');
reset role;

do $$ begin
  if (select soma from t_foto) is distinct from (select coalesce(md5(string_agg(md5(public.card_json(f)::text), '' order by f.id)), '')
       from public.flashcards f where f.user_id not in ('00000000-0000-0000-0000-0000000f1501', '00000000-0000-0000-0000-0000000f1502'))
  then raise exception 'FALHOU: os testes mexeram em card de outro aluno'; end if;
end $$;

select (select n from t_foto) as cards_existentes_intactos, 'IMPORTAR DO ANKI TESTES OK' as resultado;
rollback;
