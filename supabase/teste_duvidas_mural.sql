-- =====================================================================
-- ENSAIO da fase 14 (dúvidas por matéria e aviso de resposta). Rode ANTES de fase14_duvidas_mural.sql.
-- Aplica tudo, confere e desfaz no final: nada fica gravado.
-- Esperado: DUVIDAS DO MURAL TESTES OK
-- =====================================================================
begin;


-- 1. Tabelas
alter table public.mural_posts add column if not exists materia text;
alter table public.mural_posts add column if not exists resolvida boolean not null default false;
alter table public.mural_posts drop constraint if exists mural_posts_tipo_check;
alter table public.mural_posts add constraint mural_posts_tipo_check check (tipo in ('dia', 'conversa', 'aviso', 'noticia', 'duvida'));
alter table public.mural_posts drop constraint if exists mural_posts_materia_check;
alter table public.mural_posts add constraint mural_posts_materia_check check ((tipo = 'duvida') = (materia is not null) and char_length(materia) between 2 and 120);
create index if not exists mural_duvidas_materia on public.mural_posts (lower(materia), id) where tipo = 'duvida';
alter table public.mural_comentarios drop constraint if exists mural_comentarios_texto_check;
alter table public.mural_comentarios add constraint mural_comentarios_texto_check check (char_length(texto) between 1 and 1500);

-- Até qual comentário cada aluno já viu nos avisos de resposta
create table if not exists public.mural_vistos (
  user_id       uuid primary key references public.perfis(id) on delete cascade,
  comentario_id bigint not null default 0
);
alter table public.mural_vistos enable row level security;
revoke all on public.mural_vistos from anon, authenticated;
grant select, insert, update, delete on public.mural_vistos to service_role;

-- 2. Leitura
create or replace function public.mural_post_json(m public.mural_posts, p_uid uuid, p_adm boolean) returns jsonb
language sql stable security definer set search_path = '' as $$
  select jsonb_build_object(
    'id', m.id, 'tipo', m.tipo, 'texto', m.texto, 'autor', coalesce(p.nickname, 'Radar de Editais'), 'equipe', coalesce(p.is_admin, false),
    'meu', coalesce(m.user_id = p_uid, false),
    'questoes', m.questoes, 'acertos', m.acertos, 'minutos', m.minutos, 'dia', to_char(m.dia, 'DD/MM'), 'noticias', m.noticias,
    'materia', m.materia, 'resolvida', m.resolvida,
    'fixado', m.fixado, 'oculto', m.oculto, 'em', (extract(epoch from m.criado_em) * 1000)::bigint,
    'apoios', (select count(*) from public.mural_apoios a where a.post_id = m.id),
    'apoiei', exists (select 1 from public.mural_apoios a where a.post_id = m.id and a.user_id = p_uid),
    'comentarios', (select count(*) from public.mural_comentarios c where c.post_id = m.id and (not c.oculto or p_adm or c.user_id = p_uid)))
  from (select 1) um left join public.perfis p on p.id = m.user_id
$$;

-- Dúvidas, de todas as matérias ou de uma só. A primeira página traz também as matérias que têm dúvida.
create or replace function public.mural_duvidas(p_materia text default null, p_abertas boolean default false, p_antes bigint default null) returns jsonb
language plpgsql stable security definer set search_path = '' as $$
declare
  uid uuid := public.exigir_acesso();
  adm boolean := public.eh_admin();
  v_posts jsonb; v_mat jsonb := '[]'::jsonb;
begin
  select coalesce(jsonb_agg(public.mural_post_json(x.linha, uid, adm) order by x.id desc), '[]'::jsonb) into v_posts
    from (select m as linha, m.id from public.mural_posts m
           where m.tipo = 'duvida' and (p_antes is null or m.id < p_antes)
             and (coalesce(p_materia, '') = '' or lower(m.materia) = lower(p_materia))
             and (not coalesce(p_abertas, false) or not m.resolvida)
             and (not m.oculto or adm or m.user_id = uid)
           order by m.id desc limit 21) x;
  if p_antes is null then
    select coalesce(jsonb_agg(jsonb_build_object('nome', y.nome, 'abertas', y.abertas) order by lower(y.nome)), '[]'::jsonb) into v_mat
      from (select min(m.materia) as nome, count(*) filter (where not m.resolvida) as abertas
              from public.mural_posts m where m.tipo = 'duvida' and not m.oculto group by lower(m.materia)) y;
  end if;
  return jsonb_build_object('status', 'sucesso', 'admin', adm,
    'bloqueado', exists (select 1 from public.mural_bloqueios b where b.user_id = uid),
    'fixados', '[]'::jsonb, 'materias', v_mat,
    'mais', jsonb_array_length(v_posts) > 20,
    'posts', case when jsonb_array_length(v_posts) > 20 then v_posts - 20 else v_posts end);
