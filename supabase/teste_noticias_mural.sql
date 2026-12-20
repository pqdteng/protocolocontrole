-- =====================================================================
-- ENSAIO da fase 13 (notícias no Mural). Rode ANTES de fase13_noticias_mural.sql.
-- Aplica tudo, confere e desfaz no final: nada fica gravado.
-- Esperado: NOTICIAS DO MURAL TESTES OK
-- =====================================================================
begin;


-- 1. Tabela
alter table public.mural_posts alter column user_id drop not null;
alter table public.mural_posts add column if not exists noticias jsonb;
alter table public.mural_posts drop constraint if exists mural_posts_tipo_check;
alter table public.mural_posts add constraint mural_posts_tipo_check check (tipo in ('dia', 'conversa', 'aviso', 'noticia'));
alter table public.mural_posts drop constraint if exists mural_posts_autor_check;
alter table public.mural_posts add constraint mural_posts_autor_check check ((tipo = 'noticia') = (user_id is null) and (tipo = 'noticia') = (noticias is not null));
create unique index if not exists mural_uma_noticia_por_dia on public.mural_posts (dia) where tipo = 'noticia';

-- 2. Leitura: a notícia não tem autor
create or replace function public.mural_post_json(m public.mural_posts, p_uid uuid, p_adm boolean) returns jsonb
language sql stable security definer set search_path = '' as $$
  select jsonb_build_object(
    'id', m.id, 'tipo', m.tipo, 'texto', m.texto, 'autor', coalesce(p.nickname, 'Radar de Editais'), 'equipe', coalesce(p.is_admin, false),
    'meu', coalesce(m.user_id = p_uid, false),
    'questoes', m.questoes, 'acertos', m.acertos, 'minutos', m.minutos, 'dia', to_char(m.dia, 'DD/MM'), 'noticias', m.noticias,
    'fixado', m.fixado, 'oculto', m.oculto, 'em', (extract(epoch from m.criado_em) * 1000)::bigint,
    'apoios', (select count(*) from public.mural_apoios a where a.post_id = m.id),
    'apoiei', exists (select 1 from public.mural_apoios a where a.post_id = m.id and a.user_id = p_uid),
    'comentarios', (select count(*) from public.mural_comentarios c where c.post_id = m.id and (not c.oculto or p_adm or c.user_id = p_uid)))
  from (select 1) um left join public.perfis p on p.id = m.user_id
$$;

create or replace function public.mural_novidades(p_desde bigint) returns jsonb
language plpgsql stable security definer set search_path = '' as $$
declare
  uid uuid := public.exigir_acesso();
  adm boolean := public.eh_admin();
begin
  return jsonb_build_object('status', 'sucesso', 'admin', adm,
    'noticiasHoje', exists (select 1 from public.mural_posts m where m.tipo = 'noticia' and m.dia = public.hoje_br()),
    'novas', (select count(*) from (select 1 from public.mural_posts m
               where m.id > coalesce(p_desde, 0) and m.user_id is distinct from uid and not m.oculto limit 99) x),
    'denuncias', case when adm then
        (select count(*) from public.mural_posts m where not m.revisado and exists (select 1 from public.mural_denuncias d where d.post_id = m.id))
      + (select count(*) from public.mural_comentarios c where not c.revisado and exists (select 1 from public.mural_denuncias d where d.comentario_id = c.id))
      else 0 end);
end $$;

-- 3. Usadas só pela função "radar" (chave de serviço): nenhum aluno publica notícia
create or replace function public.mural_noticias_recentes() returns jsonb
language sql stable security definer set search_path = '' as $$
  select jsonb_build_object(
    'hoje', exists (select 1 from public.mural_posts m where m.tipo = 'noticia' and m.dia = public.hoje_br()),
    'titulos', coalesce((select jsonb_agg(n ->> 'titulo') from public.mural_posts m, jsonb_array_elements(m.noticias) n
                          where m.tipo = 'noticia' and m.dia >= public.hoje_br() - 4), '[]'::jsonb))
$$;

create or replace function public.mural_publicar_noticias(p_itens jsonb) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  it jsonb; v jsonb := '[]'::jsonb;
  v_titulo text; v_link text; v_fonte text;
  n int;
