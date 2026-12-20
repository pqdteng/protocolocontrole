-- =====================================================================
-- Protocolo Controle — banco de dados no Supabase (Postgres)
--
-- Como usar: Supabase → SQL Editor → New query → colar este arquivo
-- inteiro → Run. Rode UMA vez, num projeto novo.
--
-- Equivale ao Code.gs v29-90 (mesmos limites e mensagens de erro).
-- O aluno nunca grava direto nas tabelas sensíveis: tudo passa pelas
-- funções (RPC) no fim do arquivo, que conferem as regras no servidor.
-- =====================================================================

-- ---------------------------------------------------------------------
-- 0. Utilitários
-- ---------------------------------------------------------------------

-- "Hoje" no horário de Brasília (o Code.gs usava o fuso do projeto)
create or replace function public.hoje_br() returns date
language sql stable set search_path = '' as $$
  select (now() at time zone 'America/Sao_Paulo')::date
$$;

-- Texto livre (matéria, tópico...): sem caracteres de controle, sem < >,
-- sem = + - @ no início (igual a limparTexto do Code.gs)
create or replace function public.limpar_texto(t text, maximo int) returns text
language sql immutable set search_path = '' as $$
  select left(btrim(regexp_replace(
           btrim(regexp_replace(regexp_replace(coalesce(t, ''), '[[:cntrl:]]+', ' ', 'g'), '[<>]', '', 'g')),
           '^[=+\-@[:space:]]+', '')), maximo)
$$;

-- Codinome: o único texto de um aluno que os outros veem (igual a limparNick)
create or replace function public.limpar_nick(t text) returns text
language sql immutable set search_path = '' as $$
  select left(btrim(regexp_replace(
           btrim(regexp_replace(regexp_replace(regexp_replace(coalesce(t, ''),
             '[[:cntrl:]]+', ' ', 'g'), '[<>"''`&\\/=]', '', 'g'), '[[:space:]]+', ' ', 'g')),
           '^[+\-@]+', '')), 20)
$$;

-- Número vindo do aplicativo (aceita vírgula); negativo ou inválido vira 0 (igual a numeroSeguro)
create or replace function public.numero_seguro(t text) returns numeric
language plpgsql immutable set search_path = '' as $$
declare m text;
begin
  m := substring(replace(coalesce(t, ''), ',', '.') from '^[[:space:]]*([0-9]*\.?[0-9]+)');
  if m is null then return 0; end if;
  return greatest(m::numeric, 0);
exception when others then
  return 0;
end $$;

-- "dd/MM/yyyy" → date (data impossível vira erro "Data inválida.")
create or replace function public.data_br(t text) returns date
language plpgsql immutable set search_path = '' as $$
declare p text[];
begin
  p := regexp_match(btrim(coalesce(t, '')), '^([0-9]{1,2})/([0-9]{1,2})/([0-9]{4})$');
  if p is null then raise exception 'Data inválida.'; end if;
  return make_date(p[3]::int, p[2]::int, p[1]::int);
exception when others then
  raise exception 'Data inválida.';
end $$;

-- ---------------------------------------------------------------------
-- 1. Tabelas
-- ---------------------------------------------------------------------

-- Aba Usuarios (uma linha por aluno; o login fica no Supabase Auth)
create table if not exists public.perfis (
  id               uuid primary key references auth.users(id) on delete cascade,
  email            text not null check (email = lower(email)),
  nickname         text not null check (char_length(nickname) between 3 and 20),
  avatar           text check (avatar is null or (char_length(avatar) <= 40000
                     and avatar ~ '^data:image/(png|jpeg|jpg|webp|gif);base64,[A-Za-z0-9+/=]+$')),
  expira_em        timestamptz,            -- vazio = vitalício
  origem           text not null default '',
  ciclo            jsonb not null default '[]'::jsonb check (jsonb_typeof(ciclo) = 'array'),
  edital_ativo     text not null default '' check (char_length(edital_ativo) <= 300),
  progresso_edital jsonb not null default '{}'::jsonb check (jsonb_typeof(progresso_edital) = 'object'),
  is_admin         boolean not null default false,
  cadastro_em      timestamptz not null default now(),
  ultimo_acesso    date
);
-- e-mail e codinome únicos sem diferenciar maiúsculas
create unique index if not exists perfis_email_unico on public.perfis (lower(email));
create unique index if not exists perfis_nick_unico on public.perfis (lower(nickname));

-- Aba Base_Dashboard (um lançamento por linha)
create table if not exists public.lancamentos (
  id           bigint generated always as identity primary key,
  user_id      uuid not null default auth.uid() references public.perfis(id) on delete cascade,
  criado_em    timestamptz not null default now(),
  data_estudo  date not null,
  materia      text not null check (char_length(materia) between 1 and 120),
  topico       text not null check (char_length(topico) between 1 and 500),
  link         text not null default '' check (char_length(link) <= 300),
  tempo_min    int  not null default 0 check (tempo_min between 0 and 960),
  questoes     int  not null default 0 check (questoes between 0 and 1000),
  acertos      int  not null default 0 check (acertos >= 0 and acertos <= questoes),
  fase         smallint not null default 1 check (fase between 1 and 4),
  metodologia  text not null default '' check (char_length(metodologia) <= 80),
  -- colunas K/L: fase 4 com 85%+ de acerto
  consolidado  boolean generated always as (fase = 4 and questoes > 0 and acertos >= 0.85 * questoes) stored
);
create index if not exists lancamentos_usuario_dia on public.lancamentos (user_id, data_estudo);
create index if not exists lancamentos_dia on public.lancamentos (data_estudo);

-- Coluna Z (escudos de ofensiva): uma linha por escudo comprado
create table if not exists public.escudos (
  id           bigint generated always as identity primary key,
  user_id      uuid not null references public.perfis(id) on delete cascade,
  comprado_em  date not null default public.hoje_br(),
  usado_em     date            -- dia sem estudo que ele cobriu (vazio = guardado)
);
create index if not exists escudos_usuario on public.escudos (user_id);

-- Aba Base_Editais (catálogo mapeado pelo administrador)
create table if not exists public.editais_base (
  id          bigint generated always as identity primary key,
  concurso    text not null,
  banca       text not null default '',
  bloco       text not null default '',
  materia     text not null default '',
  topico      text not null default '',
  link_master text not null default ''
);
create index if not exists editais_base_concurso on public.editais_base (concurso, id);

-- Aba Pedidos_Editais
create table if not exists public.pedidos_editais (
  id            bigint generated always as identity primary key,
  user_id       uuid not null references public.perfis(id) on delete cascade,
  concurso      text not null check (char_length(concurso) between 3 and 200),
  status        text not null default 'Pendente' check (status in ('Pendente', 'Mapeado', 'Recusado')),
  criado_em     timestamptz not null default now(),
  respondido_em timestamptz
);
create index if not exists pedidos_usuario on public.pedidos_editais (user_id, criado_em);

-- Aba Lista_Espera
create table if not exists public.lista_espera (
  email     text primary key check (email = lower(email)),
  criado_em timestamptz not null default now()
);

-- E-mails liberados pelo admin (compra / liberação manual) que ainda não criaram a conta
-- (na planilha: linha com e-mail e validade, mas sem senha)
create table if not exists public.acessos_liberados (
  email     text primary key check (email = lower(email)),
  expira_em timestamptz,
  origem    text not null default '',
  criado_em timestamptz not null default now()
);

-- Senhas antigas da planilha (hash SHA-256 "h1$salt$hash"). Só a função de login de
-- transição (Edge Function, com a chave de serviço) lê esta tabela; a linha é apagada
-- no primeiro login do aluno, quando a senha passa para o Supabase Auth.
create table if not exists public.legado_senhas (
  user_id       uuid primary key references auth.users(id) on delete cascade,
  hash          text not null,
  tentativas    int not null default 0,
  bloqueado_ate timestamptz
);

-- Aba Metricas
create table if not exists public.metricas_diarias (
  data              date primary key,
  total_usuarios    int not null,
  novos_cadastros   int not null,
  acessaram_hoje    int not null,
  ativos_7d         int not null,
  estudaram_hoje    int not null,
  estudaram_7d      int not null,
  lancamentos_hoje  int not null,
  questoes_hoje     int not null,
  vagas_fundador    int not null
);

-- ---------------------------------------------------------------------
-- 2. Quem pode o quê (RLS)
--    Regra geral: o aluno lê só o que é dele; gravações passam pelas
--    funções da seção 4. Rankings e comparativos saem por função, sem
--    expor e-mail de ninguém.
-- ---------------------------------------------------------------------

create or replace function public.eh_admin() returns boolean
language sql stable security definer set search_path = '' as $$
  select coalesce((select p.is_admin from public.perfis p where p.id = auth.uid()), false)
$$;

alter table public.perfis            enable row level security;
alter table public.lancamentos       enable row level security;
alter table public.escudos           enable row level security;
alter table public.editais_base      enable row level security;
alter table public.pedidos_editais   enable row level security;
alter table public.lista_espera      enable row level security;
alter table public.acessos_liberados enable row level security;
alter table public.legado_senhas     enable row level security;
alter table public.metricas_diarias  enable row level security;

revoke all on public.perfis, public.lancamentos, public.escudos, public.editais_base,
              public.pedidos_editais, public.lista_espera, public.acessos_liberados,
              public.legado_senhas, public.metricas_diarias
  from anon, authenticated;

grant select on public.perfis, public.lancamentos, public.escudos,
                public.editais_base, public.pedidos_editais to authenticated;

