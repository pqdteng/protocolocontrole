-- =====================================================================
-- FASE 21: aviso de edital novo no Mural e notificação a quem pediu (v29-119)
-- ENSAIO da fase21_avisos_edital.sql: não grava nada (termina em rollback).
-- Esperado: AVISOS DE EDITAL TESTES OK
-- =====================================================================
begin isolation level repeatable read;

-- Foto do que já existe, para conferir no fim que nada mudou
create temp table t_foto on commit drop as
select (select count(*) from public.perfis) as contas, (select count(*) from public.mural_posts) as posts, (select count(*) from public.editais_base) as editais,
       (select md5(coalesce(string_agg(concat_ws('|', id, user_id, concurso, status, criado_em, respondido_em), ';' order by id), '')) from public.pedidos_editais) as pedidos;

-- 1. Colunas novas
do $$ begin
  if not exists (select 1 from information_schema.columns where table_schema = 'public' and table_name = 'pedidos_editais' and column_name = 'visto_em') then
    alter table public.pedidos_editais add column visto_em timestamptz;      -- quando o aluno fechou o aviso da resposta
    update public.pedidos_editais set visto_em = respondido_em where status <> 'Pendente';  -- respostas antigas não viram aviso
  end if;
end $$;
alter table public.pedidos_editais add column if not exists edital  text;     -- nome do edital que atendeu o pedido
alter table public.pedidos_editais add column if not exists marcar  boolean not null default false;  -- o aluno deixou marcar o apelido no Mural
alter table public.pedidos_editais add column if not exists post_id bigint references public.mural_posts(id) on delete set null;
create index if not exists pedidos_post on public.pedidos_editais (post_id) where post_id is not null;
alter table public.mural_posts add column if not exists edital text;          -- só nos avisos de edital novo

-- 2. Mural: o aviso mostra o botão do edital e quem pediu. Só aparece quem deixou, é maior de 18 e não está bloqueado.
create or replace function public.pode_marcar_no_mural(p_uid uuid) returns boolean
language sql stable security definer set search_path = '' as $$
  select coalesce(public.situacao_idade(p_uid) = 'ok', false) and not exists (select 1 from public.mural_bloqueios b where b.user_id = p_uid)
$$;

create or replace function public.mural_post_json(m public.mural_posts, p_uid uuid, p_adm boolean) returns jsonb
language sql stable security definer set search_path = '' as $$
  select jsonb_build_object(
    'id', m.id, 'tipo', m.tipo, 'texto', m.texto, 'autor', coalesce(p.nickname, 'Radar de Editais'), 'equipe', coalesce(p.is_admin, false),
    'meu', coalesce(m.user_id = p_uid, false),
    'questoes', m.questoes, 'acertos', m.acertos, 'minutos', m.minutos, 'dia', to_char(m.dia, 'DD/MM'), 'noticias', m.noticias,
    'materia', m.materia, 'resolvida', m.resolvida, 'edital', m.edital,
    'marcados', case when m.edital is null then '[]'::jsonb else coalesce((
        select jsonb_agg(x.nickname order by x.nickname) from (
          select distinct a.nickname from public.pedidos_editais pe join public.perfis a on a.id = pe.user_id
           where pe.post_id = m.id and pe.marcar and public.pode_marcar_no_mural(a.id)) x), '[]'::jsonb) end,
    'fixado', m.fixado, 'oculto', m.oculto, 'em', (extract(epoch from m.criado_em) * 1000)::bigint,
    'apoios', (select count(*) from public.mural_apoios a where a.post_id = m.id),
    'apoiei', exists (select 1 from public.mural_apoios a where a.post_id = m.id and a.user_id = p_uid),
    'comentarios', (select count(*) from public.mural_comentarios c where c.post_id = m.id and (not c.oculto or p_adm or c.user_id = p_uid)))
  from (select 1) um left join public.perfis p on p.id = m.user_id
$$;