begin
  if p_itens is null or jsonb_typeof(p_itens) <> 'array' then raise exception 'Lista de notícias inválida.'; end if;
  for it in select value from jsonb_array_elements(p_itens) limit 5 loop
    v_titulo := left(regexp_replace(public.texto_mural(it ->> 'titulo'), '\s+', ' ', 'g'), 200);
    v_fonte := left(regexp_replace(public.texto_mural(it ->> 'fonte'), '\s+', ' ', 'g'), 80);
    v_link := btrim(coalesce(it ->> 'link', ''));
    if char_length(v_titulo) >= 5 and char_length(v_link) <= 2000 and v_link ~ '^https://[^[:space:]"''<>`\\]+$' then
      v := v || jsonb_build_array(jsonb_build_object('titulo', v_titulo, 'link', v_link, 'fonte', v_fonte));
    end if;
  end loop;
  if jsonb_array_length(v) = 0 then raise exception 'Nenhuma notícia válida.'; end if;
  insert into public.mural_posts (tipo, texto, noticias) values ('noticia', 'Principais notícias de concursos de hoje', v)
  on conflict (dia) where tipo = 'noticia' do nothing;
  get diagnostics n = row_count;
  return jsonb_build_object('status', 'sucesso', 'publicou', n = 1);
end $$;

-- 4. Moderação: a notícia pode ser ocultada, mas não tem aluno para bloquear.
--    Excluir uma notícia só a oculta (se sumisse da tabela, o Radar publicaria de novo no mesmo dia).
create or replace function public.mural_moderar(p_alvo text, p_id bigint, p_acao text) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare v_autor uuid; v_achou boolean := false;
begin
  perform public.exigir_acesso();
  if not public.eh_admin() then raise exception 'Ação restrita ao administrador.'; end if;
  if p_alvo = 'post' then select user_id, true into v_autor, v_achou from public.mural_posts where id = p_id;
  elsif p_alvo = 'comentario' then select user_id, true into v_autor, v_achou from public.mural_comentarios where id = p_id;
  end if;
  if v_achou is not true then raise exception 'Não encontrado, ou já foi excluído.'; end if;

  if p_acao in ('ocultar', 'mostrar') then
    if p_alvo = 'post' then update public.mural_posts set oculto = (p_acao = 'ocultar'), revisado = true where id = p_id;
    else update public.mural_comentarios set oculto = (p_acao = 'ocultar'), revisado = true where id = p_id; end if;
  elsif p_acao in ('fixar', 'desafixar') then
    if p_alvo <> 'post' or not exists (select 1 from public.mural_posts where id = p_id and tipo = 'aviso') then raise exception 'Só avisos podem ser fixados.'; end if;
    if p_acao = 'fixar' and (select count(*) from public.mural_posts where fixado and id <> p_id) >= 3 then
      raise exception 'Já há 3 avisos fixados. Desafixe um antes.';
    end if;
    update public.mural_posts set fixado = (p_acao = 'fixar') where id = p_id;
  elsif p_acao = 'bloquear' then
    if v_autor is null then raise exception 'Esta publicação é automática: não há aluno para bloquear.'; end if;
    if (select is_admin from public.perfis where id = v_autor) then raise exception 'Não dá para bloquear a equipe.'; end if;
    insert into public.mural_bloqueios (user_id) values (v_autor) on conflict do nothing;
  else raise exception 'Pedido inválido.';
  end if;
  return jsonb_build_object('status', 'sucesso');
end $$;

create or replace function public.mural_excluir(p_alvo text, p_id bigint) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare uid uuid := public.exigir_acesso(); adm boolean := public.eh_admin();
begin
  if p_alvo = 'post' and adm and exists (select 1 from public.mural_posts m where m.id = p_id and m.tipo = 'noticia') then
    update public.mural_posts set oculto = true where id = p_id;
  elsif p_alvo = 'post' then
    delete from public.mural_posts m where m.id = p_id and (m.user_id = uid or adm);
  elsif p_alvo = 'comentario' then
    delete from public.mural_comentarios c where c.id = p_id and (c.user_id = uid or adm);
  else raise exception 'Pedido inválido.';
  end if;
  if not found then raise exception 'Não encontrado, ou já foi excluído.'; end if;
  return jsonb_build_object('status', 'sucesso');
end $$;

revoke all on function public.mural_post_json(public.mural_posts, uuid, boolean), public.mural_noticias_recentes(),
  public.mural_publicar_noticias(jsonb) from public, anon, authenticated;
grant execute on function public.mural_noticias_recentes(), public.mural_publicar_noticias(jsonb) to service_role;
revoke all on function public.mural_novidades(bigint), public.mural_moderar(text, bigint, text), public.mural_excluir(text, bigint) from public, anon;
grant execute on function public.mural_novidades(bigint), public.mural_moderar(text, bigint, text), public.mural_excluir(text, bigint) to authenticated;

-- ========================= CONFERÊNCIA =========================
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
grant execute on function public.t_ok(boolean, text), public.t_erro(text, text) to anon, authenticated, service_role;

