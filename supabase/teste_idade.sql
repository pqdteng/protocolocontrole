-- =====================================================================
-- FASE 19: idade mínima de 16 anos e conta do responsável (v29-118)
-- ENSAIO da fase19_idade.sql: não grava nada (termina em rollback).
-- Esperado: IDADE TESTES OK
-- =====================================================================
begin isolation level repeatable read;

-- Foto do que já existe, para conferir no fim que nada mudou
create temp table t_foto on commit drop as
select public.ranking_geral() as ranking, (select count(*) from public.perfis) as contas, (select count(*) from public.lancamentos) as lancamentos,
       (select count(*) from public.flashcards) as cards, (select count(*) from public.mural_posts) as posts;

-- 1. Data de nascimento (vazia para quem já é aluno: o site pergunta uma vez) e ligação com o responsável
alter table public.perfis add column if not exists nascimento date;

create table if not exists public.vinculos_responsavel (
  menor_id       uuid primary key references public.perfis(id) on delete cascade,
  responsavel_id uuid not null references public.perfis(id) on delete cascade,
  ativo          boolean not null default true,       -- false = o responsável pausou a conta
  termos_versao  text not null default '',            -- versão dos Termos em que ele se declarou responsável
  vinculado_em   timestamptz not null default now(),
  check (menor_id <> responsavel_id)
);
create index if not exists vinculos_responsavel_resp on public.vinculos_responsavel (responsavel_id);
create table if not exists public.codigos_responsavel (
  menor_id  uuid primary key references public.perfis(id) on delete cascade,
  codigo    text not null unique,
  expira_em timestamptz not null
);
alter table public.vinculos_responsavel enable row level security;
alter table public.codigos_responsavel  enable row level security;
revoke all on public.vinculos_responsavel, public.codigos_responsavel from anon, authenticated;
grant select, insert, update, delete on public.vinculos_responsavel, public.codigos_responsavel to service_role;

-- 2. Regras de idade
create or replace function public.idade_em_anos(d date) returns int
language sql stable set search_path = '' as $$ select extract(year from age(public.hoje_br()::timestamp, d::timestamp))::int $$;

create or replace function public.eh_menor(p_uid uuid) returns boolean
language sql stable security definer set search_path = '' as $$
  select coalesce((select public.idade_em_anos(p.nascimento) < 18 from public.perfis p where p.id = p_uid), false)
$$;

-- sem_data | ok | menor_16 | aguardando (16 ou 17 sem responsável) | pausada (o responsável pausou) | menor_ok
create or replace function public.situacao_idade(p_uid uuid) returns text
language sql stable security definer set search_path = '' as $$
  select case
    when p.nascimento is null then 'sem_data'
    when public.idade_em_anos(p.nascimento) >= 18 then 'ok'
    when public.idade_em_anos(p.nascimento) < 16 then 'menor_16'
    when v.menor_id is null then 'aguardando'
    when not v.ativo then 'pausada'
    else 'menor_ok' end
  from public.perfis p left join public.vinculos_responsavel v on v.menor_id = p.id where p.id = p_uid
$$;

-- Só confere o login: usada no que a conta em pausa ainda pode fazer (baixar os dados, pedir o código)
create or replace function public.exigir_conta() returns uuid
language plpgsql stable security definer set search_path = '' as $$
declare uid uuid := auth.uid();
begin
  if uid is null then raise exception 'Sessão inválida. Faça login novamente.'; end if;
  if not exists (select 1 from public.perfis p where p.id = uid) then raise exception 'Sessão inválida. Faça login novamente.'; end if;
  return uid;
end $$;

-- Usada por todo o resto da plataforma: agora também barra a conta em pausa
create or replace function public.exigir_acesso() returns uuid
language plpgsql stable security definer set search_path = '' as $$
declare uid uuid := public.exigir_conta();
begin
  if public.situacao_idade(uid) in ('menor_16', 'aguardando', 'pausada') then
    raise exception 'Conta em pausa por causa da idade. Abra a plataforma para ver o que fazer.';
  end if;
  return uid;
end $$;

