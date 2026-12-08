-- =====================================================================
-- Testes da fase 9 — rodar DEPOIS do fase9_editais_alunos.sql ("Run without RLS" se perguntar).
-- Tudo é desfeito no fim (ROLLBACK). Resultado esperado: "EDITAIS DOS ALUNOS TESTES OK".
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
  ('00000000-0000-0000-0000-0000000e0001', 'edital1@ex.com', '{"nickname":"AutorTeste"}'),
  ('00000000-0000-0000-0000-0000000e0002', 'edital2@ex.com', '{"nickname":"LeitorTeste"}');
update public.perfis set is_admin = false where id in ('00000000-0000-0000-0000-0000000e0001', '00000000-0000-0000-0000-0000000e0002');

create temp table t_ed (id bigint);
grant all on t_ed to authenticated;

set role authenticated;
set request.jwt.claim.sub = '00000000-0000-0000-0000-0000000e0001';

-- cria, limpando o texto perigoso
insert into t_ed select (salvar_edital_aluno(jsonb_build_object('nome', 'PC-XX 2027 · Escrivão', 'banca', 'FGV', 'compartilhado', true,
  'itens', jsonb_build_array(
    jsonb_build_object('bloco', 'Básicos', 'mat', 'Português', 'top', '1. Crase <script>alert(1)</script>', 'link', 'https://www.tecconcursos.com.br/s/Q1'),
    jsonb_build_object('bloco', 'Básicos', 'mat', 'Português', 'top', '2. Uso do "que" e d''água & cia', 'link', ''),
    jsonb_build_object('bloco', 'Específicos', 'mat', 'Direito Penal', 'top', '1. Crimes contra a pessoa', 'link', 'https://qconcursos.com/x?a=1&b=2')))) -> 'edital' ->> 'id')::bigint;
-- (a tabela é fechada para o aluno: a conferência direta roda fora do papel "authenticated")
reset role;
select t_ok((select nome from editais_alunos where id = (select id from t_ed)) = 'PC-XX 2027 - Escrivão', 'nome sem o ponto do meio');
select t_ok((select itens -> 0 ->> 'top' from editais_alunos where id = (select id from t_ed)) !~ '[<>]', 'tira < e >');
select t_ok((select itens -> 1 ->> 'top' from editais_alunos where id = (select id from t_ed)) = '2. Uso do ”que” e d’água ＆ cia', 'aspas e & tipográficos');
select t_ok((select itens -> 2 ->> 'link' from editais_alunos where id = (select id from t_ed)) = 'https://qconcursos.com/x?a=1&b=2', 'link com & é mantido');
set role authenticated;
set request.jwt.claim.sub = '00000000-0000-0000-0000-0000000e0001';

-- recusas
select t_erro($$select public.salvar_edital_aluno('{"nome":"X1 teste","itens":[{"mat":"Port","top":"Crase","link":"javascript:alert(1)"}]}')$$, 'Link inválido');
select t_erro($$select public.salvar_edital_aluno('{"nome":"X2 teste","itens":[{"mat":"Port","top":"Crase"},{"mat":"port","top":"crase"}]}')$$, 'repetidos');
select t_erro($$select public.salvar_edital_aluno('{"nome":"X3 teste","itens":[]}')$$, 'ao menos um assunto');
select t_erro($$select public.salvar_edital_aluno('{"nome":"PC-XX 2027 - Escrivão","itens":[{"mat":"Port","top":"Crase"}]}')$$, 'já tem um edital');
select t_ok(public.salvar_edital_aluno(jsonb_build_object('nome', 'Limite ' || g, 'itens', '[{"mat":"Port","top":"Crase"}]'::jsonb)) ->> 'status' = 'sucesso', 'cria até 5')
  from generate_series(2, 5) g;
select t_erro($$select public.salvar_edital_aluno('{"nome":"Limite 6","itens":[{"mat":"Port","top":"Crase"}]}')$$, 'Limite de 5');

-- editar
select t_ok((salvar_edital_aluno(jsonb_build_object('id', id, 'nome', 'PC-XX 2027 - Escrivão', 'banca', 'FGV', 'compartilhado', true,
  'itens', '[{"bloco":"B","mat":"Português","top":"1. Crase"},{"bloco":"B","mat":"Direito Penal","top":"1. Crimes"}]'::jsonb)) -> 'edital' ->> 'assuntos') = '2', 'edita') from t_ed;