-- Chave de serviço (script de cópia e função login-legado): acesso total, sem RLS
grant usage on schema public to service_role;
grant select, insert, update, delete on all tables in schema public to service_role;
grant usage, select on all sequences in schema public to service_role;

create policy perfis_leitura on public.perfis for select to authenticated
  using (id = auth.uid() or public.eh_admin());
create policy lancamentos_leitura on public.lancamentos for select to authenticated
  using (user_id = auth.uid());
create policy escudos_leitura on public.escudos for select to authenticated
  using (user_id = auth.uid());
create policy editais_leitura on public.editais_base for select to authenticated
  using (true);
create policy pedidos_leitura on public.pedidos_editais for select to authenticated
  using (user_id = auth.uid() or public.eh_admin());
-- lista_espera, acessos_liberados, legado_senhas e metricas_diarias: sem acesso pelo app

-- ---------------------------------------------------------------------
-- 3. Regras automáticas (gatilhos)
-- ---------------------------------------------------------------------

-- Todo lançamento (novo, retificado ou importado) passa por aqui:
-- limpa os textos, confere os limites e o teto diário (igual a validarLancamento + verificarTetoDia)
create or replace function public.validar_lancamento() returns trigger
language plpgsql security definer set search_path = '' as $$
declare
  ignorar bigint := -1;
  n int; soma_q int; soma_t int;
begin
  -- Cópia da planilha (chave de serviço): o histórico antigo entra como está (o script já limpou os dados)
  if coalesce(current_setting('request.jwt.claim.role', true), '') = 'service_role'
     or coalesce(nullif(current_setting('request.jwt.claims', true), '')::jsonb ->> 'role', '') = 'service_role' then
    return new;
  end if;

  if tg_op = 'UPDATE' then
    ignorar := old.id;
    new.user_id := old.user_id;
    new.criado_em := old.criado_em;
  end if;

  new.materia     := public.limpar_texto(new.materia, 120);
  new.topico      := public.limpar_texto(new.topico, 500);
  new.link        := public.limpar_texto(new.link, 300);
  new.metodologia := public.limpar_texto(new.metodologia, 80);

  if new.questoes > 1000 then raise exception 'Máximo de 1000 questões por lançamento.'; end if;
  if new.acertos > new.questoes then raise exception 'Os acertos não podem ser maiores que as questões.'; end if;
  if new.tempo_min > 960 then raise exception 'Tempo máximo de 16h por lançamento.'; end if;
  if new.data_estudo < date '2020-01-01' or new.data_estudo > public.hoje_br() + 2 then
    raise exception 'Data fora do período permitido.';
  end if;
  if new.materia = '' or new.topico = '' then raise exception 'Matéria e tópico são obrigatórios.'; end if;
  if new.fase is null or new.fase not between 1 and 4 then new.fase := 1; end if;

  -- Um aluno por vez (substitui o LockService): dois envios simultâneos não furam o teto
  perform pg_advisory_xact_lock(hashtext(new.user_id::text));
  select count(*), coalesce(sum(l.questoes), 0), coalesce(sum(l.tempo_min), 0)
    into n, soma_q, soma_t
    from public.lancamentos l
   where l.user_id = new.user_id and l.data_estudo = new.data_estudo and l.id <> ignorar;

  if n + 1 > 50 then
    raise exception 'Teto diário: máximo de 50 lançamentos por dia de estudo.';
  end if;
  if soma_q + new.questoes > 1500 then
    raise exception 'Teto diário: máximo de 1500 questões por dia de estudo (já registradas nesta data: %).', soma_q;
  end if;
  if soma_t + new.tempo_min > 1080 then
    raise exception 'Teto diário: máximo de 18h por dia de estudo (já registrados nesta data: % min).', soma_t;
  end if;
  return new;
end $$;

drop trigger if exists lancamentos_validar on public.lancamentos;
create trigger lancamentos_validar before insert or update on public.lancamentos
  for each row execute function public.validar_lancamento();

-- Codinome sempre limpo, também quando o admin edita pelo painel do Supabase
create or replace function public.validar_perfil() returns trigger
language plpgsql set search_path = '' as $$
begin
  new.nickname := public.limpar_nick(new.nickname);
  if char_length(new.nickname) < 3 then
    raise exception 'Codinome inválido (mínimo de 3 caracteres, sem símbolos especiais).';
  end if;
  new.edital_ativo := left(regexp_replace(coalesce(new.edital_ativo, ''), '[[:cntrl:]]+', ' ', 'g'), 300);
  return new;
end $$;

drop trigger if exists perfis_validar on public.perfis;
create trigger perfis_validar before insert or update on public.perfis
  for each row execute function public.validar_perfil();

-- Conta nova no Supabase Auth → cria o perfil (regras do cadastro do Code.gs)
create or replace function public.criar_perfil_novo_usuario() returns trigger
language plpgsql security definer set search_path = '' as $$
declare
  nick_pedido text := public.limpar_nick(new.raw_user_meta_data ->> 'nickname');
  nick text;
  lib public.acessos_liberados%rowtype;
  exp timestamptz;
  orig text;
begin
  -- Alunos trazidos da planilha: o script de migração cria o perfil com os dados antigos
  if coalesce(new.raw_app_meta_data ->> 'importado', '') = 'true' then
    return new;
  end if;

  nick := nick_pedido;
  if char_length(nick) < 3 then
    nick := 'Aluno_' || (1000 + floor(random() * 9000))::int;
  end if;
  while exists (select 1 from public.perfis p where lower(p.nickname) = lower(nick)) loop
    if char_length(nick_pedido) >= 3 then
      raise exception 'O codinome "%" já está em uso. Escolha outro.', nick;
    end if;
    nick := 'Aluno_' || (1000 + floor(random() * 9000))::int;
  end loop;

  select * into lib from public.acessos_liberados a where a.email = lower(new.email);
  if found then
    exp := lib.expira_em;
    orig := lib.origem;
    delete from public.acessos_liberados a where a.email = lower(new.email);
  elsif (select count(*) from public.perfis) + (select count(*) from public.acessos_liberados) >= 100 then
    raise exception 'As vagas de fundador foram preenchidas.';
  else
    exp := now() + interval '5 years';
    orig := 'FUNDADOR';
  end if;

  insert into public.perfis (id, email, nickname, expira_em, origem)
  values (new.id, lower(new.email), nick, exp, orig);
  return new;
end $$;

drop trigger if exists auth_criar_perfil on auth.users;
create trigger auth_criar_perfil after insert on auth.users
  for each row execute function public.criar_perfil_novo_usuario();

-- ---------------------------------------------------------------------
-- 4. Funções chamadas pelo aplicativo (substituem as "ações" do Code.gs)
-- ---------------------------------------------------------------------

-- Sessão válida e assinatura em dia (o portão do doPost/doGet)
create or replace function public.exigir_acesso() returns uuid
language plpgsql stable security definer set search_path = '' as $$
declare uid uuid := auth.uid(); exp timestamptz;
begin
  if uid is null then raise exception 'Sessão inválida. Faça login novamente.'; end if;
  select p.expira_em into exp from public.perfis p where p.id = uid;
  if not found then raise exception 'Sessão inválida. Faça login novamente.'; end if;
  if exp is not null and exp < now() then raise exception 'Sua assinatura expirou.'; end if;
  return uid;
end $$;

-- ===== Cadastro (antes de criar a conta) =====

-- acao=vagas
create or replace function public.vagas_fundador() returns jsonb
language sql stable security definer set search_path = '' as $$
  select jsonb_build_object(
    'status', 'sucesso',
    'restantes', greatest(0, 100 - (select count(*) from public.perfis) - (select count(*) from public.acessos_liberados)),
    'limite', 100, 'anos', 5)
$$;

-- Conferência antes do signUp: e-mail, codinome livre e vaga de fundador.
-- Sem vaga, o e-mail entra na lista de espera (como no Code.gs).
create or replace function public.preparar_cadastro(p_email text, p_nickname text) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  em text := lower(btrim(coalesce(p_email, '')));
  nick text := public.limpar_nick(p_nickname);
  lib public.acessos_liberados%rowtype;
begin
  if em !~ '^[^[:space:]@]+@[^[:space:]@]+\.[^[:space:]@]+$' then
    return jsonb_build_object('status', 'erro', 'mensagem', 'E-mail inválido.');
  end if;
  if char_length(nick) < 3 then
    return jsonb_build_object('status', 'erro', 'mensagem', 'Codinome inválido (mínimo de 3 caracteres, sem símbolos especiais).');
  end if;
  if exists (select 1 from public.perfis p where lower(p.email) = em) then
    return jsonb_build_object('status', 'erro', 'mensagem', 'Conta já ativada!');
  end if;
  if exists (select 1 from public.perfis p where lower(p.nickname) = lower(nick)) then
    return jsonb_build_object('status', 'erro', 'mensagem', format('O codinome "%s" já está em uso. Escolha outro.', nick));
  end if;
  select * into lib from public.acessos_liberados a where a.email = em;
  if found then
    if lib.expira_em is not null and lib.expira_em < now() then
      return jsonb_build_object('status', 'erro', 'mensagem', 'Assinatura expirada.');
    end if;
    return jsonb_build_object('status', 'sucesso', 'nickname', nick);
  end if;
  if (select count(*) from public.perfis) + (select count(*) from public.acessos_liberados) >= 100 then
    insert into public.lista_espera (email) values (em) on conflict do nothing;
    return jsonb_build_object('status', 'erro', 'mensagem',
      'As vagas de fundador foram preenchidas. Você entrou na lista de espera e será avisado quando o acesso abrir.');
  end if;
  return jsonb_build_object('status', 'sucesso', 'nickname', nick);
