-- =====================================================================
-- FASE 17: o cadastro não revela mais se um e-mail já tem conta (v29-117)
-- Rode ANTES o teste_cadastro_neutro.sql. Não mexe em nenhum dado de aluno.
-- Esperado: CADASTRO NEUTRO OK
-- =====================================================================
begin;

-- Conferência antes de criar a conta. Novidade: não consulta mais os e-mails, então a resposta é igual
-- para quem já tem conta e para quem não tem. Quem tem conta continua sem conseguir criar outra (o Supabase recusa).
create or replace function public.preparar_cadastro(p_email text, p_nickname text) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  em text := lower(btrim(coalesce(p_email, '')));
  nick text := public.limpar_nick(p_nickname);
begin
  if em !~ '^[^[:space:]@]+@[^[:space:]@]+\.[^[:space:]@]+$' then
    return jsonb_build_object('status', 'erro', 'mensagem', 'E-mail inválido.');
  end if;
  if char_length(nick) < 3 then
    return jsonb_build_object('status', 'erro', 'mensagem', 'Codinome inválido (mínimo de 3 caracteres, sem símbolos especiais).');
  end if;
  if exists (select 1 from public.perfis p where lower(p.nickname) = lower(nick)) then
    return jsonb_build_object('status', 'erro', 'mensagem', format('O codinome "%s" já está em uso. Escolha outro.', nick));
  end if;
  return jsonb_build_object('status', 'sucesso', 'nickname', nick,
                            'plano', case when public.vagas_restantes() > 0 then 'premium' else 'gratis' end);
end $$;

revoke all on function public.preparar_cadastro(text, text) from public;
grant execute on function public.preparar_cadastro(text, text) to anon, authenticated;

do $$
declare
  v_existente text; v_nick text := 'Zq' || substr(md5(random()::text), 1, 12); v_novo text := 'zq' || md5(random()::text) || '@exemplo.invalid';
begin
  select lower(email) into v_existente from public.perfis order by cadastro_em limit 1;
  if v_existente is null then raise exception 'FALHOU: não há conta para comparar.'; end if;
  if public.preparar_cadastro(v_existente, v_nick) is distinct from public.preparar_cadastro(v_novo, v_nick)
  then raise exception 'FALHOU: a resposta ainda muda para quem já tem conta. Nada foi gravado.'; end if;
  if public.preparar_cadastro(v_novo, v_nick) ->> 'status' is distinct from 'sucesso'
  then raise exception 'FALHOU: um cadastro novo foi recusado. Nada foi gravado.'; end if;
end $$;

select 'CADASTRO NEUTRO OK' as resultado;
commit;
