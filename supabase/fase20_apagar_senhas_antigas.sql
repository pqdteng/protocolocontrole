-- =====================================================================
-- FASE 20: apaga as senhas antigas da planilha (embaralhadas) que sobraram em legado_senhas
-- NÃO TEM VOLTA. Contas e dados de estudo não mudam: quem voltar usa "Esqueci a senha".
-- Rodar a partir de 31/01/2027, depois do teste. Esperado: SENHAS ANTIGAS APAGADAS OK
-- =====================================================================
begin;

-- Trava: só funciona a partir de 31/01/2027, para dar tempo de os alunos voltarem
do $$ begin
  if public.hoje_br() < date '2027-01-31' then raise exception 'AINDA NÃO: este SQL só pode rodar a partir de 31/01/2027. Nada foi apagado.'; end if;
end $$;

-- Foto de antes: nada além das senhas antigas pode mudar
create temp table t_foto on commit drop as
select (select count(*) from public.legado_senhas) as senhas,
       (select count(*) from public.legado_senhas s join auth.users u on u.id = s.user_id where u.last_sign_in_at is null) as nunca_entraram,
       (select count(*) from auth.users) as logins, (select count(*) from public.perfis) as contas,
       (select count(*) from public.lancamentos) as lancamentos, (select count(*) from public.flashcards) as cards;

-- Todo aluno com senha antiga precisa ter conta com e-mail, senão o "Esqueci a senha" não funcionaria para ele
do $$ begin
  if exists (select 1 from public.legado_senhas s left join auth.users u on u.id = s.user_id where coalesce(u.email, '') = '') then
    raise exception 'PARADO: há aluno sem e-mail de login. Nada foi apagado.';
  end if;
end $$;

delete from public.legado_senhas;

do $$ begin
  if exists (select 1 from public.legado_senhas) then raise exception 'PARADO: sobrou senha antiga. Nada foi apagado.'; end if;
  if (select (logins, contas, lancamentos, cards) from t_foto) is distinct from
     (select ((select count(*) from auth.users), (select count(*) from public.perfis), (select count(*) from public.lancamentos), (select count(*) from public.flashcards)))
  then raise exception 'PARADO: outra contagem mudou. Nada foi apagado.'; end if;
end $$;

select senhas as senhas_antigas, nunca_entraram, contas, lancamentos, cards, 'SENHAS ANTIGAS APAGADAS OK' as resultado from t_foto;
commit;