end $$;

-- ===== Leitura do painel (o antigo doGet) =====

create or replace function public.ranking_geral() returns jsonb
language sql stable security definer set search_path = '' as $$
  with base as (
    select p.nickname as nick, l.data_estudo as d, l.questoes as q, l.acertos as a
      from public.lancamentos l join public.perfis p on p.id = l.user_id
  ), hoje as (select public.hoje_br() as h)
  select jsonb_build_object(
    'diario',  (select coalesce(jsonb_agg(r order by r.q desc), '[]') from (
                  select nick, sum(q) as q, sum(a) as a from base, hoje where d = h
                   group by nick order by sum(q) desc limit 20) r),
    'semanal', (select coalesce(jsonb_agg(r order by r.q desc), '[]') from (
                  select nick, sum(q) as q, sum(a) as a from base, hoje
                   where date_trunc('week', d) = date_trunc('week', h)
                   group by nick order by sum(q) desc limit 20) r),
    'mensal',  (select coalesce(jsonb_agg(r order by r.q desc), '[]') from (
                  select nick, sum(q) as q, sum(a) as a from base, hoje
                   where date_trunc('month', d) = date_trunc('month', h)
                   group by nick order by sum(q) desc limit 20) r),
    'geral',   (select coalesce(jsonb_agg(r order by r.q desc), '[]') from (
                  select nick, sum(q) as q, sum(a) as a from base
                   group by nick order by sum(q) desc limit 50) r))
$$;

create or replace function public.comparativo_geral() returns jsonb
language sql stable security definer set search_path = '' as $$
  select jsonb_build_object(
    'disciplinas', coalesce((select jsonb_object_agg(materia, jsonb_build_object('q', q, 'a', a)) from (
                      select materia, sum(questoes) as q, sum(acertos) as a
                        from public.lancamentos where questoes > 0 group by materia) x), '{}'),
    'mensal',      coalesce((select jsonb_object_agg(m, jsonb_build_object('q', q, 'a', a)) from (
                      select to_char(data_estudo, 'MM/YYYY') as m, sum(questoes) as q, sum(acertos) as a
                        from public.lancamentos where questoes > 0 group by 1) y), '{}'))
$$;

-- Fotos dos codinomes que aparecem no ranking
create or replace function public.avatares(p_nicks text[]) returns jsonb
language sql stable security definer set search_path = '' as $$
  select coalesce(jsonb_object_agg(p.nickname, p.avatar), '{}')
    from public.perfis p
   where lower(p.nickname) in (select lower(x) from unnest(p_nicks[1:60]) x)
     and p.avatar is not null and p.avatar <> ''
$$;

-- Escudos e moedas no formato que o aplicativo já usa
create or replace function public.moedas_ganhas(uid uuid) returns int
language sql stable security definer set search_path = '' as $$
  select coalesce(sum((q >= 100)::int * 50 + (t >= 120)::int * 50), 0)::int
    from (select sum(questoes) as q, sum(tempo_min) as t
            from public.lancamentos where user_id = uid group by data_estudo) d
$$;

create or replace function public.resumo_escudos(uid uuid) returns jsonb
language sql stable security definer set search_path = '' as $$
  with e as (select * from public.escudos where user_id = uid),
       g as (select public.moedas_ganhas(uid) as ganhas, (select count(*) from e)::int as compras)
  select jsonb_build_object(
    'escudos', jsonb_build_object(
      'compras', coalesce((select jsonb_agg(to_char(comprado_em, 'YYYY-MM-DD') order by comprado_em, id) from e), '[]'),
      'usados',  coalesce((select jsonb_agg(to_char(usado_em, 'DD/MM/YYYY') order by usado_em) from e where usado_em is not null), '[]')),
    'moedas', (select jsonb_build_object('ganhas', ganhas, 'gastas', compras * 300,
                                         'saldo', greatest(0, ganhas - compras * 300)) from g))
$$;

create or replace function public.pedidos_admin() returns jsonb
language plpgsql stable security definer set search_path = '' as $$
begin
  if not public.eh_admin() then return null; end if;
  return jsonb_build_object(
    'pendentes', (select count(*) from public.pedidos_editais where status = 'Pendente'),
    'lista', coalesce((select jsonb_agg(x order by x.ordem desc) from (
       select pe.id, pe.id as ordem,
              to_char(pe.criado_em at time zone 'America/Sao_Paulo', 'DD/MM/YYYY HH24:MI') as data,
              p.email, pe.concurso, pe.status, '' as respondido
         from public.pedidos_editais pe join public.perfis p on p.id = pe.user_id
        where pe.status = 'Pendente'
        order by pe.id desc limit 50) x), '[]'));
end $$;

create or replace function public.meus_pedidos() returns jsonb
language sql stable security definer set search_path = '' as $$
  select coalesce(jsonb_agg(x order by x.ordem desc), '[]') from (
    select pe.id as ordem,
           to_char(pe.criado_em at time zone 'America/Sao_Paulo', 'DD/MM/YYYY HH24:MI') as data,
           pe.concurso, pe.status,
           coalesce(to_char(pe.respondido_em at time zone 'America/Sao_Paulo', 'DD/MM/YYYY'), '') as respondido
      from public.pedidos_editais pe
     where pe.user_id = auth.uid()
     order by pe.id desc limit 10) x
$$;

-- Catálogo de editais no formato antigo: { "Concurso": [ {banca, bloco, mat, top, linkMaster}, ... ] }
create or replace function public.catalogo_editais() returns jsonb
language sql stable security definer set search_path = '' as $$
  select coalesce(jsonb_object_agg(concurso, itens), '{}') from (
    select concurso, jsonb_agg(jsonb_build_object('banca', banca, 'bloco', bloco, 'mat', materia,
                                                  'top', topico, 'linkMaster', link_master) order by id) as itens
      from public.editais_base where btrim(concurso) <> '' group by concurso) c
$$;

-- Tudo o que o painel precisa numa chamada só (substitui o doGet).
-- "dados" sai no mesmo formato da Base_Dashboard (cabeçalho + linhas de texto),
-- para o aplicativo continuar funcionando sem mudar os gráficos.
create or replace function public.carregar_painel() returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  uid uuid := public.exigir_acesso();
  p public.perfis%rowtype;
  lb jsonb;
  nicks text[];
begin
  update public.perfis set ultimo_acesso = public.hoje_br()
   where id = uid and ultimo_acesso is distinct from public.hoje_br();
  select * into p from public.perfis where id = uid;
  lb := public.ranking_geral();
  select array_agg(distinct e ->> 'nick') into nicks
    from jsonb_each(lb) t, jsonb_array_elements(t.value) e;

  return jsonb_build_object(
    'status', 'sucesso',
    'nickname', p.nickname,
    'avatar', coalesce(p.avatar, ''),
    'expiration', case when p.expira_em is null then 'Vitalício'
                       else to_char(p.expira_em at time zone 'America/Sao_Paulo', 'DD/MM/YYYY') end,
    'cicloNuvem', case when p.ciclo = '[]'::jsonb then '' else p.ciclo::text end,
    'editalAtivo', p.edital_ativo,
    'progressoEdital', p.progresso_edital::text,
    'dados', jsonb_build_array(jsonb_build_array('Carimbo', 'Data', 'Matéria', 'Tópico', 'Link', 'Tempo',
                                                 'Questões', 'Acertos', 'Fase', 'Metodologia', 'Status', 'Consolidação', 'Email'))
             || coalesce((select jsonb_agg(jsonb_build_array(
                    to_char(l.criado_em at time zone 'America/Sao_Paulo', 'DD/MM/YYYY HH24:MI:SS'),
                    to_char(l.data_estudo, 'DD/MM/YYYY'), l.materia, l.topico, l.link,
                    l.tempo_min::text, l.questoes::text, l.acertos::text, l.fase::text, l.metodologia,
                    case when l.consolidado then 'OK' else '' end,
                    case when l.consolidado then 'CONSOLIDADO' else '' end,
                    p.email) order by l.criado_em, l.id)
                  from public.lancamentos l where l.user_id = uid), '[]'),
    'leaderboards', lb,
    'avatares', public.avatares(coalesce(nicks, '{}')),
    'comparativoGeral', public.comparativo_geral(),
    'escudos', public.resumo_escudos(uid) -> 'escudos',
    'pedidosAdmin', public.pedidos_admin());
end $$;

-- ===== Gravações =====

-- acao=lancamento
create or replace function public.lancar(d jsonb) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare uid uuid := public.exigir_acesso();
begin
  insert into public.lancamentos (user_id, data_estudo, materia, topico, link, tempo_min, questoes, acertos, fase, metodologia)
  values (uid, public.data_br(d ->> 'dataEstudo'), coalesce(d ->> 'materia', ''), coalesce(d ->> 'topico', ''),
          coalesce(d ->> 'tipoLink', ''), round(public.numero_seguro(d ->> 'tempo')),
          floor(public.numero_seguro(d ->> 'questoes')), floor(public.numero_seguro(d ->> 'acertos')),
          case when (d ->> 'fase') ~ '^[1-4]$' then (d ->> 'fase')::smallint else 1 end,
          coalesce(d ->> 'metodologia', ''));
  return jsonb_build_object('status', 'sucesso');
