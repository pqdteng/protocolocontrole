-- =====================================================================
-- ENSAIO da fase 12 (Mural). Rode ANTES de fase12_mural.sql.
-- Aplica tudo, confere e desfaz no final: nada fica gravado.
-- Esperado: MURAL TESTES OK
-- =====================================================================
begin;


-- 1. Tabelas
create table if not exists public.mural_posts (
  id        bigint generated always as identity primary key,
  user_id   uuid not null references public.perfis(id) on delete cascade,
  tipo      text not null check (tipo in ('dia', 'conversa', 'aviso')),
  texto     text not null default '' check (char_length(texto) <= 1000),
  dia       date not null default public.hoje_br(),
  questoes  int not null default 0,
  acertos   int not null default 0,
  minutos   int not null default 0,
  fixado    boolean not null default false,
  oculto    boolean not null default false,
  revisado  boolean not null default false,   -- a equipe já olhou: novas denúncias não ocultam sozinhas
  criado_em timestamptz not null default now()
);
create unique index if not exists mural_um_dia_por_aluno on public.mural_posts (user_id, dia) where tipo = 'dia';
create index if not exists mural_posts_autor on public.mural_posts (user_id, criado_em);

create table if not exists public.mural_comentarios (
  id        bigint generated always as identity primary key,
  post_id   bigint not null references public.mural_posts(id) on delete cascade,
  user_id   uuid not null references public.perfis(id) on delete cascade,
  texto     text not null check (char_length(texto) between 1 and 500),
  oculto    boolean not null default false,
  revisado  boolean not null default false,
  criado_em timestamptz not null default now()
);
create index if not exists mural_comentarios_post on public.mural_comentarios (post_id, id);
create index if not exists mural_comentarios_autor on public.mural_comentarios (user_id, criado_em);

create table if not exists public.mural_apoios (
  post_id bigint not null references public.mural_posts(id) on delete cascade,
  user_id uuid not null references public.perfis(id) on delete cascade,
  primary key (post_id, user_id)
);

create table if not exists public.mural_denuncias (
  id            bigint generated always as identity primary key,
  post_id       bigint references public.mural_posts(id) on delete cascade,
  comentario_id bigint references public.mural_comentarios(id) on delete cascade,
  user_id       uuid not null references public.perfis(id) on delete cascade,
  motivo        text not null default '' check (char_length(motivo) <= 300),
  criado_em     timestamptz not null default now(),
  check (num_nonnulls(post_id, comentario_id) = 1),
  unique (post_id, user_id),
  unique (comentario_id, user_id)
);

create table if not exists public.mural_bloqueios (
  user_id   uuid primary key references public.perfis(id) on delete cascade,
  criado_em timestamptz not null default now()
);

alter table public.mural_posts       enable row level security;
alter table public.mural_comentarios enable row level security;
alter table public.mural_apoios      enable row level security;
alter table public.mural_denuncias   enable row level security;
alter table public.mural_bloqueios   enable row level security;
-- Tudo passa pelas funções abaixo; acesso direto às tabelas fica fechado
revoke all on public.mural_posts, public.mural_comentarios, public.mural_apoios, public.mural_denuncias, public.mural_bloqueios from anon, authenticated;
grant select, insert, update, delete on public.mural_posts, public.mural_comentarios, public.mural_apoios, public.mural_denuncias, public.mural_bloqueios to service_role;
grant usage, select on all sequences in schema public to service_role;

-- 2. Texto: mantém as quebras de linha; tira < >, caracteres de controle e os que invertem a ordem do texto
create or replace function public.texto_mural(t text) returns text
language sql immutable set search_path = '' as $$
  select btrim(regexp_replace(regexp_replace(
           translate(replace(coalesce(t, ''), E'\r', ''), '<>' || E'\t\u202A\u202B\u202C\u202D\u202E\u2066\u2067\u2068\u2069', '  ' || ' '),
           E'[\\x01-\\x09\\x0B-\\x1F\\x7F]', '', 'g'),
           E' *\n[ \n]*\n', E'\n\n', 'g'), E' \n')
$$;