end $$;

-- Uma publicação só (aberta pelo aviso de resposta)
create or replace function public.mural_post(p_id bigint) returns jsonb
language plpgsql stable security definer set search_path = '' as $$
declare
  uid uuid := public.exigir_acesso();
  adm boolean := public.eh_admin();
  v_post jsonb;
begin
  select public.mural_post_json(m, uid, adm) into v_post from public.mural_posts m
   where m.id = p_id and (not m.oculto or adm or m.user_id = uid);
  if v_post is null then raise exception 'Esta publicação não está mais no Mural.'; end if;
  return jsonb_build_object('status', 'sucesso', 'admin', adm, 'post', v_post);
end $$;

-- 3. Escrita
create or replace function public.mural_perguntar(p_materia text, p_texto text) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  uid uuid := public.mural_exigir_escrita();
  adm boolean := public.eh_admin();
  v_materia text := btrim(regexp_replace(public.texto_mural(p_materia), '\s+', ' ', 'g'));
  v_texto text := public.texto_mural(p_texto);
  m public.mural_posts%rowtype;
begin
  if char_length(v_materia) not between 2 and 120 then raise exception 'Escolha a matéria da dúvida.'; end if;
  if char_length(v_texto) < 10 then raise exception 'Explique a dúvida com um pouco mais de detalhe.'; end if;
  if char_length(v_texto) > 1000 then raise exception 'Texto muito longo (até 1.000 caracteres).'; end if;
  if not adm and exists (select 1 from public.mural_posts x where x.user_id = uid and x.texto = v_texto and x.criado_em > now() - interval '1 day') then
    raise exception 'Você já publicou este texto hoje.';
  end if;
  if not adm and (select count(*) from public.mural_posts x where x.user_id = uid and x.criado_em > now() - interval '1 day') >= 5 then
    raise exception 'Limite de 5 publicações por dia. Você ainda pode comentar.';
  end if;
  insert into public.mural_posts (user_id, tipo, texto, materia) values (uid, 'duvida', v_texto, v_materia) returning * into m;
  return jsonb_build_object('status', 'sucesso', 'post', public.mural_post_json(m, uid, adm));
end $$;

create or replace function public.mural_resolver(p_id bigint, p_resolvida boolean) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare uid uuid := public.exigir_acesso(); adm boolean := public.eh_admin();
begin
  update public.mural_posts m set resolvida = coalesce(p_resolvida, false)
   where m.id = p_id and m.tipo = 'duvida' and (m.user_id = uid or adm);
  if not found then raise exception 'Só quem perguntou pode mudar esta dúvida.'; end if;
  return jsonb_build_object('status', 'sucesso', 'resolvida', coalesce(p_resolvida, false));
end $$;

create or replace function public.mural_comentar(p_id bigint, p_texto text) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  uid uuid := public.mural_exigir_escrita();
  v_texto text := public.texto_mural(p_texto);
  v_tipo text;
  c public.mural_comentarios%rowtype;
begin
  select m.tipo into v_tipo from public.mural_posts m where m.id = p_id and not m.oculto;
  if v_tipo is null then raise exception 'Esta publicação não está mais no Mural.'; end if;
  if char_length(v_texto) < 1 then raise exception 'Escreva algo antes de comentar.'; end if;
  if v_tipo = 'duvida' and char_length(v_texto) > 1500 then raise exception 'Resposta muito longa (até 1.500 caracteres).'; end if;
  if v_tipo <> 'duvida' and char_length(v_texto) > 500 then raise exception 'Comentário muito longo (até 500 caracteres).'; end if;
  if not public.eh_admin() and (select count(*) from public.mural_comentarios x where x.user_id = uid and x.criado_em > now() - interval '1 day') >= 40 then
    raise exception 'Limite de 40 comentários por dia.';
  end if;
  insert into public.mural_comentarios (post_id, user_id, texto) values (p_id, uid, v_texto) returning * into c;
  return jsonb_build_object('status', 'sucesso', 'comentario', public.mural_comentario_json(c, uid));