-- 3. Conta nova: grava o aceite e a data de nascimento informados no cadastro
create or replace function public.registrar_aceite_no_cadastro() returns trigger
language plpgsql security definer set search_path = '' as $$
declare v_meta jsonb; v_nasc date;
begin
  select u.raw_user_meta_data into v_meta from auth.users u where u.id = new.id;
  if v_meta ->> 'termos' = public.termos_versao_atual() then
    new.termos_versao := public.termos_versao_atual();
    new.termos_em := now();
    if v_meta ->> 'nascimento' ~ '^[0-9]{4}-[0-9]{2}-[0-9]{2}$' then
      begin v_nasc := (v_meta ->> 'nascimento')::date; exception when others then v_nasc := null; end;
      if v_nasc between date '1920-01-01' and public.hoje_br() then
        if public.idade_em_anos(v_nasc) < 16 then raise exception 'A idade mínima para usar a plataforma é 16 anos.'; end if;
        new.nascimento := v_nasc;
        if public.idade_em_anos(v_nasc) < 18 then new.fora_ranking := true; end if;
      end if;
    end if;
  end if;
  return new;
end $$;

-- Aluno que já existia e informou ser menor: sai do Ranking, do Mural e dos editais compartilhados
create or replace function public.proteger_menor() returns trigger
language plpgsql security definer set search_path = '' as $$
begin
  if new.nascimento is not null and public.idade_em_anos(new.nascimento) < 18 then
    update public.perfis set fora_ranking = true where id = new.id and not fora_ranking;
    update public.mural_posts set oculto = true, revisado = true, fixado = false where user_id = new.id;
    update public.mural_comentarios set oculto = true, revisado = true where user_id = new.id;
    update public.editais_alunos set compartilhado = false where user_id = new.id and compartilhado;
  end if;
  return null;
end $$;
drop trigger if exists perfis_proteger_menor on public.perfis;
create trigger perfis_proteger_menor after update of nascimento on public.perfis
  for each row when (new.nascimento is distinct from old.nascimento) execute function public.proteger_menor();

-- O menor não publica, não comenta, não apoia e não compartilha edital (denunciar continua liberado)
create or replace function public.barrar_menor() returns trigger
language plpgsql security definer set search_path = '' as $$
begin
  if public.eh_menor(new.user_id) then raise exception 'Recurso disponível só para maiores de 18 anos.'; end if;
  return new;
end $$;
drop trigger if exists mural_posts_menor on public.mural_posts;
create trigger mural_posts_menor before insert on public.mural_posts for each row execute function public.barrar_menor();
drop trigger if exists mural_comentarios_menor on public.mural_comentarios;
create trigger mural_comentarios_menor before insert on public.mural_comentarios for each row execute function public.barrar_menor();
drop trigger if exists mural_apoios_menor on public.mural_apoios;
create trigger mural_apoios_menor before insert on public.mural_apoios for each row execute function public.barrar_menor();
drop trigger if exists editais_alunos_menor on public.editais_alunos;
create trigger editais_alunos_menor before insert or update on public.editais_alunos
  for each row when (new.compartilhado) execute function public.barrar_menor();

create or replace function public.definir_fora_ranking(p_fora boolean) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare uid uuid := public.exigir_acesso();
begin
  if not coalesce(p_fora, false) and public.eh_menor(uid) then raise exception 'Recurso disponível só para maiores de 18 anos.'; end if;
  update public.perfis set fora_ranking = coalesce(p_fora, false) where id = uid;
  return jsonb_build_object('status', 'sucesso', 'fora_ranking', coalesce(p_fora, false));
end $$;