-- 3. Pedido do aluno, agora com a permissão para marcar (o site antigo continua funcionando sem ela)
drop function if exists public.solicitar_edital(text);
create or replace function public.solicitar_edital(p_concurso text, p_marcar boolean default false) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare uid uuid := public.exigir_acesso(); c text := public.limpar_texto(p_concurso, 200);
begin
  if char_length(c) < 3 then raise exception 'Informe o nome do concurso e o cargo.'; end if;
  perform pg_advisory_xact_lock(hashtext(uid::text));
  if exists (select 1 from public.pedidos_editais
              where user_id = uid and status = 'Pendente' and lower(concurso) = lower(c)) then
    raise exception 'Você já pediu este edital. Ele está aguardando mapeamento.';
  end if;
  if (select count(*) from public.pedidos_editais where user_id = uid and status = 'Pendente') >= 5 then
    raise exception 'Você já tem 5 pedidos aguardando. Espere algum ser respondido.';
  end if;
  insert into public.pedidos_editais (user_id, concurso, marcar)
  values (uid, c, coalesce(p_marcar, false) and public.pode_marcar_no_mural(uid));
  return jsonb_build_object('status', 'sucesso', 'pedidos', public.meus_pedidos());
end $$;

-- 4. Painel do administrador: pendentes e os mapeados há até 30 dias que ainda não saíram no Mural
create or replace function public.pedidos_admin() returns jsonb
language plpgsql stable security definer set search_path = '' as $$
begin
  if not public.eh_admin() then return null; end if;
  return jsonb_build_object(
    'pendentes', (select count(*) from public.pedidos_editais where status = 'Pendente'),
    'lista', coalesce((select jsonb_agg(x order by x.ordem desc) from (
       select pe.id, pe.id as ordem,
              to_char(pe.criado_em at time zone 'America/Sao_Paulo', 'DD/MM/YYYY HH24:MI') as data,
              p.email, p.nickname as apelido, pe.marcar and public.pode_marcar_no_mural(p.id) as marcar,
              pe.concurso, pe.status, '' as respondido
         from public.pedidos_editais pe join public.perfis p on p.id = pe.user_id
        where pe.status = 'Pendente'
        order by pe.id desc limit 50) x), '[]'),
    'mapeados', coalesce((select jsonb_agg(x order by x.ordem desc) from (
       select pe.id, pe.id as ordem,
              to_char(pe.criado_em at time zone 'America/Sao_Paulo', 'DD/MM/YYYY HH24:MI') as data,
              p.email, p.nickname as apelido, pe.marcar and public.pode_marcar_no_mural(p.id) as marcar,
              pe.concurso, pe.status, pe.edital,
              to_char(pe.respondido_em at time zone 'America/Sao_Paulo', 'DD/MM/YYYY') as respondido
         from public.pedidos_editais pe join public.perfis p on p.id = pe.user_id
        where pe.status = 'Mapeado' and pe.post_id is null and pe.respondido_em > now() - interval '30 days'
        order by pe.id desc limit 20) x), '[]'));
end $$;

-- Responder sem publicar (Recusado, ou Mapeado pelo site antigo). Toda resposta nova vira aviso para o aluno.
create or replace function public.atualizar_pedido(p_id bigint, p_status text) returns jsonb
language plpgsql security definer set search_path = '' as $$
begin
  if not public.eh_admin() then raise exception 'Ação restrita ao administrador.'; end if;
  if p_status not in ('Pendente', 'Mapeado', 'Recusado') then raise exception 'Status inválido.'; end if;
  update public.pedidos_editais
     set status = p_status, respondido_em = case when p_status = 'Pendente' then null else now() end, visto_em = null
   where id = p_id;
  if not found then raise exception 'Pedido não encontrado.'; end if;
  return jsonb_build_object('status', 'sucesso', 'pedidosAdmin', public.pedidos_admin());
end $$;

-- Publica o aviso do edital. Se ele já saiu no Mural há menos de 30 dias, usa a mesma publicação. Uso interno.
create or replace function public.publicar_edital_no_mural(p_uid uuid, p_edital text, p_texto text) returns bigint
language plpgsql security definer set search_path = '' as $$
declare v_id bigint; v_texto text := public.texto_mural(p_texto);
begin
  perform pg_advisory_xact_lock(hashtext('edital-mural:' || p_edital));
  select m.id into v_id from public.mural_posts m
   where m.edital = p_edital and not m.oculto and m.criado_em > now() - interval '30 days' order by m.id desc limit 1;
  if v_id is not null then return v_id; end if;
  if char_length(v_texto) < 2 then raise exception 'Escreva o texto do aviso.'; end if;
  if char_length(v_texto) > 1000 then raise exception 'Texto muito longo (até 1.000 caracteres).'; end if;
  insert into public.mural_posts (user_id, tipo, texto, edital) values (p_uid, 'aviso', v_texto, p_edital) returning id into v_id;
  return v_id;
