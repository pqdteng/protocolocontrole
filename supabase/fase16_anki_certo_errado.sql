-- =====================================================================
-- Fase 16: Certo/Errado na importação do Anki (v29-116).
-- Rodar DEPOIS do teste_anki_certo_errado.sql. Pode rodar de novo sem problema.
-- Só troca a função que grava os lotes. Nenhum card existente muda: o script confere e, se algo mudar, não grava nada.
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

do $$ begin
  if (select soma from t_foto) is distinct from (select coalesce(md5(string_agg(md5(public.card_json(f)::text), '' order by f.id)), '') from public.flashcards f)
  then raise exception 'ABORTADO: algum card que já existia mudou. Nada foi gravado. Me mande esta mensagem.'; end if;
end $$;

select n as cards_existentes_intactos, 'CERTO E ERRADO DO ANKI OK' as resultado from t_foto;
commit;