-- 4. Aceite dos Termos, agora com a data de nascimento (informada uma única vez; correção só por e-mail)
drop function if exists public.aceitar_termos(text);
create or replace function public.aceitar_termos(p_versao text, p_nascimento date) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare uid uuid := public.exigir_conta(); v_nasc date;
begin
  if p_versao is distinct from public.termos_versao_atual() then raise exception 'Os Termos foram atualizados. Recarregue a página.'; end if;
  select nascimento into v_nasc from public.perfis where id = uid for update;
  if v_nasc is null then
    if p_nascimento is null or p_nascimento < date '1920-01-01' or p_nascimento > public.hoje_br() - 365 then
      raise exception 'Confira a data de nascimento.';
    end if;
    update public.perfis set nascimento = p_nascimento where id = uid;
    v_nasc := p_nascimento;
  end if;
  if public.idade_em_anos(v_nasc) >= 16 then
    update public.perfis set termos_versao = p_versao, termos_em = now() where id = uid and termos_versao is distinct from p_versao;
  end if;
  return jsonb_build_object('status', 'sucesso', 'situacao', public.situacao_idade(uid));
end $$;

-- 5. Responsável: o aluno gera um código, o responsável digita na conta dele
create or replace function public.gerar_codigo_responsavel() returns jsonb
language plpgsql security definer set search_path = '' as $$
declare uid uuid := public.exigir_conta(); v_cod text;
begin
  if public.situacao_idade(uid) is distinct from 'aguardando' then raise exception 'Esta conta não precisa de código agora.'; end if;
  v_cod := upper(substr(replace(gen_random_uuid()::text, '-', ''), 1, 10));
  insert into public.codigos_responsavel (menor_id, codigo, expira_em) values (uid, v_cod, now() + interval '7 days')
  on conflict (menor_id) do update set codigo = excluded.codigo, expira_em = excluded.expira_em;
  return jsonb_build_object('status', 'sucesso', 'codigo', substr(v_cod, 1, 5) || '-' || substr(v_cod, 6));
end $$;

create or replace function public.vincular_menor(p_codigo text, p_declaro boolean) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  uid uuid := public.exigir_acesso();
  v_cod text := upper(regexp_replace(coalesce(p_codigo, ''), '[^0-9A-Za-z]', '', 'g'));
  v_menor uuid;
begin
  if public.situacao_idade(uid) is distinct from 'ok' then raise exception 'Só uma conta de maior de 18 anos pode ser responsável.'; end if;
  if not coalesce(p_declaro, false) then raise exception 'Marque que você é o responsável legal.'; end if;
  select c.menor_id into v_menor from public.codigos_responsavel c where c.codigo = v_cod and c.expira_em > now() for update;
  if v_menor is null or v_menor = uid or public.situacao_idade(v_menor) is distinct from 'aguardando' then
    raise exception 'Código inválido ou vencido. Peça um novo ao aluno.';
  end if;
  if (select count(*) from public.vinculos_responsavel v where v.responsavel_id = uid) >= 5 then
    raise exception 'Limite de 5 alunos por responsável. Fale com a gente por e-mail.';
  end if;
  insert into public.vinculos_responsavel (menor_id, responsavel_id, termos_versao) values (v_menor, uid, public.termos_versao_atual());
  delete from public.codigos_responsavel where menor_id = v_menor;
  return jsonb_build_object('status', 'sucesso', 'apelido', (select nickname from public.perfis where id = v_menor));
end $$;

create or replace function public.pausar_menor(p_menor uuid, p_ativo boolean) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare uid uuid := public.exigir_acesso();
begin
  update public.vinculos_responsavel set ativo = coalesce(p_ativo, false)
   where menor_id = p_menor and responsavel_id = uid and public.eh_menor(menor_id);
  if not found then raise exception 'Aluno não encontrado entre as contas que você acompanha.'; end if;
  return jsonb_build_object('status', 'sucesso', 'ativo', coalesce(p_ativo, false));
end $$;