end $$;

-- Atender um pedido: marca como Mapeado, avisa o aluno e, se quiser, publica no Mural.
-- Sem pedido (p_id nulo): só anuncia o edital no Mural.
create or replace function public.atender_pedido(p_id bigint, p_edital text, p_publicar boolean, p_texto text) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  uid uuid := public.exigir_acesso();
  pe public.pedidos_editais%rowtype;
  v_post bigint; v_ultimo bigint;
begin
  if not public.eh_admin() then raise exception 'Ação restrita ao administrador.'; end if;
  if not exists (select 1 from public.editais_base e where e.concurso = p_edital) then
    raise exception 'Escolha um edital que já está na plataforma.';
  end if;
  if p_id is not null then
    select * into pe from public.pedidos_editais where id = p_id for update;
    if not found then raise exception 'Pedido não encontrado.'; end if;
    if pe.status = 'Recusado' or pe.post_id is not null then raise exception 'Este pedido já foi respondido. Recarregue a página.'; end if;
  elsif not coalesce(p_publicar, false) then
    raise exception 'Nada para publicar.';
  end if;
  select coalesce(max(id), 0) into v_ultimo from public.mural_posts;
  if coalesce(p_publicar, false) then v_post := public.publicar_edital_no_mural(uid, p_edital, p_texto); end if;
  if p_id is not null then
    update public.pedidos_editais
       set status = 'Mapeado', edital = p_edital, respondido_em = now(), visto_em = null, post_id = v_post
     where id = p_id;
  end if;
  return jsonb_build_object('status', 'sucesso', 'publicado', v_post is not null, 'repetido', coalesce(v_post <= v_ultimo, false),
                            'pedidosAdmin', public.pedidos_admin());
end $$;

-- 5. Aviso só para quem pediu: respostas que ele ainda não viu
create or replace function public.avisos_de_pedidos() returns jsonb
language plpgsql stable security definer set search_path = '' as $$
declare uid uuid := public.exigir_acesso();
begin
  return jsonb_build_object('status', 'sucesso', 'avisos', coalesce((
    select jsonb_agg(jsonb_build_object('id', x.id, 'concurso', x.concurso, 'status', x.status, 'edital', x.edital) order by x.id desc)
      from (select * from public.pedidos_editais pe
             where pe.user_id = uid and pe.status <> 'Pendente' and pe.visto_em is null order by pe.id desc limit 10) x), '[]'::jsonb));
end $$;

create or replace function public.avisos_de_pedidos_vistos(p_ids bigint[]) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare uid uuid := public.exigir_acesso();
begin
  update public.pedidos_editais set visto_em = now()
   where user_id = uid and id = any (coalesce(p_ids, '{}')) and status <> 'Pendente' and visto_em is null;
  return jsonb_build_object('status', 'sucesso');
end $$;

revoke all on function public.pode_marcar_no_mural(uuid), public.mural_post_json(public.mural_posts, uuid, boolean),
  public.publicar_edital_no_mural(uuid, text, text) from public, anon, authenticated;
revoke all on function public.solicitar_edital(text, boolean), public.pedidos_admin(), public.atualizar_pedido(bigint, text),
  public.atender_pedido(bigint, text, boolean, text), public.avisos_de_pedidos(), public.avisos_de_pedidos_vistos(bigint[]) from public, anon;
grant execute on function public.solicitar_edital(text, boolean), public.pedidos_admin(), public.atualizar_pedido(bigint, text),
  public.atender_pedido(bigint, text, boolean, text), public.avisos_de_pedidos(), public.avisos_de_pedidos_vistos(bigint[]) to authenticated;

do $$ begin
  if (select (contas, posts, editais, pedidos) from t_foto) is distinct from
     (select ((select count(*) from public.perfis), (select count(*) from public.mural_posts), (select count(*) from public.editais_base),
       (select md5(coalesce(string_agg(concat_ws('|', id, user_id, concurso, status, criado_em, respondido_em), ';' order by id), '')) from public.pedidos_editais)))
  then raise exception 'ABORTADO: algo que já existia mudou. Nada foi gravado.'; end if;
