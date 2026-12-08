-- =====================================================================
-- Fase 9 — Editais montados pelos alunos (v29-104).
-- Rodar UMA vez no SQL Editor ("Run without RLS" se perguntar). Pode rodar de novo sem problema.
--
--   1. tabela editais_alunos: cada aluno monta até 5 editais (até 600 assuntos cada), com os próprios cadernos
--   2. compartilhar: o edital aparece para todos com o selo "Comunidade" e o codinome do autor
--   3. denúncias; o administrador oculta ou promove um edital da comunidade a edital oficial
-- Os editais oficiais (editais_base) e a biblioteca de assuntos não mudam.
-- =====================================================================
begin;

-- 1. Tabelas
create table if not exists public.editais_alunos (
  id            bigint generated always as identity primary key,
  user_id       uuid not null default auth.uid() references public.perfis(id) on delete cascade,
  nome          text not null check (char_length(nome) between 3 and 120),
  banca         text not null default '' check (char_length(banca) <= 60),
  itens         jsonb not null check (jsonb_typeof(itens) = 'array' and jsonb_array_length(itens) between 1 and 600),
  compartilhado boolean not null default false,
  oculto        boolean not null default false,
  criado_em     timestamptz not null default now(),
  atualizado_em timestamptz not null default now()
);
create unique index if not exists editais_alunos_nome on public.editais_alunos (user_id, lower(nome));
create index if not exists editais_alunos_comunidade on public.editais_alunos (compartilhado, oculto);

create table if not exists public.denuncias_editais (
  edital_id bigint not null references public.editais_alunos(id) on delete cascade,
  user_id   uuid not null references public.perfis(id) on delete cascade,
  motivo    text not null default '' check (char_length(motivo) <= 300),
  criado_em timestamptz not null default now(),
  primary key (edital_id, user_id)
);

alter table public.editais_alunos enable row level security;
alter table public.denuncias_editais enable row level security;
-- Tudo passa pelas funções abaixo; acesso direto às tabelas fica fechado
revoke all on public.editais_alunos, public.denuncias_editais from anon, authenticated;
grant select, insert, update, delete on public.editais_alunos, public.denuncias_editais to service_role;
grant usage, select on all sequences in schema public to service_role;

-- 2. Texto seguro: sem < > ` \ nem caracteres de controle; aspas e & viram as versões tipográficas.
--    Assim o texto de um aluno nunca vira código na tela de outro.
create or replace function public.texto_edital(t text) returns text
language sql immutable set search_path = '' as $$
  select btrim(regexp_replace(regexp_replace(translate(coalesce(t, ''), '''"&', '’”＆'),
                                             '[<>`\\[:cntrl:]]', ' ', 'g'), '\s+', ' ', 'g'))
$$;

-- Chave que aparece no seletor de edital: o autor vê só o nome; os outros veem "nome · autor"
create or replace function public.chave_edital_aluno(e public.editais_alunos, p_autor text, p_uid uuid) returns text
language sql immutable set search_path = '' as $$
  select case when e.user_id = p_uid then e.nome else e.nome || ' · ' || coalesce(p_autor, '') end
$$;

create or replace function public.edital_aluno_json(e public.editais_alunos, p_uid uuid, p_com_itens boolean, p_admin boolean) returns jsonb
language sql stable security definer set search_path = '' as $$
  select jsonb_build_object(
    'id', e.id, 'nome', e.nome, 'banca', e.banca, 'autor', p.nickname, 'meu', e.user_id = p_uid,
    'chave', public.chave_edital_aluno(e, p.nickname, p_uid),
    'compartilhado', e.compartilhado, 'oculto', e.oculto,
    'assuntos', jsonb_array_length(e.itens),
    'materias', (select count(distinct i ->> 'mat') from jsonb_array_elements(e.itens) i),
    'usos', (select count(*) from public.perfis u where u.id <> e.user_id and u.edital_ativo = e.nome || ' · ' || p.nickname),
    'atualizado', to_char(e.atualizado_em at time zone 'America/Sao_Paulo', 'YYYY-MM-DD'))
    || case when p_com_itens then jsonb_build_object('itens', e.itens) else '{}'::jsonb end
    || case when p_admin then jsonb_build_object('denuncias', (select count(*) from public.denuncias_editais d where d.edital_id = e.id)) else '{}'::jsonb end
  from public.perfis p where p.id = e.user_id
$$;

-- 3. Lista: os meus (completos), os da comunidade (resumo) e, completo, o da comunidade que estou usando
create or replace function public.editais_dos_alunos() returns jsonb
language plpgsql stable security definer set search_path = '' as $$
declare
  uid uuid := public.exigir_acesso();
  adm boolean := public.eh_admin();
  ativo text;
