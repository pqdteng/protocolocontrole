-- =====================================================================
-- Testes da fase 10 — rodar DEPOIS do fase10_imagens_cards.sql ("Run without RLS" se perguntar).
-- Tudo é desfeito no fim (ROLLBACK). Resultado esperado: "IMAGENS DOS CARDS TESTES OK".
-- =====================================================================
begin;
create or replace function public.t_ok(cond boolean, nome text) returns text language plpgsql as $$
begin
  if not coalesce(cond, false) then raise exception 'FALHOU: %', nome; end if;
  return 'ok';
end $$;
grant execute on function public.t_ok(boolean, text) to authenticated;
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
grant execute on function public.t_erro(text, text) to authenticated;

insert into auth.users (id, email, raw_user_meta_data) values
  ('00000000-0000-0000-0000-0000000f0001', 'imagem1@ex.com', '{"nickname":"ImagemTeste1"}'),
  ('00000000-0000-0000-0000-0000000f0002', 'imagem2@ex.com', '{"nickname":"ImagemTeste2"}');
create temp table t_card (id bigint);
grant all on t_card to authenticated;

set role authenticated;
set request.jwt.claim.sub = '00000000-0000-0000-0000-0000000f0001';
insert into t_card select (salvar_flashcard(jsonb_build_object('tipo', 'pergunta', 'frente', 'a', 'verso', 'b')) -> 'card' ->> 'id')::bigint;
select t_ok((select bool_or(c -> 'imagens' = '[]'::jsonb) from jsonb_array_elements(meus_flashcards() -> 'cards') c), 'card novo sem imagens');

-- liga, troca e devolve as que saíram
select t_ok(jsonb_array_length(definir_imagens_flashcard(id, array['00000000-0000-0000-0000-0000000f0001/a.webp', '00000000-0000-0000-0000-0000000f0001/b.jpg']) -> 'card' -> 'imagens') = 2, 'liga 2 imagens') from t_card;
select t_ok((definir_imagens_flashcard(id, array['00000000-0000-0000-0000-0000000f0001/b.jpg']) -> 'removidas') = '["00000000-0000-0000-0000-0000000f0001/a.webp"]'::jsonb, 'devolve a que saiu') from t_card;
-- editar o texto não apaga as imagens
select t_ok(jsonb_array_length(salvar_flashcard(jsonb_build_object('id', id, 'tipo', 'pergunta', 'frente', 'a2', 'verso', 'b2')) -> 'card' -> 'imagens') = 1, 'editar mantém as imagens') from t_card;

-- recusas
select t_erro($$select public.definir_imagens_flashcard((select id from t_card), array['00000000-0000-0000-0000-0000000f0002/a.webp'])$$, 'Imagem inválida');
select t_erro($$select public.definir_imagens_flashcard((select id from t_card), array['00000000-0000-0000-0000-0000000f0001/../x.webp'])$$, 'Imagem inválida');
select t_erro($$select public.definir_imagens_flashcard((select id from t_card), array['00000000-0000-0000-0000-0000000f0001/a.webp','00000000-0000-0000-0000-0000000f0001/a.webp'])$$, 'repetida');
select t_erro($$select public.definir_imagens_flashcard((select id from t_card), (select array_agg('00000000-0000-0000-0000-0000000f0001/i' || g || '.webp') from generate_series(1, 5) g))$$, 'Máximo de 4');

-- Storage: grava na própria pasta, não na do outro
insert into storage.objects (bucket_id, name) values ('imagens-cards', '00000000-0000-0000-0000-0000000f0001/teste.webp');
select t_erro($$insert into storage.objects (bucket_id, name) values ('imagens-cards', '00000000-0000-0000-0000-0000000f0002/teste.webp')$$, 'row-level security');

-- o outro aluno não vê nem mexe
set request.jwt.claim.sub = '00000000-0000-0000-0000-0000000f0002';
select t_ok((select count(*) from storage.objects where bucket_id = 'imagens-cards') = 0, 'não vê a pasta do outro');
select t_erro($$select public.definir_imagens_flashcard((select id from t_card), '{}')$$, 'Card não encontrado');
reset role;

-- limite de 300 por aluno
insert into public.flashcards (user_id, tipo, frente, verso, imagens)
select '00000000-0000-0000-0000-0000000f0001', 'pergunta', 'f', 'v', array['x1','x2','x3','x4'] from generate_series(1, 75);
set role authenticated;
set request.jwt.claim.sub = '00000000-0000-0000-0000-0000000f0001';
select t_erro($$select public.definir_imagens_flashcard((select id from t_card), array['00000000-0000-0000-0000-0000000f0001/b.jpg','00000000-0000-0000-0000-0000000f0001/c.jpg'])$$, 'Limite de 300');
select t_ok(definir_imagens_flashcard(id, '{}') ->> 'status' = 'sucesso', 'no limite ainda dá para tirar') from t_card;
reset role;

select 'IMAGENS DOS CARDS TESTES OK' as resultado;
rollback;