create or replace function public.mural_exigir_escrita() returns uuid
language plpgsql security definer set search_path = '' as $$
declare uid uuid := public.exigir_acesso();
begin
  if exists (select 1 from public.mural_bloqueios b where b.user_id = uid) then
    raise exception 'A sua conta está sem permissão para publicar no Mural. Você ainda pode ler.';
  end if;
  perform pg_advisory_xact_lock(hashtext('mural' || uid::text));
  return uid;
end $$;

create or replace function public.mural_post_json(m public.mural_posts, p_uid uuid, p_adm boolean) returns jsonb
language sql stable security definer set search_path = '' as $$
  select jsonb_build_object(
    'id', m.id, 'tipo', m.tipo, 'texto', m.texto, 'autor', p.nickname, 'equipe', p.is_admin, 'meu', m.user_id = p_uid,
    'questoes', m.questoes, 'acertos', m.acertos, 'minutos', m.minutos, 'dia', to_char(m.dia, 'DD/MM'),
    'fixado', m.fixado, 'oculto', m.oculto, 'em', (extract(epoch from m.criado_em) * 1000)::bigint,
    'apoios', (select count(*) from public.mural_apoios a where a.post_id = m.id),
    'apoiei', exists (select 1 from public.mural_apoios a where a.post_id = m.id and a.user_id = p_uid),
    'comentarios', (select count(*) from public.mural_comentarios c where c.post_id = m.id and (not c.oculto or p_adm or c.user_id = p_uid)))
  from public.perfis p where p.id = m.user_id
$$;

-- 3. Leitura: 20 por vez, dos mais novos para os mais antigos; avisos fixados vêm à parte
create or replace function public.mural_feed(p_filtro text default 'tudo', p_antes bigint default null) returns jsonb
language plpgsql stable security definer set search_path = '' as $$
declare
  uid uuid := public.exigir_acesso();
  adm boolean := public.eh_admin();
  v_posts jsonb; v_fix jsonb := '[]'::jsonb;
begin
  select coalesce(jsonb_agg(public.mural_post_json(x.linha, uid, adm) order by x.id desc), '[]'::jsonb) into v_posts
    from (select m as linha, m.id from public.mural_posts m
           where not m.fixado and (p_antes is null or m.id < p_antes)
             and (coalesce(p_filtro, 'tudo') = 'tudo' or m.tipo = p_filtro)
             and (not m.oculto or adm or m.user_id = uid)
           order by m.id desc limit 21) x;
  if p_antes is null and coalesce(p_filtro, 'tudo') in ('tudo', 'aviso') then
    select coalesce(jsonb_agg(public.mural_post_json(m, uid, adm) order by m.id desc), '[]'::jsonb) into v_fix
      from public.mural_posts m where m.fixado and (not m.oculto or adm);
  end if;
  return jsonb_build_object('status', 'sucesso', 'admin', adm,
    'bloqueado', exists (select 1 from public.mural_bloqueios b where b.user_id = uid),
    'fixados', v_fix,
    'mais', jsonb_array_length(v_posts) > 20,
    'posts', case when jsonb_array_length(v_posts) > 20 then v_posts - 20 else v_posts end);
end $$;

create or replace function public.mural_comentario_json(c public.mural_comentarios, p_uid uuid) returns jsonb
language sql stable security definer set search_path = '' as $$
  select jsonb_build_object('id', c.id, 'texto', c.texto, 'autor', p.nickname, 'equipe', p.is_admin, 'meu', c.user_id = p_uid,
                            'oculto', c.oculto, 'em', (extract(epoch from c.criado_em) * 1000)::bigint)
    from public.perfis p where p.id = c.user_id
$$;

create or replace function public.mural_comentarios_do_post(p_id bigint) returns jsonb
language plpgsql stable security definer set search_path = '' as $$
declare
  uid uuid := public.exigir_acesso();
  adm boolean := public.eh_admin();