end $$;

-- 4. Avisos de resposta: comentários de outras pessoas nas minhas publicações
--    e nas dúvidas em que eu já tinha respondido. Uso interno.
create or replace function public.mural_respostas_para(p_uid uuid) returns setof public.mural_comentarios
language sql stable security definer set search_path = '' as $$
  select c.* from public.mural_comentarios c join public.mural_posts m on m.id = c.post_id
   where c.user_id <> p_uid and not c.oculto and not m.oculto
     and (m.user_id = p_uid
          or (m.tipo = 'duvida' and exists (select 1 from public.mural_comentarios e
                                             where e.post_id = c.post_id and e.user_id = p_uid and not e.oculto and e.id < c.id)))
$$;

create or replace function public.mural_respostas() returns jsonb
language plpgsql stable security definer set search_path = '' as $$
declare
  uid uuid := public.exigir_acesso();
  v_visto bigint := coalesce((select v.comentario_id from public.mural_vistos v where v.user_id = uid), 0);
begin
  return jsonb_build_object('status', 'sucesso', 'respostas', coalesce((
    select jsonb_agg(jsonb_build_object('id', r.id, 'post', r.post_id, 'autor', p.nickname, 'equipe', p.is_admin, 'texto', left(r.texto, 200),
                                        'tipo', m.tipo, 'materia', m.materia, 'minha', coalesce(m.user_id = uid, false), 'nova', r.id > v_visto,
                                        'em', (extract(epoch from r.criado_em) * 1000)::bigint) order by r.id desc)
      from (select * from public.mural_respostas_para(uid) x order by x.id desc limit 30) r
      join public.mural_posts m on m.id = r.post_id join public.perfis p on p.id = r.user_id), '[]'::jsonb));
end $$;

create or replace function public.mural_respostas_vistas(p_ate bigint) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  uid uuid := public.exigir_acesso();
  v_ate bigint := least(greatest(coalesce(p_ate, 0), 0), coalesce((select max(c.id) from public.mural_comentarios c), 0));
begin
  insert into public.mural_vistos as v (user_id, comentario_id) values (uid, v_ate)
  on conflict (user_id) do update set comentario_id = greatest(v.comentario_id, excluded.comentario_id);
  return jsonb_build_object('status', 'sucesso');
end $$;

create or replace function public.mural_novidades(p_desde bigint) returns jsonb
language plpgsql stable security definer set search_path = '' as $$
declare
  uid uuid := public.exigir_acesso();
  adm boolean := public.eh_admin();
  v_visto bigint := coalesce((select v.comentario_id from public.mural_vistos v where v.user_id = uid), 0);
begin
  return jsonb_build_object('status', 'sucesso', 'admin', adm,
    'noticiasHoje', exists (select 1 from public.mural_posts m where m.tipo = 'noticia' and m.dia = public.hoje_br()),
    'novas', (select count(*) from (select 1 from public.mural_posts m
               where m.id > coalesce(p_desde, 0) and m.user_id is distinct from uid and not m.oculto limit 99) x),
    'respostas', (select count(*) from (select 1 from public.mural_respostas_para(uid) r where r.id > v_visto limit 99) x),
    'denuncias', case when adm then
        (select count(*) from public.mural_posts m where not m.revisado and exists (select 1 from public.mural_denuncias d where d.post_id = m.id))
      + (select count(*) from public.mural_comentarios c where not c.revisado and exists (select 1 from public.mural_denuncias d where d.comentario_id = c.id))
      else 0 end);
end $$;

