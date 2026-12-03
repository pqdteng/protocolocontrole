-- =====================================================================
-- Fase 8 — Desenhos nos flashcards (v29-102).
-- Rodar UMA vez no SQL Editor ("Run without RLS" se perguntar). Pode rodar de novo sem problema.
--
--   1. coluna "desenho" no card (o caminho da imagem; vazio = sem desenho)
--   2. pasta privada "desenhos" no Storage: cada aluno só lê e grava a própria pasta (<id do aluno>/...)
--   3. card_json devolve o desenho; nova função definir_desenho_flashcard
-- Nada do que já existe nos cards muda.
-- =====================================================================
begin;

-- 1. Coluna
alter table public.flashcards add column if not exists desenho text not null default '';
do $$
begin
  if not exists (select 1 from pg_constraint where conname = 'flashcards_desenho_check') then
    alter table public.flashcards add constraint flashcards_desenho_check check (char_length(desenho) <= 200);
  end if;
end $$;

-- 2. Pasta privada no Storage (até 1 MB por imagem, só WEBP ou PNG)
insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('desenhos', 'desenhos', false, 1048576, array['image/webp', 'image/png'])
on conflict (id) do update set public = false, file_size_limit = excluded.file_size_limit,
                                allowed_mime_types = excluded.allowed_mime_types;

drop policy if exists desenhos_ler on storage.objects;
drop policy if exists desenhos_gravar on storage.objects;
drop policy if exists desenhos_trocar on storage.objects;
drop policy if exists desenhos_apagar on storage.objects;
create policy desenhos_ler on storage.objects for select to authenticated
  using (bucket_id = 'desenhos' and (storage.foldername(name))[1] = (select auth.uid())::text);
create policy desenhos_gravar on storage.objects for insert to authenticated
  with check (bucket_id = 'desenhos' and (storage.foldername(name))[1] = (select auth.uid())::text);
create policy desenhos_trocar on storage.objects for update to authenticated
  using (bucket_id = 'desenhos' and (storage.foldername(name))[1] = (select auth.uid())::text)
  with check (bucket_id = 'desenhos' and (storage.foldername(name))[1] = (select auth.uid())::text);
create policy desenhos_apagar on storage.objects for delete to authenticated
  using (bucket_id = 'desenhos' and (storage.foldername(name))[1] = (select auth.uid())::text);

-- 3a. O card passa a trazer o desenho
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

-- 3b. Liga (ou tira) o desenho de um card. Devolve o caminho antigo, para a plataforma apagar a imagem velha.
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

select (select count(*) from storage.buckets where id = 'desenhos') as pasta_desenhos,
       (select count(*) from pg_policies where schemaname = 'storage' and tablename = 'objects' and policyname like 'desenhos_%') as regras,
       'DESENHOS OK' as resultado;
commit;