end $$;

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

insert into auth.users (id, email, raw_user_meta_data) values ('00000000-0000-0000-0000-0000000f2101', 'zq211@ex.com', jsonb_build_object('nickname', 'ZqEquipe', 'termos', '1.0', 'nascimento', to_char(public.hoje_br() - interval '40 years', 'YYYY-MM-DD')));
insert into auth.users (id, email, raw_user_meta_data) values ('00000000-0000-0000-0000-0000000f2102', 'zq212@ex.com', jsonb_build_object('nickname', 'ZqMarca', 'termos', '1.0', 'nascimento', to_char(public.hoje_br() - interval '30 years', 'YYYY-MM-DD')));
insert into auth.users (id, email, raw_user_meta_data) values ('00000000-0000-0000-0000-0000000f2103', 'zq213@ex.com', jsonb_build_object('nickname', 'ZqQuieto', 'termos', '1.0', 'nascimento', to_char(public.hoje_br() - interval '30 years', 'YYYY-MM-DD')));
insert into auth.users (id, email, raw_user_meta_data) values ('00000000-0000-0000-0000-0000000f2104', 'zq214@ex.com', jsonb_build_object('nickname', 'ZqMenorzim', 'termos', '1.0', 'nascimento', to_char(public.hoje_br() - interval '17 years', 'YYYY-MM-DD')));
insert into auth.users (id, email, raw_user_meta_data) values ('00000000-0000-0000-0000-0000000f2105', 'zq215@ex.com', jsonb_build_object('nickname', 'ZqSemData'));

update public.perfis set is_admin = true where id = '00000000-0000-0000-0000-0000000f2101';
insert into public.vinculos_responsavel (menor_id, responsavel_id) values ('00000000-0000-0000-0000-0000000f2104', '00000000-0000-0000-0000-0000000f2103');
insert into public.editais_base (concurso, banca, bloco, materia, topico, link_master) values ('Zq Edital - Cargo A', 'Banca', 'B', 'Matéria', 'Assunto', ''), ('Zq Edital - Cargo B', 'Banca', 'B', 'Matéria', 'Assunto', '');
create temp table t_id (nome text primary key, id bigint) on commit drop;
grant all on t_id to authenticated;

set local role anon;
select public.t_erro($q$select public.solicitar_edital('Zq Teste', true)$q$, 'permission denied');
select public.t_erro('select public.avisos_de_pedidos()', 'permission denied');
select public.t_erro($q$select public.atender_pedido(1, 'x', true, 'x')$q$, 'permission denied');

-- Alunos pedem
reset role;
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-0000000f2102', true), set_config('request.jwt.claims', '{"sub":"00000000-0000-0000-0000-0000000f2102","role":"authenticated"}', true);
set local role authenticated;
select public.t_ok(public.solicitar_edital('Zq Pedido', true) ->> 'status' = 'sucesso', 'pede e deixa marcar');
select public.t_erro($q$select public.solicitar_edital('zq pedido', true)$q$, 'já pediu');
select public.t_erro($q$select public.atender_pedido(null, 'Zq Edital - Cargo A', true, 'oi')$q$, 'restrita');
select public.t_erro($q$select public.publicar_edital_no_mural('00000000-0000-0000-0000-0000000f2102', 'Zq Edital - Cargo A', 'oi')$q$, 'permission denied');
select public.t_erro($q$select public.pode_marcar_no_mural('00000000-0000-0000-0000-0000000f2102')$q$, 'permission denied');
select public.t_ok(public.pedidos_admin() is null, 'aluno não vê a lista de pedidos');
reset role;
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-0000000f2103', true), set_config('request.jwt.claims', '{"sub":"00000000-0000-0000-0000-0000000f2103","role":"authenticated"}', true);
set local role authenticated;
select public.t_ok(public.solicitar_edital('Zq Pedido') ->> 'status' = 'sucesso', 'pede pelo site antigo, sem marcar');
reset role;
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-0000000f2104', true), set_config('request.jwt.claims', '{"sub":"00000000-0000-0000-0000-0000000f2104","role":"authenticated"}', true);
set local role authenticated;
select public.t_ok(public.solicitar_edital('Zq Pedido', true) ->> 'status' = 'sucesso', 'menor pede');
reset role;
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-0000000f2105', true), set_config('request.jwt.claims', '{"sub":"00000000-0000-0000-0000-0000000f2105","role":"authenticated"}', true);
set local role authenticated;
select public.t_ok(public.solicitar_edital('Zq Pedido', true) ->> 'status' = 'sucesso', 'sem data de nascimento pede');
select public.t_ok(jsonb_array_length(public.avisos_de_pedidos() -> 'avisos') = 0, 'pendente não vira aviso');
reset role;
insert into t_id select p.nickname, pe.id from public.pedidos_editais pe join public.perfis p on p.id = pe.user_id where pe.concurso = 'Zq Pedido';
select public.t_ok((select array_agg(p.nickname::text) from public.pedidos_editais pe join public.perfis p on p.id = pe.user_id where pe.concurso = 'Zq Pedido' and pe.marcar) = array['ZqMarca'], 'só o adulto que deixou fica marcado');