-- 6. Situação da conta, com o resumo dos alunos que o responsável acompanha (só enquanto são menores)
create or replace function public.minha_privacidade() returns jsonb
language sql stable security definer set search_path = '' as $$
  select jsonb_build_object('status', 'sucesso', 'fora_ranking', p.fora_ranking, 'termos', p.termos_versao, 'termos_atual', public.termos_versao_atual(),
    'situacao', public.situacao_idade(p.id), 'menor', public.eh_menor(p.id),
    'responsavel', (select r.nickname from public.vinculos_responsavel v join public.perfis r on r.id = v.responsavel_id where v.menor_id = p.id),
    'acompanhados', coalesce((
      select jsonb_agg(jsonb_build_object('id', m.id, 'apelido', m.nickname, 'ativo', v.ativo, 'ultimo_acesso', m.ultimo_acesso,
               'dias', s.dias, 'minutos', s.minutos, 'questoes', s.questoes, 'acertos', s.acertos) order by m.nickname)
        from public.vinculos_responsavel v join public.perfis m on m.id = v.menor_id
        cross join lateral (
          select count(distinct l.data_estudo) as dias, coalesce(sum(l.tempo_min), 0) as minutos, coalesce(sum(l.questoes), 0) as questoes, coalesce(sum(l.acertos), 0) as acertos
            from public.lancamentos l where l.user_id = m.id and l.data_estudo > public.hoje_br() - 7 and l.data_estudo <= public.hoje_br()) s
       where v.responsavel_id = p.id and public.eh_menor(m.id)), '[]'::jsonb))
    from public.perfis p where p.id = auth.uid()
$$;

-- 7. Baixar meus dados: funciona também com a conta em pausa
create or replace function public.meus_dados() returns jsonb
language plpgsql stable security definer set search_path = '' as $$
declare uid uuid := public.exigir_conta();
begin
  return jsonb_build_object(
    'status', 'sucesso', 'gerado_em', now(),
    'perfil', (select to_jsonb(p) - 'id' - 'is_admin' from public.perfis p where p.id = uid),
    'vinculos', coalesce((select jsonb_agg(jsonb_build_object('papel', case when v.menor_id = uid then 'aluno' else 'responsavel' end, 'ativo', v.ativo, 'desde', v.vinculado_em)) from public.vinculos_responsavel v where uid in (v.menor_id, v.responsavel_id)), '[]'),
    'historico', coalesce((select jsonb_agg(to_jsonb(x) - 'user_id' - 'id' order by x.data_estudo, x.id) from public.lancamentos x where x.user_id = uid), '[]'),
    'escudos', coalesce((select jsonb_agg(to_jsonb(x) - 'user_id' - 'id' order by x.id) from public.escudos x where x.user_id = uid), '[]'),
    'cronograma', coalesce((select jsonb_agg(to_jsonb(x) - 'user_id' - 'id' order by x.data, x.id) from public.metas_cronograma x where x.user_id = uid), '[]'),
    'flashcards', coalesce((select jsonb_agg(to_jsonb(x) - 'user_id' - 'origem_chave' - 'importacao_id' order by x.id) from public.flashcards x where x.user_id = uid), '[]'),
    'revisoes_flashcards', coalesce((select jsonb_agg(to_jsonb(x) - 'user_id' - 'id' order by x.id) from public.revisoes_flashcards x where x.user_id = uid), '[]'),
    'editais_proprios', coalesce((select jsonb_agg(to_jsonb(x) - 'user_id' - 'id' order by x.id) from public.editais_alunos x where x.user_id = uid), '[]'),
    'pedidos_de_edital', coalesce((select jsonb_agg(to_jsonb(x) - 'user_id' - 'id' order by x.id) from public.pedidos_editais x where x.user_id = uid), '[]'),
    'mural_publicacoes', coalesce((select jsonb_agg(to_jsonb(x) - 'user_id' order by x.id) from public.mural_posts x where x.user_id = uid), '[]'),
    'mural_comentarios', coalesce((select jsonb_agg(to_jsonb(x) - 'user_id' order by x.id) from public.mural_comentarios x where x.user_id = uid), '[]'),
    'mural_apoios', coalesce((select jsonb_agg(x.post_id order by x.post_id) from public.mural_apoios x where x.user_id = uid), '[]'),
    'denuncias_feitas', coalesce((select jsonb_agg(to_jsonb(x) - 'user_id' - 'id' order by x.id) from public.mural_denuncias x where x.user_id = uid), '[]')
      || coalesce((select jsonb_agg(to_jsonb(x) - 'user_id') from public.denuncias_editais x where x.user_id = uid), '[]'));
end $$;

