-- =====================================================================
-- FASE 18: baixar dados, excluir conta, sair do Ranking e aceite dos Termos (v29-118)
-- Rode ANTES o teste_privacidade.sql. Não apaga nem muda dado de aluno.
-- Esperado: PRIVACIDADE OK
-- =====================================================================
begin isolation level repeatable read;

-- Foto do que já existe, para conferir no fim que nada mudou
create temp table t_foto on commit drop as
select public.ranking_geral() as ranking, (select count(*) from public.perfis) as contas, (select count(*) from public.lancamentos) as lancamentos,
       (select count(*) from public.flashcards) as cards, (select count(*) from public.mural_posts) as posts;

-- 1. Novas informações no perfil
alter table public.perfis add column if not exists fora_ranking boolean not null default false;  -- true = não aparece no Ranking
alter table public.perfis add column if not exists termos_versao text not null default '';       -- versão dos Termos que o aluno aceitou
alter table public.perfis add column if not exists termos_em timestamptz;                        -- quando aceitou

-- Deixa a exclusão de cards (e da conta) rápida
create index if not exists revisoes_flashcards_card on public.revisoes_flashcards (card_id);

-- Versão em vigor da Política e dos Termos. Mudou o texto de forma importante? Troque aqui e no site (TERMOS_VERSAO).
create or replace function public.termos_versao_atual() returns text
language sql immutable set search_path = '' as $$ select '1.0' $$;

-- Conta nova: o aceite marcado na tela de cadastro fica gravado com data e hora
create or replace function public.registrar_aceite_no_cadastro() returns trigger
language plpgsql security definer set search_path = '' as $$
begin
  if exists (select 1 from auth.users u where u.id = new.id and u.raw_user_meta_data ->> 'termos' = public.termos_versao_atual()) then
    new.termos_versao := public.termos_versao_atual();
    new.termos_em := now();
  end if;
  return new;
end $$;
drop trigger if exists perfis_aceite on public.perfis;
create trigger perfis_aceite before insert on public.perfis for each row execute function public.registrar_aceite_no_cadastro();

-- 2. Ranking: quem escolheu não aparecer fica de fora
create or replace function public.ranking_geral() returns jsonb
language sql stable security definer set search_path = '' as $$
  with base as (
    select p.nickname as nick, l.data_estudo as d, l.questoes as q, l.acertos as a
      from public.lancamentos l join public.perfis p on p.id = l.user_id
     where not p.fora_ranking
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

-- 3. Situação do aluno, usada ao abrir o painel
create or replace function public.minha_privacidade() returns jsonb
language sql stable security definer set search_path = '' as $$
  select jsonb_build_object('status', 'sucesso', 'fora_ranking', p.fora_ranking, 'termos', p.termos_versao, 'termos_atual', public.termos_versao_atual())
    from public.perfis p where p.id = auth.uid()
$$;

create or replace function public.definir_fora_ranking(p_fora boolean) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare uid uuid := public.exigir_acesso();
begin
  update public.perfis set fora_ranking = coalesce(p_fora, false) where id = uid;
  return jsonb_build_object('status', 'sucesso', 'fora_ranking', coalesce(p_fora, false));
end $$;

create or replace function public.aceitar_termos(p_versao text) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare uid uuid := public.exigir_acesso();
begin
  if p_versao is distinct from public.termos_versao_atual() then raise exception 'Os Termos foram atualizados. Recarregue a página.'; end if;
  update public.perfis set termos_versao = p_versao, termos_em = now() where id = uid and termos_versao is distinct from p_versao;
  return jsonb_build_object('status', 'sucesso');
end $$;

-- 4. Baixar meus dados: tudo o que é do próprio aluno (as imagens o site baixa das pastas privadas dele)
create or replace function public.meus_dados() returns jsonb
language plpgsql stable security definer set search_path = '' as $$
declare uid uuid := public.exigir_acesso();
begin
  return jsonb_build_object(
    'status', 'sucesso', 'gerado_em', now(),
    'perfil', (select to_jsonb(p) - 'id' - 'is_admin' from public.perfis p where p.id = uid),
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

-- 5. Excluir minha conta. Exige senha digitada há no máximo 10 minutos (o servidor confere) e as pastas de imagens já vazias.
-- p_conferir = true só confere se pode excluir, sem apagar nada.
create or replace function public.excluir_minha_conta(p_conferir boolean) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  uid uuid := auth.uid();
  v_email text;
  v_senha_em numeric;
begin
  if uid is null then raise exception 'Sessão inválida. Faça login novamente.'; end if;
  select lower(p.email) into v_email from public.perfis p where p.id = uid;
  if not found then raise exception 'Sessão inválida. Faça login novamente.'; end if;
  if public.eh_admin() then raise exception 'A conta de administrador não pode ser excluída por aqui.'; end if;

  select max((m ->> 'timestamp')::numeric) into v_senha_em
    from jsonb_array_elements(case when jsonb_typeof(auth.jwt() -> 'amr') = 'array' then auth.jwt() -> 'amr' else '[]'::jsonb end) m
   where jsonb_typeof(m) = 'object' and m ->> 'method' = 'password' and m ->> 'timestamp' ~ '^[0-9]{1,12}$';
  if v_senha_em is null or v_senha_em < extract(epoch from now()) - 600 then
    raise exception 'Por segurança, digite a sua senha de novo.';
  end if;
  if coalesce(p_conferir, true) then return jsonb_build_object('status', 'sucesso', 'excluida', false); end if;

  if exists (select 1 from storage.objects o where o.bucket_id in ('desenhos', 'imagens-cards') and (storage.foldername(o.name))[1] = uid::text) then
    raise exception 'Ainda há imagens para apagar. Tente de novo.';
  end if;
  delete from public.lista_espera where lower(email) = v_email;
  delete from public.acessos_liberados where lower(email) = v_email;
  delete from public.revisoes_flashcards where user_id = uid;
  delete from auth.users where id = uid;   -- leva junto o perfil e tudo o que é ligado a ele
  if exists (select 1 from public.perfis where id = uid) then raise exception 'A conta não foi excluída. Tente de novo.'; end if;
  return jsonb_build_object('status', 'sucesso', 'excluida', true);
end $$;

revoke all on function public.termos_versao_atual(), public.registrar_aceite_no_cadastro(), public.ranking_geral() from public, anon, authenticated;
revoke all on function public.minha_privacidade(), public.definir_fora_ranking(boolean), public.aceitar_termos(text),
  public.meus_dados(), public.excluir_minha_conta(boolean) from public, anon;
grant execute on function public.minha_privacidade(), public.definir_fora_ranking(boolean), public.aceitar_termos(text),
  public.meus_dados(), public.excluir_minha_conta(boolean) to authenticated;

do $$ begin
  -- compara as quantidades (empates podem trocar de ordem)
  if (select jsonb_path_query_array(ranking, '$.*[*].q') from t_foto) is distinct from jsonb_path_query_array(public.ranking_geral(), '$.*[*].q') then raise exception 'ABORTADO: o Ranking mudou. Nada foi gravado.'; end if;
end $$;

do $$ begin
  if (select (contas, lancamentos, cards, posts) from t_foto) is distinct from
     (select ((select count(*) from public.perfis), (select count(*) from public.lancamentos), (select count(*) from public.flashcards), (select count(*) from public.mural_posts)))
  then raise exception 'ABORTADO: alguma contagem mudou. Nada foi gravado.'; end if;
end $$;

select contas, lancamentos, cards, 'PRIVACIDADE OK' as resultado from t_foto;
commit;