begin
  if not exists (select 1 from public.mural_posts m where m.id = p_id and (not m.oculto or adm or m.user_id = uid)) then
    raise exception 'Esta publicação não está mais no Mural.';
  end if;
  return jsonb_build_object('status', 'sucesso', 'comentarios', coalesce((
    select jsonb_agg(public.mural_comentario_json(x.linha, uid) order by x.id)
      from (select c as linha, c.id from public.mural_comentarios c
             where c.post_id = p_id and (not c.oculto or adm or c.user_id = uid) order by c.id desc limit 200) x), '[]'::jsonb));
end $$;

-- Fotos pelos apelidos (o site pede só as que ainda não tem)
create or replace function public.mural_fotos(p_nicks text[]) returns jsonb
language plpgsql stable security definer set search_path = '' as $$
begin
  perform public.exigir_acesso();
  return jsonb_build_object('status', 'sucesso', 'fotos', public.avatares(p_nicks[1:30]));
end $$;

-- Número no menu: publicações novas dos outros e, para a equipe, denúncias à espera
create or replace function public.mural_novidades(p_desde bigint) returns jsonb
language plpgsql stable security definer set search_path = '' as $$
declare
  uid uuid := public.exigir_acesso();
  adm boolean := public.eh_admin();
begin
  return jsonb_build_object('status', 'sucesso', 'admin', adm,
    'novas', (select count(*) from (select 1 from public.mural_posts m
               where m.id > coalesce(p_desde, 0) and m.user_id <> uid and not m.oculto limit 99) x),
    'denuncias', case when adm then
        (select count(*) from public.mural_posts m where not m.revisado and exists (select 1 from public.mural_denuncias d where d.post_id = m.id))
      + (select count(*) from public.mural_comentarios c where not c.revisado and exists (select 1 from public.mural_denuncias d where d.comentario_id = c.id))
      else 0 end);
end $$;

-- 4. Publicar. "Meu dia" lê os números dos lançamentos de hoje; publicar de novo no mesmo dia atualiza.
create or replace function public.mural_publicar(p_tipo text, p_texto text) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  uid uuid := public.mural_exigir_escrita();
  adm boolean := public.eh_admin();
  v_texto text := public.texto_mural(p_texto);
  v_hoje date := public.hoje_br();
  q int; a int; t int;
  m public.mural_posts%rowtype;
begin
  if p_tipo is null or p_tipo not in ('dia', 'conversa', 'aviso') then raise exception 'Tipo de publicação inválido.'; end if;
  if char_length(v_texto) > 1000 then raise exception 'Texto muito longo (até 1.000 caracteres).'; end if;
  if p_tipo = 'aviso' and not adm then raise exception 'Ação restrita ao administrador.'; end if;
  if p_tipo <> 'dia' and char_length(v_texto) < 2 then raise exception 'Escreva algo antes de publicar.'; end if;

  if p_tipo = 'dia' then
    select coalesce(sum(l.questoes), 0), coalesce(sum(l.acertos), 0), coalesce(sum(l.tempo_min), 0) into q, a, t
      from public.lancamentos l where l.user_id = uid and l.data_estudo = v_hoje;
    if q = 0 and t = 0 then raise exception 'Registre um estudo de hoje antes de publicar o seu dia.'; end if;
    select * into m from public.mural_posts x where x.user_id = uid and x.tipo = 'dia' and x.dia = v_hoje;
    if found then
      if m.oculto then raise exception 'A sua publicação de hoje está oculta pela moderação.'; end if;
      update public.mural_posts x set questoes = q, acertos = a, minutos = t, texto = case when v_texto = '' then x.texto else v_texto end
       where x.id = m.id returning * into m;
      return jsonb_build_object('status', 'sucesso', 'atualizado', true, 'post', public.mural_post_json(m, uid, adm));
    end if;
  elsif not adm and exists (select 1 from public.mural_posts x where x.user_id = uid and x.texto = v_texto and x.criado_em > now() - interval '1 day') then
    raise exception 'Você já publicou este texto hoje.';
  end if;

  if not adm and (select count(*) from public.mural_posts x where x.user_id = uid and x.criado_em > now() - interval '1 day') >= 5 then
    raise exception 'Limite de 5 publicações por dia. Você ainda pode comentar.';
  end if;
  if p_tipo = 'aviso' and (select count(*) from public.mural_posts x where x.fixado) >= 3 then
    raise exception 'Já há 3 avisos fixados. Desafixe um antes de publicar outro.';
  end if;

  insert into public.mural_posts (user_id, tipo, texto, dia, questoes, acertos, minutos, fixado)
  values (uid, p_tipo, v_texto, v_hoje, coalesce(q, 0), coalesce(a, 0), coalesce(t, 0), p_tipo = 'aviso')
  returning * into m;
  return jsonb_build_object('status', 'sucesso', 'atualizado', false, 'post', public.mural_post_json(m, uid, adm));