revoke all on function public.mural_post_json(public.mural_posts, uuid, boolean), public.mural_respostas_para(uuid) from public, anon, authenticated;
revoke all on function public.mural_duvidas(text, boolean, bigint), public.mural_post(bigint), public.mural_perguntar(text, text),
  public.mural_resolver(bigint, boolean), public.mural_comentar(bigint, text), public.mural_respostas(), public.mural_respostas_vistas(bigint),
  public.mural_novidades(bigint) from public, anon;
grant execute on function public.mural_duvidas(text, boolean, bigint), public.mural_post(bigint), public.mural_perguntar(text, text),
  public.mural_resolver(bigint, boolean), public.mural_comentar(bigint, text), public.mural_respostas(), public.mural_respostas_vistas(bigint),
  public.mural_novidades(bigint) to authenticated;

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
  ('00000000-0000-0000-0000-0000000f2001', 'duvida1@teste-mural.ex', '{"nickname":"DuvidaTeste1"}'), ('00000000-0000-0000-0000-0000000f2002', 'duvida2@teste-mural.ex', '{"nickname":"DuvidaTeste2"}'),
  ('00000000-0000-0000-0000-0000000f2003', 'duvida3@teste-mural.ex', '{"nickname":"DuvidaTeste3"}');
update public.perfis set is_admin = true where id = '00000000-0000-0000-0000-0000000f2003';
create temp table t_id (nome text primary key, id bigint);
grant all on t_id to authenticated;

set role anon;
select public.t_erro($$select public.mural_duvidas()$$, 'permission denied');
select public.t_erro($$select public.mural_respostas()$$, 'permission denied');
select public.t_erro($$select public.mural_perguntar('Teste', 'texto da dúvida')$$, 'permission denied');
set role authenticated;
set request.jwt.claim.sub = '00000000-0000-0000-0000-0000000f2001';
select public.t_erro($$select public.mural_respostas_para('00000000-0000-0000-0000-0000000f2002')$$, 'permission denied');
select public.t_erro($$select * from public.mural_vistos$$, 'permission denied');

-- Perguntar
select public.t_erro($$select public.mural_perguntar('', 'Qual a diferença entre dolo e culpa?')$$, 'Escolha a matéria');
select public.t_erro($$select public.mural_perguntar('Matéria Teste', 'oi?')$$, 'mais de detalhe');
select public.t_erro($$select public.mural_perguntar('Matéria Teste', repeat('a', 1001))$$, 'muito longo');
insert into t_id select 'd', (public.mural_perguntar('  Matéria   Teste ', 'Qual a diferença entre <b>dolo</b> e culpa?') -> 'post' ->> 'id')::bigint;
select public.t_erro($$select public.mural_perguntar('Matéria Teste', 'Qual a diferença entre <b>dolo</b> e culpa?')$$, 'já publicou');
insert into t_id select 'c', (public.mural_publicar('conversa', 'conversa comum do teste') -> 'post' ->> 'id')::bigint;
select public.t_ok(p ->> 'materia' = 'Matéria Teste' and p ->> 'tipo' = 'duvida' and not (p ->> 'resolvida')::boolean and p ->> 'texto' not like '%<%' and (p ->> 'meu')::boolean, 'dúvida na matéria')
  from (select public.mural_duvidas('MATÉRIA TESTE') -> 'posts' -> 0 p) x;
select public.t_ok(jsonb_array_length(public.mural_duvidas('Outra Matéria Teste') -> 'posts') = 0, 'outra matéria vazia');
select public.t_ok(exists (select 1 from jsonb_array_elements(public.mural_duvidas() -> 'materias') m where m ->> 'nome' = 'Matéria Teste' and (m ->> 'abertas')::int = 1), 'contagem por matéria');
select public.t_ok(public.mural_feed('duvida', null) -> 'posts' -> 0 ->> 'materia' = 'Matéria Teste', 'dúvida também no feed');
select public.t_ok((public.mural_novidades(0) ->> 'respostas')::int = 0, 'sem respostas ainda');