begin
  select edital_ativo into ativo from public.perfis where id = uid;
  return jsonb_build_object('status', 'sucesso', 'admin', adm,
    'meus', coalesce((select jsonb_agg(public.edital_aluno_json(e, uid, true, adm) order by e.nome)
                        from public.editais_alunos e where e.user_id = uid), '[]'::jsonb),
    'comunidade', coalesce((select jsonb_agg(x.j order by (x.j ->> 'usos')::int desc, x.j ->> 'atualizado' desc) from (
        select public.edital_aluno_json(e, uid, e.nome || ' · ' || p.nickname = ativo, adm) j
          from public.editais_alunos e join public.perfis p on p.id = e.user_id
         where e.compartilhado and e.user_id <> uid and (not e.oculto or adm)
         order by e.atualizado_em desc limit 300) x), '[]'::jsonb));
end $$;

-- Um edital da comunidade completo (para usar ou copiar)
create or replace function public.edital_da_comunidade(p_id bigint) returns jsonb
language plpgsql stable security definer set search_path = '' as $$
declare
  uid uuid := public.exigir_acesso();
  adm boolean := public.eh_admin();
  e public.editais_alunos%rowtype;
begin
  select * into e from public.editais_alunos
   where id = p_id and (user_id = uid or (compartilhado and (not oculto or adm)));
  if not found then raise exception 'Edital não encontrado ou não está mais compartilhado.'; end if;
  return jsonb_build_object('status', 'sucesso', 'edital', public.edital_aluno_json(e, uid, true, adm));
end $$;

-- 4. Criar ou editar o meu edital
create or replace function public.salvar_edital_aluno(d jsonb) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  uid uuid := public.exigir_acesso();
  v_id bigint := nullif(d ->> 'id', '')::bigint;
  v_nome text := replace(public.texto_edital(d ->> 'nome'), '·', '-');
  v_banca text := public.texto_edital(d ->> 'banca');
  v_itens jsonb := '[]'::jsonb;
  it jsonb; n int := 0;
  v_bloco text; v_mat text; v_top text; v_link text;
  e public.editais_alunos%rowtype;
begin
  if char_length(v_nome) < 3 or char_length(v_nome) > 120 then raise exception 'Dê um nome ao edital (3 a 120 caracteres).'; end if;
  if char_length(v_banca) > 60 then raise exception 'Nome da banca muito longo (até 60 caracteres).'; end if;
  if jsonb_typeof(d -> 'itens') <> 'array' or jsonb_array_length(d -> 'itens') = 0 then raise exception 'O edital precisa de ao menos um assunto.'; end if;
  if jsonb_array_length(d -> 'itens') > 600 then raise exception 'Limite de 600 assuntos por edital.'; end if;
  if exists (select 1 from public.editais_base where lower(concurso) = lower(v_nome)) then
    raise exception 'Já existe um edital oficial com este nome. Escolha outro nome.';
  end if;

  for it in select value from jsonb_array_elements(d -> 'itens') loop
    n := n + 1;
    v_bloco := public.texto_edital(it ->> 'bloco');
    v_mat := public.texto_edital(it ->> 'mat');
    v_top := public.texto_edital(it ->> 'top');
    v_link := btrim(coalesce(it ->> 'link', ''));
    if char_length(v_mat) < 2 or char_length(v_mat) > 120 then raise exception 'Matéria inválida no assunto % (2 a 120 caracteres).', n; end if;
    if char_length(v_top) < 2 or char_length(v_top) > 500 then raise exception 'Assunto % vazio ou longo demais (até 500 caracteres).', n; end if;
    if char_length(v_bloco) > 120 then raise exception 'Bloco longo demais no assunto %.', n; end if;
    if v_link <> '' and (char_length(v_link) > 500 or v_link !~ '^https?://[^[:space:]"''<>`\\]+$') then
      raise exception 'Link inválido no assunto % (use um endereço que comece com https://).', n;
    end if;
    v_itens := v_itens || jsonb_build_array(jsonb_build_object('bloco', v_bloco, 'mat', v_mat, 'top', v_top, 'link', v_link));
  end loop;

  if (select count(distinct i ->> 'mat') from jsonb_array_elements(v_itens) i) > 40 then
    raise exception 'Limite de 40 matérias por edital.';
  end if;
  if exists (select 1 from jsonb_array_elements(v_itens) i group by lower(i ->> 'mat'), lower(i ->> 'top') having count(*) > 1) then
    raise exception 'Há assuntos repetidos na mesma matéria. Apague ou renomeie a repetição.';
  end if;
  if exists (select 1 from public.editais_alunos where user_id = uid and lower(nome) = lower(v_nome) and id is distinct from v_id) then
    raise exception 'Você já tem um edital com este nome.';
  end if;

  if v_id is null then
    if (select count(*) from public.editais_alunos where user_id = uid) >= 5 then
      raise exception 'Limite de 5 editais próprios. Exclua um para montar outro.';
    end if;
    insert into public.editais_alunos (user_id, nome, banca, itens, compartilhado)
    values (uid, v_nome, v_banca, v_itens, coalesce((d ->> 'compartilhado')::boolean, false))
    returning * into e;
  else
    update public.editais_alunos
       set nome = v_nome, banca = v_banca, itens = v_itens,
           compartilhado = coalesce((d ->> 'compartilhado')::boolean, false), atualizado_em = now()
     where id = v_id and user_id = uid
    returning * into e;
    if not found then raise exception 'Edital não encontrado.'; end if;
  end if;
  return jsonb_build_object('status', 'sucesso', 'edital', public.edital_aluno_json(e, uid, true, public.eh_admin()));