end $$;

-- acao=retificar_ultimo
create or replace function public.retificar_ultimo(d jsonb) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare uid uuid := public.exigir_acesso(); alvo bigint;
begin
  select id into alvo from public.lancamentos where user_id = uid order by criado_em desc, id desc limit 1;
  if alvo is null then raise exception 'Nenhum lançamento encontrado.'; end if;
  update public.lancamentos set
    data_estudo = public.data_br(d ->> 'dataEstudo'),
    materia = coalesce(d ->> 'materia', ''), topico = coalesce(d ->> 'topico', ''),
    link = coalesce(d ->> 'tipoLink', ''), tempo_min = round(public.numero_seguro(d ->> 'tempo')),
    questoes = floor(public.numero_seguro(d ->> 'questoes')), acertos = floor(public.numero_seguro(d ->> 'acertos')),
    fase = case when (d ->> 'fase') ~ '^[1-4]$' then (d ->> 'fase')::smallint else 1 end,
    metodologia = coalesce(d ->> 'metodologia', '')
  where id = alvo;
  return jsonb_build_object('status', 'sucesso');
end $$;

-- acao=importar_historico (até 2000 linhas; repetidas e acima do teto são ignoradas, não derrubam o resto)
create or replace function public.importar_historico(itens jsonb) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  uid uuid := public.exigir_acesso();
  it jsonb;
  v_data date; v_mat text; v_top text; v_t int; v_q int; v_a int;
  importados int := 0; ignorados int := 0; ignorados_teto int := 0;
begin
  if jsonb_typeof(itens) <> 'array' or jsonb_array_length(itens) = 0 then
    raise exception 'Nenhum lançamento enviado.';
  end if;
  if jsonb_array_length(itens) > 2000 then raise exception 'Limite de 2000 linhas por importação.'; end if;

  for it in select * from jsonb_array_elements(itens) loop
    begin
      v_data := public.data_br(it ->> 'data');
      v_mat := public.limpar_texto(it ->> 'mat', 120);
      v_top := public.limpar_texto(it ->> 'top', 500);
      v_t := round(public.numero_seguro(it ->> 't'));
      v_q := floor(public.numero_seguro(it ->> 'q'));
      v_a := floor(public.numero_seguro(it ->> 'a'));
      if exists (select 1 from public.lancamentos l
                  where l.user_id = uid and l.data_estudo = v_data and lower(l.materia) = lower(v_mat)
                    and lower(l.topico) = lower(v_top) and l.tempo_min = v_t and l.questoes = v_q and l.acertos = v_a) then
        ignorados := ignorados + 1;
        continue;
      end if;
      insert into public.lancamentos (user_id, data_estudo, materia, topico, tempo_min, questoes, acertos, fase, metodologia)
      values (uid, v_data, v_mat, v_top, v_t, v_q, v_a, 4, coalesce(it ->> 'met', ''));
      importados := importados + 1;
    exception when others then
      ignorados := ignorados + 1;
      if sqlerrm like 'Teto diário%' then ignorados_teto := ignorados_teto + 1; end if;
    end;
  end loop;
  return jsonb_build_object('status', 'sucesso', 'importados', importados, 'ignorados', ignorados, 'ignoradosTeto', ignorados_teto);
end $$;

-- acao=apagar_historico (sem histórico não há moedas: zera os escudos também)
create or replace function public.apagar_historico() returns jsonb
language plpgsql security definer set search_path = '' as $$
declare uid uuid := auth.uid(); n int;
begin
  if uid is null then raise exception 'Sessão inválida. Faça login novamente.'; end if;
  delete from public.lancamentos where user_id = uid;
  get diagnostics n = row_count;
  delete from public.escudos where user_id = uid;
  return jsonb_build_object('status', 'sucesso', 'apagados', n);
end $$;

-- acao=salvar_ciclo_nuvem
create or replace function public.salvar_ciclo(p_ciclo jsonb) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare uid uuid := public.exigir_acesso();
begin
  if p_ciclo is null or jsonb_typeof(p_ciclo) <> 'array' then raise exception 'Ciclo inválido.'; end if;
  if length(p_ciclo::text) > 45000 then raise exception 'Ciclo grande demais para ser salvo.'; end if;
  update public.perfis set ciclo = p_ciclo where id = uid;
  return jsonb_build_object('status', 'sucesso');
end $$;

-- acao=salvar_progresso_edital
create or replace function public.salvar_progresso_edital(p_edital text, p_progresso jsonb) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare uid uuid := public.exigir_acesso();
begin
  if p_progresso is null or jsonb_typeof(p_progresso) <> 'object' then raise exception 'Progresso inválido.'; end if;
  if length(p_progresso::text) > 315000 then raise exception 'Progresso grande demais para ser salvo.'; end if;
  update public.perfis set edital_ativo = coalesce(p_edital, ''), progresso_edital = p_progresso where id = uid;
  return jsonb_build_object('status', 'sucesso');
end $$;

-- acao=updateProfile (codinome repetido ganha sufixo _2, _3..., como antes; p_avatar null = mantém a foto)
create or replace function public.atualizar_perfil(p_nickname text, p_avatar text default null) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  uid uuid := public.exigir_acesso();
  base text := public.limpar_nick(p_nickname);
  nick text;
  sufixo int := 2;
begin
  if char_length(base) < 3 then
    raise exception 'Codinome inválido (mínimo de 3 caracteres, sem símbolos especiais).';
  end if;
  if p_avatar is not null and p_avatar <> ''
     and (char_length(p_avatar) > 40000 or p_avatar !~ '^data:image/(png|jpeg|jpg|webp|gif);base64,[A-Za-z0-9+/=]+$') then
    raise exception 'Foto inválida. Use PNG, JPG ou WEBP.';
  end if;
  nick := base;
  while exists (select 1 from public.perfis where lower(nickname) = lower(nick) and id <> uid) loop
    nick := left(base, 17) || '_' || sufixo;
    sufixo := sufixo + 1;
  end loop;
  update public.perfis
     set nickname = nick,
         avatar = case when p_avatar is null then avatar else nullif(p_avatar, '') end
   where id = uid;
  return jsonb_build_object('status', 'sucesso', 'nickname', nick);
end $$;

-- acao=comprar_escudo
create or replace function public.comprar_escudo() returns jsonb
language plpgsql security definer set search_path = '' as $$
declare uid uuid := public.exigir_acesso(); guardados int; compras int; ganhas int;
begin
  perform pg_advisory_xact_lock(hashtext(uid::text));
  select count(*) filter (where usado_em is null), count(*) into guardados, compras
    from public.escudos where user_id = uid;
  if guardados >= 2 then raise exception 'Você já tem 2 escudos guardados (o máximo).'; end if;
  ganhas := public.moedas_ganhas(uid);
  if ganhas - compras * 300 < 300 then
    raise exception 'Moedas insuficientes: o escudo custa 300 e você tem %.', greatest(0, ganhas - compras * 300);
  end if;
  insert into public.escudos (user_id) values (uid);
  return jsonb_build_object('status', 'sucesso') || public.resumo_escudos(uid);
end $$;

-- acao=usar_escudos (datas "dd/MM/yyyy" de dias sem estudo; cada uma gasta o escudo guardado mais antigo)
create or replace function public.usar_escudos(p_datas text[]) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  uid uuid := public.exigir_acesso();
  dias date[];
  d date;
  esc record;
begin
  if p_datas is null or cardinality(p_datas) = 0 or cardinality(p_datas) > 2 then
    raise exception 'Datas inválidas.';
  end if;
  perform pg_advisory_xact_lock(hashtext(uid::text));
  select array_agg(x order by x) into dias from (select public.data_br(t) as x from unnest(p_datas) t) s;
  if cardinality(array(select distinct unnest(dias))) <> cardinality(dias) then
    raise exception 'Datas inválidas.';
  end if;

  foreach d in array dias loop
    if d >= public.hoje_br() then raise exception 'Só dias que já passaram podem ser protegidos.'; end if;
    if exists (select 1 from public.escudos where user_id = uid and usado_em = d) then
      raise exception 'Dia já protegido: %', to_char(d, 'DD/MM/YYYY');
    end if;
    if exists (select 1 from public.lancamentos where user_id = uid and data_estudo = d) then
      raise exception 'Você estudou em %: não precisa de escudo.', to_char(d, 'DD/MM/YYYY');
    end if;
    select id, comprado_em into esc from public.escudos
     where user_id = uid and usado_em is null order by comprado_em, id limit 1;
    if not found then raise exception 'Escudos insuficientes.'; end if;
    if esc.comprado_em > d then
      raise exception 'O escudo foi comprado depois de % e não cobre esse dia.', to_char(d, 'DD/MM/YYYY');
    end if;
    update public.escudos set usado_em = d where id = esc.id;
  end loop;
  return jsonb_build_object('status', 'sucesso') || public.resumo_escudos(uid);
end $$;

-- acao=solicitar_edital
create or replace function public.solicitar_edital(p_concurso text) returns jsonb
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
  insert into public.pedidos_editais (user_id, concurso) values (uid, c);
  return jsonb_build_object('status', 'sucesso', 'pedidos', public.meus_pedidos());
end $$;

