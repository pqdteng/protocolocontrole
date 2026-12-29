-- =====================================================================
-- Fase 15 — Importar flashcards do Anki (v29-115).
-- Rodar DEPOIS do teste_importar_anki.sql ("Run without RLS" se perguntar). Pode rodar de novo sem problema.
--
--   1. três colunas novas no card, vazias nos cards que já existem
--   2. funções para ver a situação, importar em lotes e desfazer
--   3. o botão "Fácil" nunca encurta um intervalo maior que 120 dias
-- Nenhum card existente muda: o script confere isso e, se algo mudar, não grava nada.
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

do $$ begin
  if (select soma from t_foto) is distinct from (select coalesce(md5(string_agg(md5(public.card_json(f)::text), '' order by f.id)), '') from public.flashcards f)
  then raise exception 'ABORTADO: algum card que já existia mudou. Nada foi gravado. Me mande esta mensagem.'; end if;
end $$;

select n as cards_existentes_intactos, 'IMPORTAR DO ANKI OK' as resultado from t_foto;
commit;