revoke all on function public.idade_em_anos(date), public.eh_menor(uuid), public.situacao_idade(uuid), public.exigir_conta(),
  public.registrar_aceite_no_cadastro(), public.proteger_menor(), public.barrar_menor() from public, anon, authenticated;
revoke all on function public.exigir_acesso(), public.minha_privacidade(), public.definir_fora_ranking(boolean), public.aceitar_termos(text, date),
  public.gerar_codigo_responsavel(), public.vincular_menor(text, boolean), public.pausar_menor(uuid, boolean), public.meus_dados() from public, anon;
grant execute on function public.exigir_acesso(), public.minha_privacidade(), public.definir_fora_ranking(boolean), public.aceitar_termos(text, date),
  public.gerar_codigo_responsavel(), public.vincular_menor(text, boolean), public.pausar_menor(uuid, boolean), public.meus_dados() to authenticated;

create or replace function public.t_ok(cond boolean, nome text) returns text language plpgsql as $$
begin
  if not coalesce(cond, false) then raise exception 'FALHOU: %', nome; end if;
  return 'ok';
end $$;
create or replace function public.t_erro(sql text, trecho text) returns text language plpgsql as $$
declare msg text;
begin
  begin
    execute sql;
  exception when others then msg := sqlerrm;
  end;
  if msg is null then raise exception 'FALHOU: deveria recusar (%)', trecho; end if;
  if msg not like '%' || trecho || '%' then raise exception 'FALHOU: esperava "%", veio "%"', trecho, msg; end if;
  return 'ok';
end $$;
grant execute on function public.t_ok(boolean, text), public.t_erro(text, text) to anon, authenticated;
grant execute on function public.hoje_br() to authenticated;   -- só para as conferências abaixo

-- velho: aluno antigo, sem data | jovem: aluno antigo com menos de 16 | resp: responsável | m17: cadastro novo com 17 | adulto e intruso: maiores
insert into auth.users (id, email, raw_user_meta_data) values ('00000000-0000-0000-0000-0000000f1901', 'zqvelho@ex.com', jsonb_build_object('nickname', 'ZqVelho'));
insert into auth.users (id, email, raw_user_meta_data) values ('00000000-0000-0000-0000-0000000f1902', 'zqjovem@ex.com', jsonb_build_object('nickname', 'ZqJovem'));
insert into auth.users (id, email, raw_user_meta_data) values ('00000000-0000-0000-0000-0000000f1903', 'zqresp@ex.com', jsonb_build_object('nickname', 'ZqResp', 'termos', '1.0', 'nascimento', to_char(public.hoje_br() - interval '40 years', 'YYYY-MM-DD')));
insert into auth.users (id, email, raw_user_meta_data) values ('00000000-0000-0000-0000-0000000f1904', 'zqmenor@ex.com', jsonb_build_object('nickname', 'ZqMenor', 'termos', '1.0', 'nascimento', to_char(public.hoje_br() - interval '17 years', 'YYYY-MM-DD')));
insert into auth.users (id, email, raw_user_meta_data) values ('00000000-0000-0000-0000-0000000f1905', 'zqadulto@ex.com', jsonb_build_object('nickname', 'ZqAdulto', 'termos', '1.0', 'nascimento', to_char(public.hoje_br() - interval '18 years', 'YYYY-MM-DD')));
insert into auth.users (id, email, raw_user_meta_data) values ('00000000-0000-0000-0000-0000000f1906', 'zqintruso@ex.com', jsonb_build_object('nickname', 'ZqIntruso', 'termos', '1.0', 'nascimento', to_char(public.hoje_br() - interval '30 years', 'YYYY-MM-DD')));

select public.t_erro($q$insert into auth.users (id, email, raw_user_meta_data) values ('00000000-0000-0000-0000-0000000f1999', 'zqx@ex.com',
  jsonb_build_object('nickname', 'ZqXis', 'termos', '1.0', 'nascimento', to_char(public.hoje_br() - interval '16 years' + interval '1 day', 'YYYY-MM-DD')))$q$, '16 anos');