select t_ok((editais_dos_alunos() -> 'meus' -> 0 ->> 'chave') is not null, 'lista os meus');
select t_ok(jsonb_array_length(editais_dos_alunos() -> 'comunidade') = 0, 'o próprio não aparece na comunidade');
select t_erro($$select public.ocultar_edital_aluno((select id from t_ed), true)$$, 'restrita ao administrador');
select t_erro($$select public.denunciar_edital_aluno((select id from t_ed), 'x')$$, 'não encontrado');

-- outro aluno
set request.jwt.claim.sub = '00000000-0000-0000-0000-0000000e0002';
select t_ok((select bool_or(c ->> 'chave' = 'PC-XX 2027 - Escrivão · AutorTeste' and not (c ? 'itens'))
               from jsonb_array_elements(editais_dos_alunos() -> 'comunidade') c), 'vê na comunidade, só o resumo');
select t_ok(jsonb_array_length(edital_da_comunidade(id) -> 'edital' -> 'itens') = 2, 'abre o completo') from t_ed;
select t_erro($$select public.excluir_edital_aluno((select id from t_ed))$$, 'não encontrado');
select t_erro($$select public.salvar_edital_aluno(jsonb_build_object('id', (select id from t_ed), 'nome', 'Roubado', 'itens', '[{"mat":"Port","top":"Crase"}]'::jsonb))$$, 'não encontrado');
select t_ok(denunciar_edital_aluno(id, 'assuntos errados') ->> 'status' = 'sucesso', 'denuncia') from t_ed;
select t_ok(denunciar_edital_aluno(id, 'de novo') ->> 'status' = 'sucesso', 'denunciar de novo não duplica') from t_ed;
-- usando o edital da comunidade: ele vem completo na lista
select t_ok(salvar_progresso_edital('PC-XX 2027 - Escrivão · AutorTeste', '{}'::jsonb) ->> 'status' = 'sucesso', 'ativa');
select t_ok((select bool_or(c ? 'itens' and (c ->> 'usos')::int = 1) from jsonb_array_elements(editais_dos_alunos() -> 'comunidade') c), 'o ativo vem completo e conta o uso');
reset role;

select t_ok((select count(*) from denuncias_editais where edital_id = (select id from t_ed)) = 1, 'uma denúncia por aluno');

-- administrador
update public.perfis set is_admin = true where id = '00000000-0000-0000-0000-0000000e0002';
set role authenticated;
set request.jwt.claim.sub = '00000000-0000-0000-0000-0000000e0002';
select t_ok(ocultar_edital_aluno(id, true) ->> 'status' = 'sucesso', 'admin oculta') from t_ed;
select t_ok((select bool_or((c ->> 'oculto')::boolean and (c ->> 'denuncias')::int = 1) from jsonb_array_elements(editais_dos_alunos() -> 'comunidade') c), 'admin ainda vê o oculto e as denúncias');
select t_ok((promover_edital_aluno(id, 'ZZ Teste Promovido') ->> 'assuntos') = '2', 'promove a oficial') from t_ed;
select t_ok(jsonb_array_length(catalogo_editais() -> 'ZZ Teste Promovido') = 2, 'aparece no catálogo oficial');
select t_erro($$select public.salvar_edital_aluno('{"nome":"ZZ Teste Promovido","itens":[{"mat":"Port","top":"Crase"}]}')$$, 'edital oficial com este nome');
reset role;
update public.perfis set is_admin = false where id = '00000000-0000-0000-0000-0000000e0002';

-- aluno comum não vê o oculto
set role authenticated;
set request.jwt.claim.sub = '00000000-0000-0000-0000-0000000e0002';
select t_ok(coalesce((select bool_and(c ->> 'id' <> (select id::text from t_ed)) from jsonb_array_elements(editais_dos_alunos() -> 'comunidade') c), true), 'oculto some para os alunos');
select t_erro($$select public.edital_da_comunidade((select id from t_ed))$$, 'não encontrado');
-- tabelas fechadas para acesso direto
select t_erro($$select count(*) from public.editais_alunos$$, 'permission denied');
reset role;

-- o autor exclui
set role authenticated;
set request.jwt.claim.sub = '00000000-0000-0000-0000-0000000e0001';
select t_ok(excluir_edital_aluno(id) ->> 'status' = 'sucesso', 'autor exclui') from t_ed;
reset role;

select 'EDITAIS DOS ALUNOS TESTES OK' as resultado;
rollback;