-- acao=atualizar_pedido (só o administrador)
create or replace function public.atualizar_pedido(p_id bigint, p_status text) returns jsonb
language plpgsql security definer set search_path = '' as $$
begin
  if not public.eh_admin() then raise exception 'Ação restrita ao administrador.'; end if;
  if p_status not in ('Pendente', 'Mapeado', 'Recusado') then raise exception 'Status inválido.'; end if;
  update public.pedidos_editais
     set status = p_status, respondido_em = case when p_status = 'Pendente' then null else now() end
   where id = p_id;
  if not found then raise exception 'Pedido não encontrado.'; end if;
  return jsonb_build_object('status', 'sucesso', 'pedidosAdmin', public.pedidos_admin());
end $$;

-- ===== Métricas diárias (agendar com pg_cron, ver MIGRACAO.md) =====
create or replace function public.registrar_metricas() returns void
language plpgsql security definer set search_path = '' as $$
declare
  hoje date := public.hoje_br();
  lim7 date := public.hoje_br() - 6;
begin
  insert into public.metricas_diarias as m values (
    hoje,
    (select count(*) from public.perfis),
    (select count(*) from public.perfis where (cadastro_em at time zone 'America/Sao_Paulo')::date = hoje),
    (select count(*) from public.perfis where ultimo_acesso = hoje),
    (select count(*) from public.perfis where ultimo_acesso >= lim7),
    (select count(distinct user_id) from public.lancamentos where (criado_em at time zone 'America/Sao_Paulo')::date = hoje),
    (select count(distinct user_id) from public.lancamentos where (criado_em at time zone 'America/Sao_Paulo')::date >= lim7),
    (select count(*) from public.lancamentos where (criado_em at time zone 'America/Sao_Paulo')::date = hoje),
    (select coalesce(sum(questoes), 0) from public.lancamentos where (criado_em at time zone 'America/Sao_Paulo')::date = hoje),
    greatest(0, 100 - (select count(*) from public.perfis) - (select count(*) from public.acessos_liberados))
  )
  on conflict (data) do update set
    total_usuarios = excluded.total_usuarios, novos_cadastros = excluded.novos_cadastros,
    acessaram_hoje = excluded.acessaram_hoje, ativos_7d = excluded.ativos_7d,
    estudaram_hoje = excluded.estudaram_hoje, estudaram_7d = excluded.estudaram_7d,
    lancamentos_hoje = excluded.lancamentos_hoje, questoes_hoje = excluded.questoes_hoje,
    vagas_fundador = excluded.vagas_fundador;
end $$;

-- ---------------------------------------------------------------------
-- 5. Quem pode chamar cada função
--    (no Postgres toda função nasce liberada para todos: fecha e libera uma a uma)
-- ---------------------------------------------------------------------
do $$
declare f record;
begin
  for f in select p.oid::regprocedure as assinatura
             from pg_proc p join pg_namespace n on n.oid = p.pronamespace
            where n.nspname = 'public'
              and p.proname not in ('hoje_br', 'limpar_texto', 'limpar_nick', 'numero_seguro', 'data_br') loop
    execute format('revoke all on function %s from public, anon, authenticated', f.assinatura);
  end loop;
end $$;

-- Antes do login (tela de cadastro)
grant execute on function public.vagas_fundador() to anon, authenticated;
grant execute on function public.preparar_cadastro(text, text) to anon, authenticated;

-- Aluno logado
grant execute on function
  public.carregar_painel(), public.catalogo_editais(), public.meus_pedidos(),
  public.lancar(jsonb), public.retificar_ultimo(jsonb), public.importar_historico(jsonb),
  public.apagar_historico(), public.salvar_ciclo(jsonb), public.salvar_progresso_edital(text, jsonb),
  public.atualizar_perfil(text, text), public.comprar_escudo(), public.usar_escudos(text[]),
  public.solicitar_edital(text), public.atualizar_pedido(bigint, text)
to authenticated;

-- Usadas pelas políticas de acesso e pelo login (confere se a assinatura está em dia)
grant execute on function public.eh_admin(), public.exigir_acesso() to authenticated;

-- =====================================================================
-- 6. Flashcards (v29-94)
-- Cards de pergunta/resposta e de Certo/Errado (estilo Cebraspe), com revisão espaçada:
--   Errei  → volta amanhã
--   Difícil → volta em 3 dias (ou na metade do intervalo atual, se for maior)
--   Fácil  → sobe a escada 7 → 15 → 30 → 60 → 120 dias
-- Dia com revisão de flashcards conta para a ofensiva.
-- =====================================================================

-- Texto de card: aceita quebra de linha; tira os demais caracteres de controle
create or replace function public.limpar_card(t text, maximo int) returns text
language sql immutable set search_path = '' as $$
  select left(btrim(regexp_replace(regexp_replace(coalesce(t, ''), E'\r\n?', E'\n', 'g'),
                                   E'[\\x01-\\x08\\x0B\\x0C\\x0E-\\x1F\\x7F]+', ' ', 'g'), E' \t\n'), maximo)
$$;

create table if not exists public.flashcards (
  id              bigint generated always as identity primary key,
  user_id         uuid not null default auth.uid() references public.perfis(id) on delete cascade,
  tipo            text not null default 'pergunta' check (tipo in ('pergunta', 'certo_errado')),
  frente          text not null check (char_length(frente) between 1 and 1000),
  verso           text not null default '' check (char_length(verso) <= 2000),
  gabarito        boolean,                  -- só no Certo/Errado: true = CERTO
  materia         text not null default '' check (char_length(materia) <= 120),
  topico          text not null default '' check (char_length(topico) <= 500),
  criado_em       timestamptz not null default now(),
  atualizado_em   timestamptz not null default now(),
  proxima_revisao date not null default public.hoje_br(),
  intervalo_dias  int not null default 0,
  revisoes        int not null default 0,
  acertos         int not null default 0,
  ultima_revisao  timestamptz,
  desenho         text not null default '' check (char_length(desenho) <= 200), -- imagem na pasta "desenhos" do Storage (fase 8)
  check (tipo <> 'certo_errado' or gabarito is not null),
  check (tipo <> 'pergunta' or char_length(verso) >= 1)
);
create index if not exists flashcards_usuario on public.flashcards (user_id, proxima_revisao);

create table if not exists public.revisoes_flashcards (
  id          bigint generated always as identity primary key,
  user_id     uuid not null references public.perfis(id) on delete cascade,
  card_id     bigint references public.flashcards(id) on delete set null,
  dia         date not null default public.hoje_br(),
  resposta    text not null check (resposta in ('errei', 'dificil', 'facil')),
  revisado_em timestamptz not null default now()
);
create index if not exists revisoes_usuario_dia on public.revisoes_flashcards (user_id, dia);

alter table public.flashcards enable row level security;
alter table public.revisoes_flashcards enable row level security;
revoke all on public.flashcards, public.revisoes_flashcards from anon, authenticated;
grant select on public.flashcards, public.revisoes_flashcards to authenticated;
grant select, insert, update, delete on public.flashcards, public.revisoes_flashcards to service_role;
grant usage, select on all sequences in schema public to service_role;
create policy flashcards_leitura on public.flashcards for select to authenticated using (user_id = auth.uid());
create policy revisoes_leitura on public.revisoes_flashcards for select to authenticated using (user_id = auth.uid());

-- Card no formato do aplicativo
create or replace function public.card_json(c public.flashcards) returns jsonb
language sql stable set search_path = '' as $$
  select jsonb_build_object(
    'id', c.id, 'tipo', c.tipo, 'frente', c.frente, 'verso', c.verso, 'gabarito', c.gabarito,
    'materia', c.materia, 'topico', c.topico,
    'proxima', to_char(c.proxima_revisao, 'YYYY-MM-DD'), 'intervalo', c.intervalo_dias,
    'revisoes', c.revisoes, 'acertos', c.acertos,
    'criado', to_char(c.criado_em at time zone 'America/Sao_Paulo', 'YYYY-MM-DD'),
    'desenho', c.desenho)
$$;

-- Resumo para o painel: total, cards para hoje, revisados hoje e dias com revisão (ofensiva)
create or replace function public.resumo_flashcards() returns jsonb
language plpgsql stable security definer set search_path = '' as $$
declare uid uuid := public.exigir_acesso();
begin
  return jsonb_build_object(
    'status', 'sucesso',
    'total', (select count(*) from public.flashcards where user_id = uid),
    'hoje', (select count(*) from public.flashcards where user_id = uid and proxima_revisao <= public.hoje_br()),
    'revisadosHoje', (select count(*) from public.revisoes_flashcards where user_id = uid and dia = public.hoje_br()),
    'diasRevisao', coalesce((select jsonb_agg(d order by d) from (
                      select distinct to_char(dia, 'YYYY-MM-DD') as d
                        from public.revisoes_flashcards where user_id = uid) x), '[]'));
end $$;

create or replace function public.meus_flashcards() returns jsonb
language plpgsql stable security definer set search_path = '' as $$
declare uid uuid := public.exigir_acesso();
begin
  return jsonb_build_object('status', 'sucesso', 'cards',
    coalesce((select jsonb_agg(public.card_json(c) order by c.proxima_revisao, c.id)
                from public.flashcards c where c.user_id = uid), '[]'));
end $$;

-- Cria (sem id) ou edita (com id) um card do próprio aluno
create or replace function public.salvar_flashcard(d jsonb) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  uid uuid := public.exigir_acesso();
  v_id bigint := nullif(d ->> 'id', '')::bigint;
  v_tipo text := case when d ->> 'tipo' = 'certo_errado' then 'certo_errado' else 'pergunta' end;
  v_frente text := public.limpar_card(d ->> 'frente', 1000);
  v_verso text := public.limpar_card(d ->> 'verso', 2000);
  v_gab boolean := case when v_tipo = 'certo_errado' then (d ->> 'gabarito')::boolean end;
  v_mat text := public.limpar_texto(d ->> 'materia', 120);
  v_top text := public.limpar_texto(d ->> 'topico', 500);
  c public.flashcards%rowtype;