end $$;

create or replace function public.mural_comentar(p_id bigint, p_texto text) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  uid uuid := public.mural_exigir_escrita();
  v_texto text := public.texto_mural(p_texto);
  c public.mural_comentarios%rowtype;
begin
  if char_length(v_texto) < 1 then raise exception 'Escreva algo antes de comentar.'; end if;
  if char_length(v_texto) > 500 then raise exception 'Comentário muito longo (até 500 caracteres).'; end if;
  if not exists (select 1 from public.mural_posts m where m.id = p_id and not m.oculto) then
    raise exception 'Esta publicação não está mais no Mural.';
  end if;
  if not public.eh_admin() and (select count(*) from public.mural_comentarios x where x.user_id = uid and x.criado_em > now() - interval '1 day') >= 40 then
    raise exception 'Limite de 40 comentários por dia.';
  end if;
  insert into public.mural_comentarios (post_id, user_id, texto) values (p_id, uid, v_texto) returning * into c;
  return jsonb_build_object('status', 'sucesso', 'comentario', public.mural_comentario_json(c, uid));
end $$;

-- Liga e desliga o apoio
create or replace function public.mural_apoiar(p_id bigint) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare uid uuid := public.exigir_acesso(); v_apoiei boolean := false;
begin
  if not exists (select 1 from public.mural_posts m where m.id = p_id and not m.oculto) then
    raise exception 'Esta publicação não está mais no Mural.';
  end if;
  delete from public.mural_apoios where post_id = p_id and user_id = uid;
  if not found then
    insert into public.mural_apoios (post_id, user_id) values (p_id, uid) on conflict do nothing;
    v_apoiei := true;
  end if;
  return jsonb_build_object('status', 'sucesso', 'apoiei', v_apoiei,
    'apoios', (select count(*) from public.mural_apoios a where a.post_id = p_id));
end $$;

-- Excluir: o autor ou a equipe
create or replace function public.mural_excluir(p_alvo text, p_id bigint) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare uid uuid := public.exigir_acesso(); adm boolean := public.eh_admin();
begin
  if p_alvo = 'post' then
    delete from public.mural_posts m where m.id = p_id and (m.user_id = uid or adm);
  elsif p_alvo = 'comentario' then
    delete from public.mural_comentarios c where c.id = p_id and (c.user_id = uid or adm);
  else raise exception 'Pedido inválido.';
  end if;
  if not found then raise exception 'Não encontrado, ou já foi excluído.'; end if;
  return jsonb_build_object('status', 'sucesso');
end $$;

-- 5. Denúncia: uma por aluno. Com 3, some até a equipe revisar (não vale para o que é da equipe).
create or replace function public.mural_denunciar(p_alvo text, p_id bigint, p_motivo text) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  uid uuid := public.mural_exigir_escrita();
  v_motivo text := left(public.texto_mural(p_motivo), 300);