-- Responder
set request.jwt.claim.sub = '00000000-0000-0000-0000-0000000f2002';
select public.t_ok(public.mural_comentar(id, repeat('r', 1500)) ->> 'status' = 'sucesso', 'resposta longa na dúvida') from t_id where nome = 'd';
select public.t_erro('select public.mural_comentar((select id from t_id where nome = ''d''), repeat(''r'', 1501))', 'Resposta muito longa');
select public.t_erro('select public.mural_comentar((select id from t_id where nome = ''c''), repeat(''r'', 501))', 'Comentário muito longo');
select public.t_ok(public.mural_comentar(id, 'comentário na conversa') ->> 'status' = 'sucesso', 'comentar conversa') from t_id where nome = 'c';
select public.t_erro('select public.mural_resolver((select id from t_id where nome = ''d''), true)', 'Só quem perguntou');
select public.t_ok((public.mural_novidades(0) ->> 'respostas')::int = 0, 'minha própria resposta não avisa');

-- Avisos de quem perguntou
set request.jwt.claim.sub = '00000000-0000-0000-0000-0000000f2001';
select public.t_ok((public.mural_novidades(0) ->> 'respostas')::int = 2, 'duas respostas novas');
select public.t_ok(jsonb_array_length(r) = 2 and r -> 0 ->> 'tipo' = 'conversa' and r -> 1 ->> 'materia' = 'Matéria Teste' and (r -> 1 ->> 'minha')::boolean and (r -> 1 ->> 'nova')::boolean
  and r -> 1 ->> 'autor' = 'DuvidaTeste2' and char_length(r -> 1 ->> 'texto') = 200, 'lista de respostas') from (select public.mural_respostas() -> 'respostas' r) x;
select public.t_ok(public.mural_respostas_vistas((public.mural_respostas() -> 'respostas' -> 0 ->> 'id')::bigint) ->> 'status' = 'sucesso', 'marcar vistas');
select public.t_ok((public.mural_novidades(0) ->> 'respostas')::int = 0, 'contador zerou');
select public.t_ok(public.mural_respostas_vistas(0) ->> 'status' = 'sucesso' and (public.mural_novidades(0) ->> 'respostas')::int = 0, 'visto não volta atrás');
select public.t_ok(public.mural_comentar(id, 'Entendi, obrigado!') ->> 'status' = 'sucesso', 'quem perguntou responde') from t_id where nome = 'd';
select public.t_ok(public.mural_comentar(id, 'valeu') ->> 'status' = 'sucesso', 'quem conversou responde') from t_id where nome = 'c';

-- Quem já respondeu a dúvida é avisado (na conversa comum, não)
set request.jwt.claim.sub = '00000000-0000-0000-0000-0000000f2002';
select public.t_ok((public.mural_novidades(0) ->> 'respostas')::int = 1 and not (public.mural_respostas() -> 'respostas' -> 0 ->> 'minha')::boolean, 'aviso para quem respondeu');
select public.t_ok(public.mural_post(id) -> 'post' ->> 'id' = id::text, 'abrir uma publicação') from t_id where nome = 'd';

-- Resolver
set request.jwt.claim.sub = '00000000-0000-0000-0000-0000000f2001';
select public.t_ok((public.mural_resolver(id, true) ->> 'resolvida')::boolean, 'resolver') from t_id where nome = 'd';
select public.t_ok(jsonb_array_length(public.mural_duvidas('Matéria Teste', true) -> 'posts') = 0 and jsonb_array_length(public.mural_duvidas('Matéria Teste', false) -> 'posts') = 1, 'filtro de abertas');
select public.t_erro('select public.mural_resolver((select id from t_id where nome = ''c''), true)', 'Só quem perguntou');

-- Equipe: reabre, oculta; o oculto some dos avisos
set request.jwt.claim.sub = '00000000-0000-0000-0000-0000000f2003';
select public.t_ok(not (public.mural_resolver(id, false) ->> 'resolvida')::boolean, 'equipe reabre') from t_id where nome = 'd';
select public.t_ok(public.mural_moderar('post', id, 'ocultar') ->> 'status' = 'sucesso', 'ocultar') from t_id where nome = 'd';
set request.jwt.claim.sub = '00000000-0000-0000-0000-0000000f2002';
select public.t_erro('select public.mural_post((select id from t_id where nome = ''d''))', 'não está mais no Mural');
select public.t_ok((public.mural_novidades(0) ->> 'respostas')::int = 0, 'oculto não avisa');
reset role;

select 'DUVIDAS DO MURAL TESTES OK' as resultado;
rollback;