begin
  if v_frente = '' then raise exception 'Escreva a frente do card.'; end if;
  if v_tipo = 'pergunta' and v_verso = '' then raise exception 'Escreva a resposta (verso) do card.'; end if;
  if v_tipo = 'certo_errado' and v_gab is null then raise exception 'Marque se a afirmação está CERTA ou ERRADA.'; end if;

  if v_id is null then
    perform pg_advisory_xact_lock(hashtext(uid::text));
    if (select count(*) from public.flashcards where user_id = uid) >= 5000 then
      raise exception 'Limite de 5.000 flashcards atingido. Exclua cards que você já domina.';
    end if;
    insert into public.flashcards (user_id, tipo, frente, verso, gabarito, materia, topico)
    values (uid, v_tipo, v_frente, v_verso, v_gab, v_mat, v_top)
    returning * into c;
  else
    update public.flashcards
       set tipo = v_tipo, frente = v_frente, verso = v_verso, gabarito = v_gab,
           materia = v_mat, topico = v_top, atualizado_em = now()
     where id = v_id and user_id = uid
    returning * into c;
    if not found then raise exception 'Card não encontrado.'; end if;
  end if;
  return jsonb_build_object('status', 'sucesso', 'card', public.card_json(c));
end $$;

create or replace function public.excluir_flashcard(p_id bigint) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare uid uuid := public.exigir_acesso();
begin
  delete from public.flashcards where id = p_id and user_id = uid;
  if not found then raise exception 'Card não encontrado.'; end if;
  return jsonb_build_object('status', 'sucesso');
end $$;

-- Registra a revisão e agenda a próxima
create or replace function public.revisar_flashcard(p_id bigint, p_resposta text) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  uid uuid := public.exigir_acesso();
  c public.flashcards%rowtype;
  novo int;
begin
  if p_resposta not in ('errei', 'dificil', 'facil') then raise exception 'Resposta inválida.'; end if;
  select * into c from public.flashcards where id = p_id and user_id = uid for update;
  if not found then raise exception 'Card não encontrado.'; end if;

  novo := case p_resposta
    when 'errei'   then 1
    when 'dificil' then greatest(3, c.intervalo_dias / 2)
    else (select coalesce(min(x), 120) from unnest(array[7, 15, 30, 60, 120]) x where x > c.intervalo_dias)
  end;

  update public.flashcards
     set intervalo_dias = novo, proxima_revisao = public.hoje_br() + novo,
         revisoes = revisoes + 1, acertos = acertos + (p_resposta <> 'errei')::int, ultima_revisao = now()
   where id = p_id
  returning * into c;
  insert into public.revisoes_flashcards (user_id, card_id, resposta) values (uid, p_id, p_resposta);

  return jsonb_build_object('status', 'sucesso', 'card', public.card_json(c));
end $$;

revoke all on function public.limpar_card(text, int), public.card_json(public.flashcards),
  public.resumo_flashcards(), public.meus_flashcards(), public.salvar_flashcard(jsonb),
  public.excluir_flashcard(bigint), public.revisar_flashcard(bigint, text) from public, anon, authenticated;
grant execute on function public.limpar_card(text, int) to public;
grant execute on function public.resumo_flashcards(), public.meus_flashcards(), public.salvar_flashcard(jsonb),
  public.excluir_flashcard(bigint), public.revisar_flashcard(bigint, text) to authenticated;

-- Escudo: dia com revisão de flashcards já conta como dia estudado
-- acao=usar_escudos (datas "dd/MM/yyyy" de dias sem estudo; cada uma gasta o escudo guardado mais antigo)
create or replace function public.usar_escudos(p_datas text[]) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  uid uuid := public.exigir_acesso();
  dias date[];
  d date;
  esc record;
begin
  if p_datas is null or cardinality(p_datas) = 0 or cardinality(p_datas) > 2 then
    raise exception 'Datas inválidas.';
  end if;
  perform pg_advisory_xact_lock(hashtext(uid::text));
  select array_agg(x order by x) into dias from (select public.data_br(t) as x from unnest(p_datas) t) s;
  if cardinality(array(select distinct unnest(dias))) <> cardinality(dias) then
    raise exception 'Datas inválidas.';
  end if;

  foreach d in array dias loop
    if d >= public.hoje_br() then raise exception 'Só dias que já passaram podem ser protegidos.'; end if;
    if exists (select 1 from public.escudos where user_id = uid and usado_em = d) then
      raise exception 'Dia já protegido: %', to_char(d, 'DD/MM/YYYY');
    end if;
    if exists (select 1 from public.lancamentos where user_id = uid and data_estudo = d) then
      raise exception 'Você estudou em %: não precisa de escudo.', to_char(d, 'DD/MM/YYYY');
    end if;
    if exists (select 1 from public.revisoes_flashcards where user_id = uid and dia = d) then
      raise exception 'Você revisou flashcards em %: não precisa de escudo.', to_char(d, 'DD/MM/YYYY');
    end if;
    select id, comprado_em into esc from public.escudos
     where user_id = uid and usado_em is null order by comprado_em, id limit 1;
    if not found then raise exception 'Escudos insuficientes.'; end if;
    if esc.comprado_em > d then
      raise exception 'O escudo foi comprado depois de % e não cobre esse dia.', to_char(d, 'DD/MM/YYYY');
    end if;
    update public.escudos set usado_em = d where id = esc.id;
  end loop;
  return jsonb_build_object('status', 'sucesso') || public.resumo_escudos(uid);
end $$;


-- =====================================================================
-- Fase 8: desenhos dos flashcards (v29-102). A pasta privada "desenhos" do Storage e as regras
-- de acesso estão em fase8_desenhos.sql (rodar aquele arquivo, que cria tudo).
-- =====================================================================
create or replace function public.definir_desenho_flashcard(p_id bigint, p_desenho text) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  uid uuid := public.exigir_acesso();
  v_novo text := coalesce(trim(p_desenho), '');
  v_antigo text;
  c public.flashcards%rowtype;
begin
  if v_novo <> '' and v_novo !~ ('^' || uid::text || '/[A-Za-z0-9_-]{1,60}\.(webp|png)$') then
    raise exception 'Desenho inválido.';
  end if;
  select desenho into v_antigo from public.flashcards where id = p_id and user_id = uid for update;
  if not found then raise exception 'Card não encontrado.'; end if;
  update public.flashcards set desenho = v_novo, atualizado_em = now()
   where id = p_id and user_id = uid
  returning * into c;
  return jsonb_build_object('status', 'sucesso', 'card', public.card_json(c),
                            'antigo', case when v_antigo is distinct from v_novo then coalesce(v_antigo, '') else '' end);
end $$;
revoke all on function public.definir_desenho_flashcard(bigint, text) from public, anon;
grant execute on function public.definir_desenho_flashcard(bigint, text) to authenticated;

-- =====================================================================
-- Editais montados pelos alunos (v29-104) — mesmo conteúdo de fase9_editais_alunos.sql
-- =====================================================================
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

-- =====================================================================
-- Fase 10: imagens nos flashcards (v29-107)
-- =====================================================================
-- 1. Coluna
alter table public.flashcards add column if not exists imagens text[] not null default '{}';
do $$
begin
  if not exists (select 1 from pg_constraint where conname = 'flashcards_imagens_check') then
    alter table public.flashcards add constraint flashcards_imagens_check check (cardinality(imagens) <= 4);
  end if;
end $$;

-- 2. Pasta privada no Storage (200 KB = 204800 bytes por imagem)
insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('imagens-cards', 'imagens-cards', false, 204800, array['image/webp', 'image/jpeg', 'image/png'])
on conflict (id) do update set public = false, file_size_limit = excluded.file_size_limit,
                                allowed_mime_types = excluded.allowed_mime_types;

drop policy if exists imagens_cards_ler on storage.objects;
drop policy if exists imagens_cards_gravar on storage.objects;
drop policy if exists imagens_cards_apagar on storage.objects;
create policy imagens_cards_ler on storage.objects for select to authenticated
  using (bucket_id = 'imagens-cards' and (storage.foldername(name))[1] = (select auth.uid())::text);
create policy imagens_cards_gravar on storage.objects for insert to authenticated
  with check (bucket_id = 'imagens-cards' and (storage.foldername(name))[1] = (select auth.uid())::text);
create policy imagens_cards_apagar on storage.objects for delete to authenticated
  using (bucket_id = 'imagens-cards' and (storage.foldername(name))[1] = (select auth.uid())::text);

-- 3a. O card passa a trazer as imagens
create or replace function public.card_json(c public.flashcards) returns jsonb
language sql stable set search_path = '' as $$
  select jsonb_build_object(
    'id', c.id, 'tipo', c.tipo, 'frente', c.frente, 'verso', c.verso, 'gabarito', c.gabarito,
    'materia', c.materia, 'topico', c.topico,
    'proxima', to_char(c.proxima_revisao, 'YYYY-MM-DD'), 'intervalo', c.intervalo_dias,
    'revisoes', c.revisoes, 'acertos', c.acertos,
    'criado', to_char(c.criado_em at time zone 'America/Sao_Paulo', 'YYYY-MM-DD'),
    'desenho', c.desenho, 'imagens', to_jsonb(c.imagens))