begin
  if p_alvo = 'post' then
    if not exists (select 1 from public.mural_posts m where m.id = p_id and m.user_id <> uid and not m.oculto) then raise exception 'Não encontrado.'; end if;
    insert into public.mural_denuncias (post_id, user_id, motivo) values (p_id, uid, v_motivo) on conflict (post_id, user_id) do nothing;
    update public.mural_posts m set oculto = true
     where m.id = p_id and not m.revisado and (select count(*) from public.mural_denuncias d where d.post_id = p_id) >= 3
       and not (select p.is_admin from public.perfis p where p.id = m.user_id);
  elsif p_alvo = 'comentario' then
    if not exists (select 1 from public.mural_comentarios c where c.id = p_id and c.user_id <> uid and not c.oculto) then raise exception 'Não encontrado.'; end if;
    insert into public.mural_denuncias (comentario_id, user_id, motivo) values (p_id, uid, v_motivo) on conflict (comentario_id, user_id) do nothing;
    update public.mural_comentarios c set oculto = true
     where c.id = p_id and not c.revisado and (select count(*) from public.mural_denuncias d where d.comentario_id = p_id) >= 3
       and not (select p.is_admin from public.perfis p where p.id = c.user_id);
  else raise exception 'Pedido inválido.';
  end if;
  return jsonb_build_object('status', 'sucesso');
end $$;

-- 6. Moderação (só o administrador)
create or replace function public.mural_moderacao() returns jsonb
language plpgsql stable security definer set search_path = '' as $$
begin
  perform public.exigir_acesso();
  if not public.eh_admin() then raise exception 'Ação restrita ao administrador.'; end if;
  return jsonb_build_object('status', 'sucesso',
    'itens', coalesce((select jsonb_agg(x.j order by x.quando) from (
        select min(d.criado_em) quando, jsonb_build_object('alvo', 'post', 'id', m.id, 'autor', p.nickname, 'texto', m.texto, 'tipo', m.tipo,
                 'oculto', m.oculto, 'total', count(*), 'motivos', coalesce(jsonb_agg(d.motivo) filter (where d.motivo <> ''), '[]'::jsonb)) j
          from public.mural_denuncias d join public.mural_posts m on m.id = d.post_id join public.perfis p on p.id = m.user_id
         where not m.revisado group by m.id, p.nickname
        union all
        select min(d.criado_em), jsonb_build_object('alvo', 'comentario', 'id', c.id, 'autor', p.nickname, 'texto', c.texto, 'tipo', 'comentario',
                 'oculto', c.oculto, 'total', count(*), 'motivos', coalesce(jsonb_agg(d.motivo) filter (where d.motivo <> ''), '[]'::jsonb))
          from public.mural_denuncias d join public.mural_comentarios c on c.id = d.comentario_id join public.perfis p on p.id = c.user_id
         where not c.revisado group by c.id, p.nickname) x), '[]'::jsonb),
    'bloqueados', coalesce((select jsonb_agg(p.nickname order by p.nickname) from public.mural_bloqueios b join public.perfis p on p.id = b.user_id), '[]'::jsonb));
end $$;

create or replace function public.mural_moderar(p_alvo text, p_id bigint, p_acao text) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare v_autor uuid;
begin
  perform public.exigir_acesso();
  if not public.eh_admin() then raise exception 'Ação restrita ao administrador.'; end if;
  if p_alvo = 'post' then select user_id into v_autor from public.mural_posts where id = p_id;
  elsif p_alvo = 'comentario' then select user_id into v_autor from public.mural_comentarios where id = p_id;
  end if;
  if v_autor is null then raise exception 'Não encontrado, ou já foi excluído.'; end if;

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
    if (select is_admin from public.perfis where id = v_autor) then raise exception 'Não dá para bloquear a equipe.'; end if;
    insert into public.mural_bloqueios (user_id) values (v_autor) on conflict do nothing;
  else raise exception 'Pedido inválido.';
  end if;
  return jsonb_build_object('status', 'sucesso');
end $$;

create or replace function public.mural_desbloquear(p_nick text) returns jsonb
language plpgsql security definer set search_path = '' as $$
begin
  perform public.exigir_acesso();
  if not public.eh_admin() then raise exception 'Ação restrita ao administrador.'; end if;
  delete from public.mural_bloqueios b using public.perfis p where p.id = b.user_id and lower(p.nickname) = lower(p_nick);
  if not found then raise exception 'Aluno não encontrado na lista de bloqueados.'; end if;
  return jsonb_build_object('status', 'sucesso');
end $$;

revoke all on function public.texto_mural(text), public.mural_exigir_escrita(), public.mural_post_json(public.mural_posts, uuid, boolean),
  public.mural_comentario_json(public.mural_comentarios, uuid) from public, anon, authenticated;