end $$;

create or replace function public.excluir_edital_aluno(p_id bigint) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare uid uuid := public.exigir_acesso();
begin
  delete from public.editais_alunos where id = p_id and user_id = uid;
  if not found then raise exception 'Edital não encontrado.'; end if;
  return jsonb_build_object('status', 'sucesso');
end $$;

-- 5. Denúncia (uma por aluno por edital)
create or replace function public.denunciar_edital_aluno(p_id bigint, p_motivo text) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare uid uuid := public.exigir_acesso();
begin
  if not exists (select 1 from public.editais_alunos where id = p_id and compartilhado and user_id <> uid) then
    raise exception 'Edital não encontrado.';
  end if;
  insert into public.denuncias_editais (edital_id, user_id, motivo)
  values (p_id, uid, left(public.texto_edital(p_motivo), 300))
  on conflict (edital_id, user_id) do update set motivo = excluded.motivo, criado_em = now();
  return jsonb_build_object('status', 'sucesso');
end $$;

-- 6. Administrador: ocultar e promover a edital oficial
create or replace function public.ocultar_edital_aluno(p_id bigint, p_oculto boolean) returns jsonb
language plpgsql security definer set search_path = '' as $$
begin
  perform public.exigir_acesso();
  if not public.eh_admin() then raise exception 'Ação restrita ao administrador.'; end if;
  update public.editais_alunos set oculto = coalesce(p_oculto, true) where id = p_id;
  if not found then raise exception 'Edital não encontrado.'; end if;
  return jsonb_build_object('status', 'sucesso');
end $$;

create or replace function public.promover_edital_aluno(p_id bigint, p_nome text) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  v_nome text := public.texto_edital(p_nome);
  e public.editais_alunos%rowtype;
  n int;
begin
  perform public.exigir_acesso();
  if not public.eh_admin() then raise exception 'Ação restrita ao administrador.'; end if;
  if char_length(v_nome) < 3 or char_length(v_nome) > 200 then raise exception 'Nome do edital oficial inválido.'; end if;
  if exists (select 1 from public.editais_base where lower(concurso) = lower(v_nome)) then
    raise exception 'Já existe um edital oficial com este nome.';
  end if;
  select * into e from public.editais_alunos where id = p_id;
  if not found then raise exception 'Edital não encontrado.'; end if;
  insert into public.editais_base (concurso, banca, bloco, materia, topico, link_master)
  select v_nome, e.banca, i ->> 'bloco', i ->> 'mat', i ->> 'top', coalesce(i ->> 'link', '')
    from jsonb_array_elements(e.itens) with ordinality x(i, pos) order by pos;
  get diagnostics n = row_count;
  return jsonb_build_object('status', 'sucesso', 'assuntos', n, 'nome', v_nome);
end $$;

revoke all on function public.texto_edital(text), public.chave_edital_aluno(public.editais_alunos, text, uuid),
  public.edital_aluno_json(public.editais_alunos, uuid, boolean, boolean) from public, anon, authenticated;
revoke all on function public.editais_dos_alunos(), public.edital_da_comunidade(bigint), public.salvar_edital_aluno(jsonb),
  public.excluir_edital_aluno(bigint), public.denunciar_edital_aluno(bigint, text), public.ocultar_edital_aluno(bigint, boolean),
  public.promover_edital_aluno(bigint, text) from public, anon;
grant execute on function public.editais_dos_alunos(), public.edital_da_comunidade(bigint), public.salvar_edital_aluno(jsonb),
  public.excluir_edital_aluno(bigint), public.denunciar_edital_aluno(bigint, text), public.ocultar_edital_aluno(bigint, boolean),
  public.promover_edital_aluno(bigint, text) to authenticated;

select (select count(*) from information_schema.tables where table_schema = 'public' and table_name in ('editais_alunos', 'denuncias_editais')) as tabelas,
       'EDITAIS DOS ALUNOS OK' as resultado;
commit;