-- Contas da idade: aniversário hoje conta; véspera não
select public.t_ok(public.idade_em_anos((public.hoje_br() - interval '18 years')::date) = 18, '18 anos hoje');
select public.t_ok(public.idade_em_anos((public.hoje_br() - interval '18 years' + interval '1 day')::date) = 17, '18 anos amanhã');
select public.t_ok(public.situacao_idade('00000000-0000-0000-0000-0000000f1901') = 'sem_data' and public.situacao_idade('00000000-0000-0000-0000-0000000f1905') = 'ok' and public.situacao_idade('00000000-0000-0000-0000-0000000f1904') = 'aguardando', 'situações');
select public.t_ok((select fora_ranking from public.perfis where id = '00000000-0000-0000-0000-0000000f1904') and not (select fora_ranking from public.perfis where id = '00000000-0000-0000-0000-0000000f1905'), 'menor já nasce fora do Ranking');

insert into public.lancamentos (user_id, data_estudo, materia, topico, questoes, acertos, tempo_min) values
  ('00000000-0000-0000-0000-0000000f1902', public.hoje_br(), 'Teste', 'A', 1000, 900, 60), ('00000000-0000-0000-0000-0000000f1904', public.hoje_br(), 'Teste', 'A', 50, 40, 90), ('00000000-0000-0000-0000-0000000f1904', public.hoje_br() - 30, 'Teste', 'A', 7, 7, 7);
insert into public.mural_posts (user_id, tipo, texto) values ('00000000-0000-0000-0000-0000000f1902', 'conversa', 'post do jovem'), ('00000000-0000-0000-0000-0000000f1905', 'conversa', 'post do adulto');
insert into public.mural_comentarios (post_id, user_id, texto) select id, '00000000-0000-0000-0000-0000000f1902', 'comentário do jovem' from public.mural_posts where user_id = '00000000-0000-0000-0000-0000000f1905';
insert into public.editais_alunos (user_id, nome, itens, compartilhado) values ('00000000-0000-0000-0000-0000000f1902', 'Edital Zq', '[{"m":"x"}]', true);

-- Visitante sem login não usa nada
set local role anon;
select public.t_erro('select public.gerar_codigo_responsavel()', 'permission denied');
select public.t_erro('select public.minha_privacidade()', 'permission denied');
reset role;

-- Aluno antigo que ainda não informou a data continua usando normalmente
reset role;
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-0000000f1901', true), set_config('request.jwt.claims', '{"sub":"00000000-0000-0000-0000-0000000f1901","role":"authenticated"}', true);
set local role authenticated;
select public.t_ok(public.exigir_acesso() is not null, 'aluno antigo continua com acesso');
select public.t_ok(public.minha_privacidade() ->> 'situacao' = 'sem_data', 'falta a data');
select public.t_erro($q$select public.aceitar_termos('1.0', null)$q$, 'data de nascimento');
select public.t_erro($q$select public.aceitar_termos('1.0', '1900-01-01')$q$, 'data de nascimento');
select public.t_erro($q$select public.aceitar_termos('0.1', '1990-01-01')$q$, 'atualizados');
select public.t_erro($q$select public.vincular_menor('ABCDE-12345', true)$q$, 'maior de 18');
select public.t_ok(public.aceitar_termos('1.0', '1990-01-01') ->> 'situacao' = 'ok', 'adulto aceita');
select public.t_ok(public.aceitar_termos('1.0', '2015-01-01') ->> 'situacao' = 'ok', 'a data não muda depois');
reset role;
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-0000000f1902', true), set_config('request.jwt.claims', '{"sub":"00000000-0000-0000-0000-0000000f1902","role":"authenticated"}', true);
set local role authenticated;
select public.t_ok(public.aceitar_termos('1.0', (public.hoje_br() - interval '15 years')::date) ->> 'situacao' = 'menor_16', 'menos de 16 pausa');
select public.t_erro('select public.exigir_acesso()', 'Conta em pausa');
select public.t_erro('select public.gerar_codigo_responsavel()', 'não precisa');
select public.t_ok(public.meus_dados()::text like '%post do jovem%', 'em pausa ainda baixa os dados');
reset role;
select public.t_ok((select termos_versao = '' and fora_ranking from public.perfis where id = '00000000-0000-0000-0000-0000000f1902') and public.ranking_geral()::text not like '%ZqJovem%', 'saiu do Ranking, sem aceite');
select public.t_ok((select bool_and(oculto) from public.mural_posts where user_id = '00000000-0000-0000-0000-0000000f1902') and (select bool_and(oculto) from public.mural_comentarios where user_id = '00000000-0000-0000-0000-0000000f1902')
  and not (select bool_or(compartilhado) from public.editais_alunos where user_id = '00000000-0000-0000-0000-0000000f1902'), 'saiu do Mural e dos editais da turma');