revoke all on function public.mural_feed(text, bigint), public.mural_comentarios_do_post(bigint), public.mural_fotos(text[]),
  public.mural_novidades(bigint), public.mural_publicar(text, text), public.mural_comentar(bigint, text), public.mural_apoiar(bigint),
  public.mural_excluir(text, bigint), public.mural_denunciar(text, bigint, text), public.mural_moderacao(),
  public.mural_moderar(text, bigint, text), public.mural_desbloquear(text) from public, anon;
grant execute on function public.mural_feed(text, bigint), public.mural_comentarios_do_post(bigint), public.mural_fotos(text[]),
  public.mural_novidades(bigint), public.mural_publicar(text, text), public.mural_comentar(bigint, text), public.mural_apoiar(bigint),
  public.mural_excluir(text, bigint), public.mural_denunciar(text, bigint, text), public.mural_moderacao(),
  public.mural_moderar(text, bigint, text), public.mural_desbloquear(text) to authenticated;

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
grant execute on function public.t_ok(boolean, text), public.t_erro(text, text) to anon, authenticated;

insert into auth.users (id, email, raw_user_meta_data)
select ('00000000-0000-0000-0000-0000000f000' || g)::uuid, 'mural' || g || '@teste-mural.ex', jsonb_build_object('nickname', 'MuralTeste' || g) from generate_series(1, 5) g;
update public.perfis set is_admin = true where id = '00000000-0000-0000-0000-0000000f0005';
update public.mural_posts set fixado = false where fixado;
insert into public.lancamentos (user_id, data_estudo, materia, topico, tempo_min, questoes, acertos)
values ('00000000-0000-0000-0000-0000000f0001', public.hoje_br(), 'DAD', 'Atos', 60, 40, 30), ('00000000-0000-0000-0000-0000000f0001', public.hoje_br(), 'POR', 'Crase', 30, 10, 9),
       ('00000000-0000-0000-0000-0000000f0001', public.hoje_br() - 1, 'POR', 'Crase', 30, 100, 9);
create temp table t_id (nome text primary key, id bigint);
grant all on t_id to authenticated;

-- Texto limpo
select public.t_ok(public.texto_mural(E'  <b>oi</b>\r\n\n\n\nlinha\u202E 2 ') = E'b oi /b\n\nlinha 2', 'texto sem código, com parágrafos');

-- Sem login, nada
set role anon;
select public.t_erro('select public.mural_feed()', 'permission denied');
select public.t_erro('select * from public.mural_posts', 'permission denied');
reset role;

-- Aluno 1
set role authenticated;
set request.jwt.claim.sub = '00000000-0000-0000-0000-0000000f0001';
select public.t_erro('select * from public.mural_posts', 'permission denied');
select public.t_erro('select * from public.mural_denuncias', 'permission denied');
select public.t_erro('select public.mural_exigir_escrita()', 'permission denied');
insert into t_id select 'dia', (public.mural_publicar('dia', '') -> 'post' ->> 'id')::bigint;
select public.t_ok((p ->> 'questoes')::int = 50 and (p ->> 'acertos')::int = 39 and (p ->> 'minutos')::int = 90 and p ->> 'autor' = 'MuralTeste1', 'números do dia vêm do servidor')
  from (select public.mural_feed() -> 'posts' -> 0 p) x;
