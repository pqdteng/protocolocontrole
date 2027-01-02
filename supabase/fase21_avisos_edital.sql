-- =====================================================================
-- FASE 21: aviso de edital novo no Mural e notificação a quem pediu (v29-119)
-- Rode ANTES o teste_avisos_edital.sql. Não apaga nem muda pedido, publicação ou edital.
-- Esperado: AVISOS DE EDITAL OK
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

select contas, posts as publicacoes, (select count(*) from public.pedidos_editais) as pedidos, 'AVISOS DE EDITAL OK' as resultado from t_foto;
commit;
