-- =====================================================================
-- Testes da fase 8 — rodar DEPOIS do fase8_desenhos.sql ("Run without RLS" se perguntar).
-- Tudo é desfeito no fim (ROLLBACK). Resultado esperado: "DESENHOS TESTES OK".
-- =====================================================================
begin;
create or replace function public.t_ok(cond boolean, nome text) returns text language plpgsql as $$
begin
  if not coalesce(cond, false) then raise exception 'FALHOU: %', nome; end if;
  return 'ok';
end $$;
grant execute on function public.t_ok(boolean, text) to authenticated;
insert into auth.users (id, email, raw_user_meta_data) values
  ('00000000-0000-0000-0000-0000000b0001', 'desenho1@ex.com', '{"nickname":"DesenhoTeste1"}'),
  ('00000000-0000-0000-0000-0000000b0002', 'desenho2@ex.com', '{"nickname":"DesenhoTeste2"}');

create temp table t_card (id bigint);
grant all on t_card to authenticated;

set role authenticated;
set request.jwt.claim.sub = '00000000-0000-0000-0000-0000000b0001';
insert into t_card select (salvar_flashcard(jsonb_build_object('tipo', 'pergunta', 'frente', 'a', 'verso', 'b')) -> 'card' ->> 'id')::bigint;
select t_ok((select (salvar_flashcard(jsonb_build_object('id', id, 'tipo', 'pergunta', 'frente', 'a', 'verso', 'b')) -> 'card' ->> 'desenho') = '' from t_card), 'card novo sem desenho');

-- liga um desenho da própria pasta
select t_ok((definir_desenho_flashcard(id, '00000000-0000-0000-0000-0000000b0001/abc-1.webp') -> 'card' ->> 'desenho') = '00000000-0000-0000-0000-0000000b0001/abc-1.webp', 'liga desenho') from t_card;
select t_ok((select desenho from flashcards where id = (select id from t_card)) = '00000000-0000-0000-0000-0000000b0001/abc-1.webp', 'grava o caminho');
-- troca: devolve o antigo para apagar
select t_ok((definir_desenho_flashcard(id, '00000000-0000-0000-0000-0000000b0001/abc-2.webp') ->> 'antigo') = '00000000-0000-0000-0000-0000000b0001/abc-1.webp', 'troca devolve o antigo') from t_card;
-- lista traz o desenho
select t_ok((select bool_or(c ->> 'desenho' = '00000000-0000-0000-0000-0000000b0001/abc-2.webp') from jsonb_array_elements(meus_flashcards() -> 'cards') c), 'lista traz o desenho');
-- editar o texto não apaga o desenho
select t_ok((salvar_flashcard(jsonb_build_object('id', id, 'tipo', 'pergunta', 'frente', 'a2', 'verso', 'b2')) -> 'card' ->> 'desenho') = '00000000-0000-0000-0000-0000000b0001/abc-2.webp', 'editar mantém o desenho') from t_card;
-- caminho de outro aluno ou estranho: recusado
do $$ begin
  begin
    perform public.definir_desenho_flashcard((select id from t_card), '00000000-0000-0000-0000-0000000b0002/abc.webp');
    raise exception 'FALHOU: aceitou desenho da pasta de outro aluno';
  exception when others then
    if sqlerrm not like 'Desenho inválido%' then raise; end if;
  end;
  begin
    perform public.definir_desenho_flashcard((select id from t_card), '00000000-0000-0000-0000-0000000b0001/../x.webp');
    raise exception 'FALHOU: aceitou caminho estranho';
  exception when others then
    if sqlerrm not like 'Desenho inválido%' then raise; end if;
  end;
end $$;
-- tira o desenho
select t_ok((definir_desenho_flashcard(id, '') ->> 'antigo') = '00000000-0000-0000-0000-0000000b0001/abc-2.webp', 'tira o desenho') from t_card;

-- Storage: grava na própria pasta, não na do outro
insert into storage.objects (bucket_id, name) values ('desenhos', '00000000-0000-0000-0000-0000000b0001/teste.webp');
select t_ok((select count(*) from storage.objects where bucket_id = 'desenhos' and name = '00000000-0000-0000-0000-0000000b0001/teste.webp') = 1, 'lê a própria pasta');
do $$ begin
  begin
    insert into storage.objects (bucket_id, name) values ('desenhos', '00000000-0000-0000-0000-0000000b0002/teste.webp');
    raise exception 'FALHOU: gravou na pasta de outro aluno';
  exception when insufficient_privilege then null;
  end;
end $$;

-- o outro aluno não vê nem mexe no card nem na imagem do primeiro
set request.jwt.claim.sub = '00000000-0000-0000-0000-0000000b0002';
select t_ok((select count(*) from storage.objects where bucket_id = 'desenhos' and name like '00000000-0000-0000-0000-0000000b0001/%') = 0, 'não vê a pasta do outro');
do $$ begin
  begin
    perform public.definir_desenho_flashcard((select id from t_card), '');
    raise exception 'FALHOU: mexeu no card do outro';
  exception when others then
    if sqlerrm not like 'Card não encontrado%' then raise; end if;
  end;
end $$;
reset role;
select 'DESENHOS TESTES OK' as resultado;
rollback;