$$;

-- 3b. Define a lista de imagens de um card. Devolve as que saíram, para a plataforma apagar os arquivos.
create or replace function public.definir_imagens_flashcard(p_id bigint, p_imagens text[]) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  uid uuid := public.exigir_acesso();
  v_novas text[] := coalesce(p_imagens, '{}');
  v_antigas text[];
  v_outras int;
  c public.flashcards%rowtype;
begin
  if cardinality(v_novas) > 4 then raise exception 'Máximo de 4 imagens por card.'; end if;
  if exists (select 1 from unnest(v_novas) i
              where i is null or i !~ ('^' || uid::text || '/[A-Za-z0-9_-]{1,60}\.(webp|jpg|png)$')) then
    raise exception 'Imagem inválida.';
  end if;
  if (select count(distinct i) from unnest(v_novas) i) <> cardinality(v_novas) then
    raise exception 'Imagem repetida no card.';
  end if;
  perform pg_advisory_xact_lock(hashtext(uid::text));
  select imagens into v_antigas from public.flashcards where id = p_id and user_id = uid for update;
  if not found then raise exception 'Card não encontrado.'; end if;
  select coalesce(sum(cardinality(imagens)), 0) into v_outras
    from public.flashcards where user_id = uid and id <> p_id;
  if cardinality(v_novas) > cardinality(v_antigas) and v_outras + cardinality(v_novas) > 300 then
    raise exception 'Limite de 300 imagens atingido. Tire as imagens de cards que você já domina.';
  end if;
  update public.flashcards set imagens = v_novas, atualizado_em = now()
   where id = p_id and user_id = uid
  returning * into c;
  return jsonb_build_object('status', 'sucesso', 'card', public.card_json(c),
    'removidas', coalesce((select jsonb_agg(i) from unnest(v_antigas) i where i <> all (v_novas)), '[]'::jsonb));
end $$;
revoke all on function public.definir_imagens_flashcard(bigint, text[]) from public, anon;
grant execute on function public.definir_imagens_flashcard(bigint, text[]) to authenticated;

-- =====================================================================
-- Plano grátis (v29-109) — mesmo conteúdo de fase11_plano_gratis.sql (as definições abaixo substituem as anteriores)
-- =====================================================================
-- 1. Quem é premium: validade vazia (vitalício) ou ainda no futuro. Todo o resto é plano grátis.
create or replace function public.eh_premium() returns boolean
language sql stable security definer set search_path = '' as $$
  select exists (select 1 from public.perfis p
                  where p.id = auth.uid() and (p.expira_em is null or p.expira_em > now()))
$$;

-- Para mudar o limite de flashcards do plano grátis, troque só este número e rode esta função
create or replace function public.limite_cards_gratis() returns int
language sql immutable set search_path = '' as $$ select 100 $$;

-- Contas grátis não ocupam vaga de fundador
create or replace function public.vagas_restantes() returns int
language sql stable security definer set search_path = '' as $$
  select greatest(0, 100 - (select count(*) from public.perfis where origem <> 'GRATIS')
                         - (select count(*) from public.acessos_liberados))::int
$$;

revoke all on function public.eh_premium(), public.limite_cards_gratis(), public.vagas_restantes() from public, anon, authenticated;
grant execute on function public.eh_premium() to authenticated; -- usada pelas regras das pastas de imagens

-- 2. Acesso vencido não bloqueia mais: a conta continua no plano grátis
create or replace function public.exigir_acesso() returns uuid
language plpgsql stable security definer set search_path = '' as $$
declare uid uuid := auth.uid();
begin
  if uid is null then raise exception 'Sessão inválida. Faça login novamente.'; end if;
  if not exists (select 1 from public.perfis p where p.id = uid) then raise exception 'Sessão inválida. Faça login novamente.'; end if;
  return uid;
end $$;

-- 3. Cadastro: depois das 100 vagas, a conta nasce no plano grátis (antes: lista de espera)
create or replace function public.vagas_fundador() returns jsonb
language sql stable security definer set search_path = '' as $$
  select jsonb_build_object(
    'status', 'sucesso',
    'restantes', public.vagas_restantes(),
    'limite', 100, 'anos', 5)
$$;

create or replace function public.preparar_cadastro(p_email text, p_nickname text) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  em text := lower(btrim(coalesce(p_email, '')));
  nick text := public.limpar_nick(p_nickname);
  lib public.acessos_liberados%rowtype;
  v_premium boolean;
begin
  if em !~ '^[^[:space:]@]+@[^[:space:]@]+\.[^[:space:]@]+$' then
    return jsonb_build_object('status', 'erro', 'mensagem', 'E-mail inválido.');
  end if;
  if char_length(nick) < 3 then
    return jsonb_build_object('status', 'erro', 'mensagem', 'Codinome inválido (mínimo de 3 caracteres, sem símbolos especiais).');
  end if;
  if exists (select 1 from public.perfis p where lower(p.email) = em) then
    return jsonb_build_object('status', 'erro', 'mensagem', 'Conta já ativada!');
  end if;
  if exists (select 1 from public.perfis p where lower(p.nickname) = lower(nick)) then
    return jsonb_build_object('status', 'erro', 'mensagem', format('O codinome "%s" já está em uso. Escolha outro.', nick));
  end if;
  select * into lib from public.acessos_liberados a where a.email = em;
  if found then v_premium := lib.expira_em is null or lib.expira_em > now();
  else v_premium := public.vagas_restantes() > 0;
  end if;
  return jsonb_build_object('status', 'sucesso', 'nickname', nick,
                            'plano', case when v_premium then 'premium' else 'gratis' end);
end $$;

create or replace function public.criar_perfil_novo_usuario() returns trigger
language plpgsql security definer set search_path = '' as $$
declare
  nick_pedido text := public.limpar_nick(new.raw_user_meta_data ->> 'nickname');
  nick text;
  lib public.acessos_liberados%rowtype;
  exp timestamptz;
  orig text;
begin
  -- Alunos trazidos da planilha: o script de migração cria o perfil com os dados antigos
  if coalesce(new.raw_app_meta_data ->> 'importado', '') = 'true' then
    return new;
  end if;

  nick := nick_pedido;
  if char_length(nick) < 3 then
    nick := 'Aluno_' || (1000 + floor(random() * 9000))::int;
  end if;
  while exists (select 1 from public.perfis p where lower(p.nickname) = lower(nick)) loop
    if char_length(nick_pedido) >= 3 then
      raise exception 'O codinome "%" já está em uso. Escolha outro.', nick;
    end if;
    nick := 'Aluno_' || (1000 + floor(random() * 9000))::int;
  end loop;

  -- um cadastro por vez na contagem das vagas
  perform pg_advisory_xact_lock(hashtext('vagas_fundador'));
  select * into lib from public.acessos_liberados a where a.email = lower(new.email);
  if found then
    exp := lib.expira_em;
    orig := lib.origem;
    delete from public.acessos_liberados a where a.email = lower(new.email);
  elsif public.vagas_restantes() > 0 then
    exp := now() + interval '5 years';
    orig := 'FUNDADOR';
  else
    exp := now();        -- sem período premium: entra direto no plano grátis
    orig := 'GRATIS';
  end if;

  insert into public.perfis (id, email, nickname, expira_em, origem)
  values (new.id, lower(new.email), nick, exp, orig);
  return new;
end $$;

-- 4. Painel: informa o plano; o comparativo com os outros alunos vai só para o premium
create or replace function public.carregar_painel() returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  uid uuid := public.exigir_acesso();
  p public.perfis%rowtype;
  premium boolean;
  lb jsonb;
  nicks text[];
begin
  update public.perfis set ultimo_acesso = public.hoje_br()
   where id = uid and ultimo_acesso is distinct from public.hoje_br();
  select * into p from public.perfis where id = uid;
  premium := p.expira_em is null or p.expira_em > now();
  lb := public.ranking_geral();
  select array_agg(distinct e ->> 'nick') into nicks
    from jsonb_each(lb) t, jsonb_array_elements(t.value) e;

  return jsonb_build_object(
    'status', 'sucesso',
    'nickname', p.nickname,
    'avatar', coalesce(p.avatar, ''),
    'expiration', case when not premium then 'Plano grátis'
                       when p.expira_em is null then 'Vitalício'
                       else to_char(p.expira_em at time zone 'America/Sao_Paulo', 'DD/MM/YYYY') end,
    'plano', case when premium then 'premium' else 'gratis' end,
    'premiumVenceu', case when not premium and p.origem <> 'GRATIS'
                          then to_char(p.expira_em at time zone 'America/Sao_Paulo', 'DD/MM/YYYY') else '' end,
    'limiteCards', public.limite_cards_gratis(),
    'cicloNuvem', case when p.ciclo = '[]'::jsonb then '' else p.ciclo::text end,
    'editalAtivo', p.edital_ativo,
    'progressoEdital', p.progresso_edital::text,
    'dados', jsonb_build_array(jsonb_build_array('Carimbo', 'Data', 'Matéria', 'Tópico', 'Link', 'Tempo',
                                                 'Questões', 'Acertos', 'Fase', 'Metodologia', 'Status', 'Consolidação', 'Email'))
             || coalesce((select jsonb_agg(jsonb_build_array(
                    to_char(l.criado_em at time zone 'America/Sao_Paulo', 'DD/MM/YYYY HH24:MI:SS'),
                    to_char(l.data_estudo, 'DD/MM/YYYY'), l.materia, l.topico, l.link,
                    l.tempo_min::text, l.questoes::text, l.acertos::text, l.fase::text, l.metodologia,
                    case when l.consolidado then 'OK' else '' end,
                    case when l.consolidado then 'CONSOLIDADO' else '' end,
                    p.email) order by l.criado_em, l.id)
                  from public.lancamentos l where l.user_id = uid), '[]'),
    'leaderboards', lb,
    'avatares', public.avatares(coalesce(nicks, '{}')),
    'comparativoGeral', case when premium then public.comparativo_geral() end,
    'escudos', public.resumo_escudos(uid) -> 'escudos',
    'pedidosAdmin', public.pedidos_admin());