-- Administrador atende
reset role;
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-0000000f2101', true), set_config('request.jwt.claims', '{"sub":"00000000-0000-0000-0000-0000000f2101","role":"authenticated"}', true);
set local role authenticated;
select public.t_ok((select count(*) = 4 and bool_or(x ->> 'apelido' = 'ZqMarca' and (x ->> 'marcar')::boolean) from jsonb_array_elements(public.pedidos_admin() -> 'lista') x where x ->> 'concurso' = 'Zq Pedido'), 'lista com apelido');
select public.t_erro(format('select public.atender_pedido(%s, ''Não existe'', true, ''oi'')', (select id from t_id where nome = 'ZqMarca')), 'já está na plataforma');
select public.t_erro(format('select public.atender_pedido(%s, ''Zq Edital - Cargo A'', true, '' '')', (select id from t_id where nome = 'ZqMarca')), 'Escreva o texto');
select public.t_erro(format('select public.atender_pedido(%s, ''Zq Edital - Cargo A'', true, repeat(''a'', 1001))', (select id from t_id where nome = 'ZqMarca')), 'muito longo');
select public.t_erro($q$select public.atender_pedido(-1, 'Zq Edital - Cargo A', true, 'oi')$q$, 'não encontrado');
select public.t_erro($q$select public.atender_pedido(null, 'Zq Edital - Cargo A', false, 'oi')$q$, 'Nada para publicar');
select public.t_ok(r ->> 'publicado' = 'true' and r ->> 'repetido' = 'false', 'publica') from (select public.atender_pedido((select id from t_id where nome = 'ZqMarca'), 'Zq Edital - Cargo A', true, 'Edital novo <b>na</b> plataforma') r) x;
select public.t_ok(r ->> 'publicado' = 'true' and r ->> 'repetido' = 'true', 'mesmo edital usa a mesma publicação') from (select public.atender_pedido((select id from t_id where nome = 'ZqQuieto'), 'Zq Edital - Cargo A', true, 'outro texto') r) x;
select public.t_ok(public.atender_pedido((select id from t_id where nome = 'ZqMenorzim'), 'Zq Edital - Cargo A', true, 'x y') ->> 'repetido' = 'true', 'atende o menor');
select public.t_erro(format('select public.atender_pedido(%s, ''Zq Edital - Cargo A'', true, ''oi'')', (select id from t_id where nome = 'ZqMarca')), 'já foi respondido');
select public.t_ok(public.atender_pedido((select id from t_id where nome = 'ZqSemData'), 'Zq Edital - Cargo B', false, '') ->> 'publicado' = 'false', 'atende sem publicar');
select public.t_ok((select count(*) = 1 and bool_and(x ->> 'edital' = 'Zq Edital - Cargo B') from jsonb_array_elements(public.pedidos_admin() -> 'mapeados') x where x ->> 'concurso' = 'Zq Pedido'), 'o que não saiu no Mural fica na segunda lista');
select public.t_ok((select count(*) = 1 from jsonb_array_elements(public.mural_feed('aviso') -> 'posts') p where p ->> 'edital' = 'Zq Edital - Cargo A'), 'uma publicação só');
select public.t_ok((select p -> 'marcados' = '["ZqMarca"]'::jsonb and p ->> 'texto' not like '%<%' and not (p ->> 'fixado')::boolean from jsonb_array_elements(public.mural_feed('aviso') -> 'posts') p where p ->> 'edital' = 'Zq Edital - Cargo A'), 'marca só quem deixou');
select public.t_ok(public.atender_pedido(null, 'Zq Edital - Cargo B', true, 'Anúncio sem pedido') ->> 'repetido' = 'false', 'anuncia sem pedido');
select public.t_ok(public.atender_pedido((select id from t_id where nome = 'ZqSemData'), 'Zq Edital - Cargo B', true, 'x y') ->> 'repetido' = 'true', 'mapeado antes pode ser publicado depois');