insert into auth.users (id, email, raw_user_meta_data) values
  ('00000000-0000-0000-0000-0000000f1001', 'noticia1@teste-mural.ex', '{"nickname":"NoticiaTeste1"}'), ('00000000-0000-0000-0000-0000000f1002', 'noticia2@teste-mural.ex', '{"nickname":"NoticiaTeste2"}');
update public.perfis set is_admin = true where id = '00000000-0000-0000-0000-0000000f1002';
delete from public.mural_posts where tipo = 'noticia';
create temp table t_id (nome text primary key, id bigint);
grant all on t_id to authenticated;

-- Aluno e visitante não publicam notícia
set role anon;
select public.t_erro($$select public.mural_publicar_noticias('[]')$$, 'permission denied');
set role authenticated;
set request.jwt.claim.sub = '00000000-0000-0000-0000-0000000f1001';
select public.t_erro($$select public.mural_publicar_noticias('[]')$$, 'permission denied');
select public.t_erro($$select public.mural_noticias_recentes()$$, 'permission denied');
select public.t_erro($$select public.mural_publicar('noticia', 'falsa')$$, 'Tipo de publicação inválido');
select public.t_ok(not (public.mural_novidades(0) ->> 'noticiasHoje')::boolean, 'ainda sem notícias hoje');
reset role;

-- O Radar publica uma vez por dia e recusa link estranho
set role service_role;
select public.t_erro($$select public.mural_publicar_noticias('[{"titulo":"Notícia com link ruim","link":"javascript:alert(1)","fonte":"X"}]')$$, 'Nenhuma notícia válida');
select public.t_ok((public.mural_publicar_noticias('[{"titulo":"Edital <b>TCE</b> publicado","link":"https://ex.com/a?x=1&y=2","fonte":"Jornal"},{"titulo":"Link ruim aqui","link":"http://ex.com","fonte":"X"},{"titulo":"Edital TJ publicado","link":"https://ex.com/b","fonte":"Jornal"}]') ->> 'publicou')::boolean, 'publicou');
select public.t_ok(not (public.mural_publicar_noticias('[{"titulo":"Segunda do dia","link":"https://ex.com/c","fonte":"Jornal"}]') ->> 'publicou')::boolean, 'só uma por dia');
select public.t_ok((j ->> 'hoje')::boolean and jsonb_array_length(j -> 'titulos') = 2, 'títulos recentes') from (select public.mural_noticias_recentes() j) x;
reset role;
insert into t_id select 'n', id from public.mural_posts where tipo = 'noticia';

-- O aluno lê, apoia e comenta
set role authenticated;
select public.t_ok(p ->> 'autor' = 'Radar de Editais' and not (p ->> 'meu')::boolean and jsonb_array_length(p -> 'noticias') = 2 and p -> 'noticias' -> 0 ->> 'titulo' not like '%<%'
  and p -> 'noticias' -> 0 ->> 'link' = 'https://ex.com/a?x=1&y=2', 'notícia no Mural') from (select public.mural_feed('noticia', null) -> 'posts' -> 0 p) x;
select public.t_ok((j ->> 'noticiasHoje')::boolean and (j ->> 'novas')::int >= 1, 'conta como novidade') from (select public.mural_novidades(0) j) x;
select public.t_ok((public.mural_apoiar(id) ->> 'apoios')::int = 1, 'apoiar notícia') from t_id;
select public.t_ok(public.mural_comentar(id, 'Boa!') ->> 'status' = 'sucesso', 'comentar notícia') from t_id;
select public.t_erro('select public.mural_excluir(''post'', (select id from t_id))', 'Não encontrado');
select public.t_ok(public.mural_publicar('conversa', 'segue funcionando') -> 'post' ->> 'autor' = 'NoticiaTeste1', 'conversa continua com autor');

-- Equipe
set request.jwt.claim.sub = '00000000-0000-0000-0000-0000000f1002';
select public.t_erro('select public.mural_moderar(''post'', (select id from t_id), ''bloquear'')', 'não há aluno para bloquear');
select public.t_erro('select public.mural_moderar(''post'', -1, ''ocultar'')', 'Não encontrado');
select public.t_ok(public.mural_moderar('post', id, 'ocultar') ->> 'status' = 'sucesso', 'ocultar notícia') from t_id;
select public.t_ok(public.mural_moderar('post', id, 'mostrar') ->> 'status' = 'sucesso', 'mostrar notícia') from t_id;
select public.t_ok(public.mural_excluir('post', id) ->> 'status' = 'sucesso', 'excluir só oculta') from t_id;
select public.t_ok((public.mural_novidades(0) ->> 'noticiasHoje')::boolean, 'não publica de novo no mesmo dia');
reset role;

select 'NOTICIAS DO MURAL TESTES OK' as resultado;
rollback;