select public.t_ok((j ->> 'atualizado')::boolean and (j -> 'post' ->> 'id')::bigint = (select id from t_id where nome = 'dia') and j -> 'post' ->> 'texto' = 'Foi bom', 'publicar de novo atualiza') from (select public.mural_publicar('dia', 'Foi bom') j) x;
insert into t_id select 'conversa', (public.mural_publicar('conversa', 'Olá, turma') -> 'post' ->> 'id')::bigint;
select public.t_erro($$select public.mural_publicar('conversa', 'Olá, turma')$$, 'já publicou este texto');
select public.t_erro($$select public.mural_publicar('conversa', ' ')$$, 'Escreva algo');
select public.t_erro($$select public.mural_publicar('conversa', repeat('a', 1001))$$, 'muito longo');
select public.t_erro($$select public.mural_publicar('aviso', 'Aviso falso')$$, 'restrita ao administrador');
select public.t_erro($$select public.mural_moderacao()$$, 'restrita ao administrador');
select public.t_erro($$select public.mural_moderar('post', (select id from t_id where nome = 'dia'), 'ocultar')$$, 'restrita ao administrador');
select public.t_erro($$select public.mural_desbloquear('MuralTeste2')$$, 'restrita ao administrador');
select public.mural_publicar('conversa', 'n' || g) from generate_series(1, 3) g;
select public.t_erro($$select public.mural_publicar('conversa', 'sexta')$$, 'Limite de 5');

-- Aluno 2: lê, apoia, comenta, denuncia; não mexe no que é dos outros
set request.jwt.claim.sub = '00000000-0000-0000-0000-0000000f0002';
select public.t_erro($$select public.mural_publicar('dia', '')$$, 'Registre um estudo');
select public.t_ok((j ->> 'apoios')::int = 1 and (j ->> 'apoiei')::boolean, 'apoiar') from (select public.mural_apoiar((select id from t_id where nome = 'dia')) j) x;
select public.t_ok((j ->> 'apoios')::int = 0 and not (j ->> 'apoiei')::boolean, 'tirar o apoio') from (select public.mural_apoiar((select id from t_id where nome = 'dia')) j) x;
insert into t_id select 'com', (public.mural_comentar((select id from t_id where nome = 'dia'), 'Parabéns') -> 'comentario' ->> 'id')::bigint;
select public.t_ok(j -> 'comentarios' -> 0 ->> 'texto' = 'Parabéns' and jsonb_array_length(j -> 'comentarios') = 1, 'comentário aparece') from (select public.mural_comentarios_do_post((select id from t_id where nome = 'dia')) j) x;
select public.t_erro($$select public.mural_excluir('post', (select id from t_id where nome = 'dia'))$$, 'Não encontrado');
select public.t_ok((public.mural_novidades(0) ->> 'novas')::int >= 5 and (public.mural_novidades(0) ->> 'denuncias')::int = 0, 'novidades');
select public.t_ok(public.mural_fotos(array['MuralTeste1']) ->> 'status' = 'sucesso', 'fotos');
select public.t_ok(not (public.mural_feed() -> 'posts' -> 0) ? 'user_id' and public.mural_feed()::text not like '%@teste-mural%', 'sem e-mail nem id do aluno');

-- Três denúncias ocultam; repetida não conta duas vezes
select public.mural_denunciar('post', (select id from t_id where nome = 'conversa'), 'ofensa');
select public.mural_denunciar('post', (select id from t_id where nome = 'conversa'), 'ofensa');
set request.jwt.claim.sub = '00000000-0000-0000-0000-0000000f0003';
select public.mural_denunciar('post', (select id from t_id where nome = 'conversa'), '');
select public.t_ok(public.mural_comentarios_do_post((select id from t_id where nome = 'conversa')) ->> 'status' = 'sucesso', 'com 2 denúncias continua visível');
set request.jwt.claim.sub = '00000000-0000-0000-0000-0000000f0004';
select public.mural_denunciar('post', (select id from t_id where nome = 'conversa'), 'spam');
select public.t_erro($$select public.mural_comentarios_do_post((select id from t_id where nome = 'conversa'))$$, 'não está mais no Mural');
select public.t_erro($$select public.mural_comentar((select id from t_id where nome = 'conversa'), 'oi')$$, 'não está mais no Mural');
select public.mural_denunciar('comentario', (select id from t_id where nome = 'com'), '');

