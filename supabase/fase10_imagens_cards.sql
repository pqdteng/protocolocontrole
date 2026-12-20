-- =====================================================================
-- Fase 10 — Imagens nos flashcards (v29-107).
-- Rodar UMA vez no SQL Editor ("Run without RLS" se perguntar). Pode rodar de novo sem problema.
--
--   1. coluna "imagens" no card (lista de caminhos; vazia = sem imagem), até 4 por card
--   2. pasta privada "imagens-cards" no Storage: até 200 KB por imagem, cada aluno só lê e grava a própria
--   3. card_json devolve as imagens; nova função definir_imagens_flashcard (até 300 imagens por aluno)
-- Nada do que já existe nos cards (texto, desenho, revisões) muda.
-- =====================================================================
begin;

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

commit;

select (select count(*) from storage.buckets where id = 'imagens-cards') as pasta_imagens,
       (select count(*) from pg_policies where schemaname = 'storage' and tablename = 'objects' and policyname like 'imagens_cards_%') as regras,
       'IMAGENS DOS CARDS OK' as resultado;