select public.t_ok((select not oculto from public.mural_posts where user_id = '00000000-0000-0000-0000-0000000f1905'), 'o post do adulto continua no ar');

-- Menor de 17: em pausa até o responsável ligar a conta
create temp table t_cod (codigo text) on commit drop;
grant all on t_cod to authenticated;
reset role;
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-0000000f1904', true), set_config('request.jwt.claims', '{"sub":"00000000-0000-0000-0000-0000000f1904","role":"authenticated"}', true);
set local role authenticated;
select public.t_erro('select public.carregar_painel()', 'Conta em pausa');
insert into t_cod select public.gerar_codigo_responsavel() ->> 'codigo';
select public.t_erro(format('select public.vincular_menor(%L, true)', (select codigo from t_cod)), 'Conta em pausa');
reset role;
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-0000000f1903', true), set_config('request.jwt.claims', '{"sub":"00000000-0000-0000-0000-0000000f1903","role":"authenticated"}', true);
set local role authenticated;
select public.t_erro(format('select public.vincular_menor(%L, false)', (select codigo from t_cod)), 'responsável legal');
select public.t_erro($q$select public.vincular_menor('', true)$q$, 'inválido');
select public.t_erro($q$select public.vincular_menor('00000-00000', true)$q$, 'inválido');
select public.t_ok(public.vincular_menor((select lower(codigo) from t_cod), true) ->> 'apelido' = 'ZqMenor', 'responsável ligado');
select public.t_ok((select x ->> 'questoes' = '50' and x ->> 'minutos' = '90' and x ->> 'dias' = '1' from jsonb_array_elements(public.minha_privacidade() -> 'acompanhados') x), 'resumo de 7 dias');
reset role;
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-0000000f1906', true), set_config('request.jwt.claims', '{"sub":"00000000-0000-0000-0000-0000000f1906","role":"authenticated"}', true);
set local role authenticated;
select public.t_erro(format('select public.vincular_menor(%L, true)', (select codigo from t_cod)), 'inválido');
select public.t_erro($q$select public.pausar_menor('00000000-0000-0000-0000-0000000f1904', false)$q$, 'não encontrado');
select public.t_ok(jsonb_array_length(public.minha_privacidade() -> 'acompanhados') = 0, 'intruso não vê o menor');
reset role;
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-0000000f1904', true), set_config('request.jwt.claims', '{"sub":"00000000-0000-0000-0000-0000000f1904","role":"authenticated"}', true);
set local role authenticated;
select public.t_ok(public.exigir_acesso() is not null and public.minha_privacidade() ->> 'responsavel' = 'ZqResp', 'menor liberado');
select public.t_erro($q$select public.mural_publicar('conversa', 'oi pessoal')$q$, 'maiores de 18');
select public.t_erro(format('select public.mural_comentar(%s, ''oi'')', (public.mural_feed() -> 'posts' -> 0 ->> 'id')), 'maiores de 18');
select public.t_erro(format('select public.mural_apoiar(%s)', (public.mural_feed() -> 'posts' -> 0 ->> 'id')), 'maiores de 18');
select public.t_erro('select public.definir_fora_ranking(false)', 'maiores de 18');
reset role;
select public.t_erro($q$insert into public.editais_alunos (user_id, nome, itens, compartilhado) values ('00000000-0000-0000-0000-0000000f1904', 'Edital Zm', '[{"m":"x"}]', true)$q$, 'maiores de 18');
insert into public.editais_alunos (user_id, nome, itens, compartilhado) values ('00000000-0000-0000-0000-0000000f1904', 'Edital Zm', '[{"m":"x"}]', false);
select public.t_ok(public.ranking_geral()::text not like '%ZqMenor%', 'menor fora do Ranking');
reset role;
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-0000000f1903', true), set_config('request.jwt.claims', '{"sub":"00000000-0000-0000-0000-0000000f1903","role":"authenticated"}', true);
set local role authenticated;
select public.t_ok(public.pausar_menor('00000000-0000-0000-0000-0000000f1904', false) ->> 'ativo' = 'false', 'responsável pausa');
reset role;
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-0000000f1904', true), set_config('request.jwt.claims', '{"sub":"00000000-0000-0000-0000-0000000f1904","role":"authenticated"}', true);
set local role authenticated;
select public.t_ok(public.minha_privacidade() ->> 'situacao' = 'pausada', 'pausada');
select public.t_erro('select public.exigir_acesso()', 'Conta em pausa');
select public.t_erro('select public.gerar_codigo_responsavel()', 'não precisa');
reset role;
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-0000000f1903', true), set_config('request.jwt.claims', '{"sub":"00000000-0000-0000-0000-0000000f1903","role":"authenticated"}', true);
set local role authenticated;
select public.t_ok(public.pausar_menor('00000000-0000-0000-0000-0000000f1904', true) ->> 'ativo' = 'true', 'responsável libera de novo');
reset role;