-- Equipe
set request.jwt.claim.sub = '00000000-0000-0000-0000-0000000f0005';
select public.t_ok((public.mural_novidades(0) ->> 'denuncias')::int >= 2, 'equipe vê o número de denúncias');
select public.t_ok(exists (select 1 from jsonb_array_elements(public.mural_moderacao() -> 'itens') i where i ->> 'autor' = 'MuralTeste1' and (i ->> 'total')::int = 3 and (i ->> 'oculto')::boolean and jsonb_array_length(i -> 'motivos') = 2), 'fila de moderação');
select public.mural_moderar('post', (select id from t_id where nome = 'conversa'), 'mostrar');
insert into t_id select 'aviso', (public.mural_publicar('aviso', 'Aviso da equipe') -> 'post' ->> 'id')::bigint;
select public.t_ok(public.mural_feed() -> 'fixados' -> 0 ->> 'texto' = 'Aviso da equipe' and (public.mural_feed() -> 'fixados' -> 0 ->> 'equipe')::boolean, 'aviso fixado');
select public.mural_publicar('aviso', 'Aviso ' || g) from generate_series(1, 2) g;
select public.t_erro($$select public.mural_publicar('aviso', 'Quarto aviso')$$, '3 avisos fixados');
select public.mural_moderar('post', (select id from t_id where nome = 'aviso'), 'desafixar');
select public.t_ok(jsonb_array_length(public.mural_feed() -> 'fixados') = 2, 'desafixar');
select public.t_erro($$select public.mural_moderar('post', (select id from t_id where nome = 'dia'), 'fixar')$$, 'Só avisos');
select public.t_erro($$select public.mural_moderar('post', (select id from t_id where nome = 'aviso'), 'bloquear')$$, 'bloquear a equipe');
select public.mural_moderar('comentario', (select id from t_id where nome = 'com'), 'bloquear');
select public.mural_moderar('comentario', (select id from t_id where nome = 'com'), 'ocultar');

-- Bloqueado lê, mas não escreve
set request.jwt.claim.sub = '00000000-0000-0000-0000-0000000f0002';
select public.t_ok((public.mural_feed() ->> 'bloqueado')::boolean, 'bloqueado ainda lê');
select public.t_erro($$select public.mural_publicar('conversa', 'oi de novo')$$, 'sem permissão para publicar');
select public.t_erro($$select public.mural_comentar((select id from t_id where nome = 'dia'), 'oi')$$, 'sem permissão para publicar');
set request.jwt.claim.sub = '00000000-0000-0000-0000-0000000f0003';
select public.t_ok(jsonb_array_length(public.mural_comentarios_do_post((select id from t_id where nome = 'dia')) -> 'comentarios') = 0, 'comentário oculto some para os outros');
set request.jwt.claim.sub = '00000000-0000-0000-0000-0000000f0005';
select public.mural_desbloquear('muralteste2');
set request.jwt.claim.sub = '00000000-0000-0000-0000-0000000f0002';
select public.t_ok(public.mural_publicar('conversa', 'voltei') ->> 'status' = 'sucesso', 'desbloqueado volta a publicar');
reset role;

-- Páginas de 20
insert into public.mural_posts (user_id, tipo, texto) select '00000000-0000-0000-0000-0000000f0003', 'conversa', 'p' || g from generate_series(1, 30) g;
set role authenticated;
select public.t_ok(jsonb_array_length(j -> 'posts') = 20 and (j ->> 'mais')::boolean and j -> 'posts' -> 0 ->> 'texto' = 'p30' and j -> 'posts' -> 19 ->> 'texto' = 'p11', 'primeira página') from (select public.mural_feed('conversa', null) j) x;
select public.t_ok(public.mural_feed('conversa', (public.mural_feed('conversa', null) -> 'posts' -> 19 ->> 'id')::bigint) -> 'posts' -> 0 ->> 'texto' = 'p10', 'segunda página');

-- Autor exclui o próprio; conta apagada leva tudo junto
set request.jwt.claim.sub = '00000000-0000-0000-0000-0000000f0001';
select public.mural_excluir('post', (select id from t_id where nome = 'dia'));
reset role;
delete from auth.users where id = '00000000-0000-0000-0000-0000000f0003';
select public.t_ok(not exists (select 1 from public.mural_posts where user_id = '00000000-0000-0000-0000-0000000f0003'), 'conta apagada limpa o Mural');

select 'MURAL TESTES OK' as resultado;
rollback;
