-- =====================================================================
-- Fase 11 — Plano grátis (v29-109).
-- Rodar DEPOIS do teste_plano_gratis.sql ("Run without RLS" se perguntar). Pode rodar de novo sem problema.
--
-- Nenhuma conta muda de validade e nenhum dado é apagado. Fundador e vitalício continuam com tudo.
-- Quem for cadastrado depois das 100 vagas entra no plano grátis, em vez de ir para a lista de espera.
-- =====================================================================
begin;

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

commit;

select count(*) filter (where expira_em is null or expira_em > now()) as contas_premium,
       count(*) filter (where expira_em <= now()) as contas_gratis,
       public.vagas_restantes() as vagas_fundador,
       (select count(*) from public.lista_espera) as na_lista_de_espera,
       'PLANO GRATIS OK' as resultado
  from public.perfis;