-- Fez 18: volta a ser uma conta comum e o responsável deixa de ver
update public.perfis set nascimento = (public.hoje_br() - interval '18 years')::date where id = '00000000-0000-0000-0000-0000000f1904';
select public.t_ok(public.situacao_idade('00000000-0000-0000-0000-0000000f1904') = 'ok', 'fez 18');
reset role;
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-0000000f1903', true), set_config('request.jwt.claims', '{"sub":"00000000-0000-0000-0000-0000000f1903","role":"authenticated"}', true);
set local role authenticated;
select public.t_ok(jsonb_array_length(public.minha_privacidade() -> 'acompanhados') = 0, 'responsável deixa de ver');
select public.t_erro($q$select public.pausar_menor('00000000-0000-0000-0000-0000000f1904', false)$q$, 'não encontrado');
reset role;
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-0000000f1905', true), set_config('request.jwt.claims', '{"sub":"00000000-0000-0000-0000-0000000f1905","role":"authenticated"}', true);
set local role authenticated;
select public.t_ok(public.mural_publicar('conversa', 'adulto publica') ->> 'status' = 'sucesso', 'adulto publica');
reset role;

-- O responsável excluiu a conta: a do menor volta a ficar em pausa
update public.perfis set nascimento = (public.hoje_br() - interval '17 years')::date where id = '00000000-0000-0000-0000-0000000f1904';
delete from auth.users where id = '00000000-0000-0000-0000-0000000f1903';
select public.t_ok(public.situacao_idade('00000000-0000-0000-0000-0000000f1904') = 'aguardando', 'sem responsável, volta a aguardar');
delete from auth.users where id in ('00000000-0000-0000-0000-0000000f1901', '00000000-0000-0000-0000-0000000f1902', '00000000-0000-0000-0000-0000000f1904', '00000000-0000-0000-0000-0000000f1905', '00000000-0000-0000-0000-0000000f1906');

do $$ begin
  -- compara as quantidades (empates podem trocar de ordem)
  if (select jsonb_path_query_array(ranking, '$.*[*].q') from t_foto) is distinct from jsonb_path_query_array(public.ranking_geral(), '$.*[*].q') then raise exception 'FALHOU: o Ranking mudou. Nada foi gravado.'; end if;
  if (select (contas, lancamentos, cards, posts) from t_foto) is distinct from
     (select ((select count(*) from public.perfis), (select count(*) from public.lancamentos), (select count(*) from public.flashcards), (select count(*) from public.mural_posts)))
  then raise exception 'FALHOU: alguma contagem mudou. Nada foi gravado.'; end if;
end $$;

select contas, lancamentos, cards, 'IDADE TESTES OK' as resultado from t_foto;
rollback;