-- Cada aluno vê só o próprio aviso
reset role;
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-0000000f2102', true), set_config('request.jwt.claims', '{"sub":"00000000-0000-0000-0000-0000000f2102","role":"authenticated"}', true);
set local role authenticated;
select public.t_ok((select count(*) = 1 and bool_and(a ->> 'edital' = 'Zq Edital - Cargo A' and a ->> 'status' = 'Mapeado') from jsonb_array_elements(public.avisos_de_pedidos() -> 'avisos') a), 'aviso do aluno');
select public.avisos_de_pedidos_vistos(array(select id from t_id));
select public.t_ok(jsonb_array_length(public.avisos_de_pedidos() -> 'avisos') = 0, 'aviso fechado não volta');
reset role;
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-0000000f2103', true), set_config('request.jwt.claims', '{"sub":"00000000-0000-0000-0000-0000000f2103","role":"authenticated"}', true);
set local role authenticated;
select public.t_ok(jsonb_array_length(public.avisos_de_pedidos() -> 'avisos') = 1, 'um aluno não fecha o aviso do outro');
reset role;
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-0000000f2104', true), set_config('request.jwt.claims', '{"sub":"00000000-0000-0000-0000-0000000f2104","role":"authenticated"}', true);
set local role authenticated;
select public.t_ok(jsonb_array_length(public.avisos_de_pedidos() -> 'avisos') = 1, 'menor também é avisado');

-- Recusado também avisa
reset role;
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-0000000f2102', true), set_config('request.jwt.claims', '{"sub":"00000000-0000-0000-0000-0000000f2102","role":"authenticated"}', true);
set local role authenticated;
select public.solicitar_edital('Zq Recusado', false);
reset role;
insert into t_id select 'rec', id from public.pedidos_editais where concurso = 'Zq Recusado';
reset role;
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-0000000f2101', true), set_config('request.jwt.claims', '{"sub":"00000000-0000-0000-0000-0000000f2101","role":"authenticated"}', true);
set local role authenticated;
select public.t_ok(public.atualizar_pedido((select id from t_id where nome = 'rec'), 'Recusado') ->> 'status' = 'sucesso', 'recusa');
select public.t_erro(format('select public.atender_pedido(%s, ''Zq Edital - Cargo A'', true, ''oi'')', (select id from t_id where nome = 'rec')), 'já foi respondido');
reset role;
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-0000000f2102', true), set_config('request.jwt.claims', '{"sub":"00000000-0000-0000-0000-0000000f2102","role":"authenticated"}', true);
set local role authenticated;
select public.t_ok(public.avisos_de_pedidos() -> 'avisos' -> 0 ->> 'status' = 'Recusado', 'aviso de recusado');
reset role;

-- Bloqueado sai da marcação; publicação apagada não apaga o pedido
insert into public.mural_bloqueios (user_id) values ('00000000-0000-0000-0000-0000000f2102');
select public.t_ok((select public.mural_post_json(m, null, false) -> 'marcados' = '[]'::jsonb from public.mural_posts m where m.edital = 'Zq Edital - Cargo A'), 'bloqueado não é marcado');
delete from public.mural_posts where edital = 'Zq Edital - Cargo A';
select public.t_ok((select status = 'Mapeado' and post_id is null from public.pedidos_editais where id = (select id from t_id where nome = 'ZqMarca')), 'apagar a publicação não apaga o pedido');

select 'AVISOS DE EDITAL TESTES OK' as resultado;
rollback;