end $$;

-- 5. Limites do plano grátis. O que já foi criado continua lá: dá para ver, editar o texto e apagar.
create or replace function public.salvar_flashcard(d jsonb) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  uid uuid := public.exigir_acesso();
  v_id bigint := nullif(d ->> 'id', '')::bigint;
  v_tipo text := case when d ->> 'tipo' = 'certo_errado' then 'certo_errado' else 'pergunta' end;
  v_frente text := public.limpar_card(d ->> 'frente', 1000);
  v_verso text := public.limpar_card(d ->> 'verso', 2000);
  v_gab boolean := case when v_tipo = 'certo_errado' then (d ->> 'gabarito')::boolean end;
  v_mat text := public.limpar_texto(d ->> 'materia', 120);
  v_top text := public.limpar_texto(d ->> 'topico', 500);
  c public.flashcards%rowtype;
begin
  if v_frente = '' then raise exception 'Escreva a frente do card.'; end if;
  if v_tipo = 'pergunta' and v_verso = '' then raise exception 'Escreva a resposta (verso) do card.'; end if;
  if v_tipo = 'certo_errado' and v_gab is null then raise exception 'Marque se a afirmação está CERTA ou ERRADA.'; end if;

  if v_id is null then
    perform pg_advisory_xact_lock(hashtext(uid::text));
    if (select count(*) from public.flashcards where user_id = uid) >= 5000 then
      raise exception 'Limite de 5.000 flashcards atingido. Exclua cards que você já domina.';
    end if;
    if not public.eh_premium()
       and (select count(*) from public.flashcards where user_id = uid) >= public.limite_cards_gratis() then
      raise exception 'O plano grátis vai até % flashcards. Exclua um card que você já domina ou passe para o Premium.', public.limite_cards_gratis();
    end if;
    insert into public.flashcards (user_id, tipo, frente, verso, gabarito, materia, topico)
    values (uid, v_tipo, v_frente, v_verso, v_gab, v_mat, v_top)
    returning * into c;
  else
    update public.flashcards
       set tipo = v_tipo, frente = v_frente, verso = v_verso, gabarito = v_gab,
           materia = v_mat, topico = v_top, atualizado_em = now()
     where id = v_id and user_id = uid
    returning * into c;
    if not found then raise exception 'Card não encontrado.'; end if;
  end if;
  return jsonb_build_object('status', 'sucesso', 'card', public.card_json(c));
end $$;

create or replace function public.definir_desenho_flashcard(p_id bigint, p_desenho text) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  uid uuid := public.exigir_acesso();
  v_novo text := coalesce(trim(p_desenho), '');
  v_antigo text;
  c public.flashcards%rowtype;
begin
  if v_novo <> '' and v_novo !~ ('^' || uid::text || '/[A-Za-z0-9_-]{1,60}\.(webp|png)$') then
    raise exception 'Desenho inválido.';
  end if;
  select desenho into v_antigo from public.flashcards where id = p_id and user_id = uid for update;
  if not found then raise exception 'Card não encontrado.'; end if;
  if v_novo <> '' and v_novo is distinct from v_antigo and not public.eh_premium() then
    raise exception 'Desenho nos flashcards faz parte do Premium.';
  end if;
  update public.flashcards set desenho = v_novo, atualizado_em = now()
   where id = p_id and user_id = uid
  returning * into c;
  return jsonb_build_object('status', 'sucesso', 'card', public.card_json(c),
                            'antigo', case when v_antigo is distinct from v_novo then coalesce(v_antigo, '') else '' end);
end $$;

create or replace function public.definir_imagens_flashcard(p_id bigint, p_imagens text[]) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  uid uuid := public.exigir_acesso();
  v_novas text[] := coalesce(p_imagens, '{}');
  v_antigas text[];
  v_outras int;
  c public.flashcards%rowtype;
begin
  if cardinality(v_novas) > 4 then raise exception 'Máximo de 4 imagens por card.'; end if;
  if exists (select 1 from unnest(v_novas) i
              where i is null or i !~ ('^' || uid::text || '/[A-Za-z0-9_-]{1,60}\.(webp|jpg|png)$')) then
    raise exception 'Imagem inválida.';
  end if;
  if (select count(distinct i) from unnest(v_novas) i) <> cardinality(v_novas) then
    raise exception 'Imagem repetida no card.';
  end if;
  perform pg_advisory_xact_lock(hashtext(uid::text));
  select imagens into v_antigas from public.flashcards where id = p_id and user_id = uid for update;
  if not found then raise exception 'Card não encontrado.'; end if;
  if not (v_novas <@ v_antigas) and not public.eh_premium() then
    raise exception 'Imagens nos flashcards fazem parte do Premium.';
  end if;
  select coalesce(sum(cardinality(imagens)), 0) into v_outras
    from public.flashcards where user_id = uid and id <> p_id;
  if cardinality(v_novas) > cardinality(v_antigas) and v_outras + cardinality(v_novas) > 300 then
    raise exception 'Limite de 300 imagens atingido. Tire as imagens de cards que você já domina.';
  end if;
  update public.flashcards set imagens = v_novas, atualizado_em = now()
   where id = p_id and user_id = uid
  returning * into c;
  return jsonb_build_object('status', 'sucesso', 'card', public.card_json(c),
    'removidas', coalesce((select jsonb_agg(i) from unnest(v_antigas) i where i <> all (v_novas)), '[]'::jsonb));
end $$;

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
    perform pg_advisory_xact_lock(hashtext(uid::text));
    if (select count(*) from public.editais_alunos where user_id = uid) >= 5 then
      raise exception 'Limite de 5 editais próprios. Exclua um para montar outro.';
    end if;
    if not public.eh_premium() and exists (select 1 from public.editais_alunos where user_id = uid) then
      raise exception 'O plano grátis permite 1 edital próprio. Exclua o atual ou passe para o Premium.';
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

-- 6. Pastas de imagens: enviar arquivo novo é do premium; ler e apagar os próprios continua livre
drop policy if exists desenhos_gravar on storage.objects;
drop policy if exists desenhos_trocar on storage.objects;
drop policy if exists imagens_cards_gravar on storage.objects;
create policy desenhos_gravar on storage.objects for insert to authenticated
  with check (bucket_id = 'desenhos' and (storage.foldername(name))[1] = (select auth.uid())::text and (select public.eh_premium()));
create policy desenhos_trocar on storage.objects for update to authenticated
  using (bucket_id = 'desenhos' and (storage.foldername(name))[1] = (select auth.uid())::text and (select public.eh_premium()))
  with check (bucket_id = 'desenhos' and (storage.foldername(name))[1] = (select auth.uid())::text and (select public.eh_premium()));
create policy imagens_cards_gravar on storage.objects for insert to authenticated
  with check (bucket_id = 'imagens-cards' and (storage.foldername(name))[1] = (select auth.uid())::text and (select public.eh_premium()));

-- 7. Métricas diárias com a mesma conta de vagas
create or replace function public.registrar_metricas() returns void
language plpgsql security definer set search_path = '' as $$
declare
  hoje date := public.hoje_br();
  lim7 date := public.hoje_br() - 6;
begin
  insert into public.metricas_diarias as m values (
    hoje,
    (select count(*) from public.perfis),
    (select count(*) from public.perfis where (cadastro_em at time zone 'America/Sao_Paulo')::date = hoje),
    (select count(*) from public.perfis where ultimo_acesso = hoje),
    (select count(*) from public.perfis where ultimo_acesso >= lim7),
    (select count(distinct user_id) from public.lancamentos where (criado_em at time zone 'America/Sao_Paulo')::date = hoje),
    (select count(distinct user_id) from public.lancamentos where (criado_em at time zone 'America/Sao_Paulo')::date >= lim7),
    (select count(*) from public.lancamentos where (criado_em at time zone 'America/Sao_Paulo')::date = hoje),
    (select coalesce(sum(questoes), 0) from public.lancamentos where (criado_em at time zone 'America/Sao_Paulo')::date = hoje),
    public.vagas_restantes()
  )
  on conflict (data) do update set
    total_usuarios = excluded.total_usuarios, novos_cadastros = excluded.novos_cadastros,
    acessaram_hoje = excluded.acessaram_hoje, ativos_7d = excluded.ativos_7d,
    estudaram_hoje = excluded.estudaram_hoje, estudaram_7d = excluded.estudaram_7d,
    lancamentos_hoje = excluded.lancamentos_hoje, questoes_hoje = excluded.questoes_hoje,
    vagas_fundador = excluded.vagas_fundador;
end $$;

-- ===== Fase 12: Mural dos alunos (ver fase12_mural.sql) =====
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

-- ===== Fase 13: notícias no Mural (ver fase13_noticias_mural.sql) =====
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

-- ===== Fase 14: dúvidas no Mural (ver fase14_duvidas_mural.sql) =====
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
