# Migração para o Supabase

Decisões tomadas em 20/11/2026:

- **Senhas:** migração transparente. O aluno entra com a senha de sempre e não percebe a troca.
- **Plano:** Free para começar. Sobe para o Pro quando houver alunos pagantes.
- **Domínio próprio:** fica para depois. O site continua no GitHub Pages.
- **Virada:** a data será marcada quando tudo estiver testado em paralelo.

## Do Google Sheets para o Supabase

| Hoje (planilha / Code.gs)                      | No Supabase                                                      |
|------------------------------------------------|------------------------------------------------------------------|
| Aba **Usuarios** (e-mail, senha, codinome…)    | Login no **Supabase Auth** e dados do aluno na tabela `perfis`   |
| Senha `h1$salt$hash`                           | Tabela `legado_senhas`, apagada no 1º login de cada aluno        |
| Linha com e-mail liberado e sem senha          | Tabela `acessos_liberados`                                       |
| Coluna Z (escudos, em JSON)                    | Tabela `escudos` (uma linha por escudo)                          |
| Aba **Base_Dashboard**                         | Tabela `lancamentos` (colunas K/L calculadas sozinhas)           |
| Aba **Base_Editais**                           | Tabela `editais_base` (você edita pelo Table Editor, como planilha) |
| Aba **Pedidos_Editais**                        | Tabela `pedidos_editais`                                         |
| Aba **Lista_Espera**                           | Tabela `lista_espera`                                            |
| Aba **Metricas** e gatilho das 23h             | Tabela `metricas_diarias`, agendada pelo `pg_cron`               |
| Ações do `doPost` e do `doGet`                 | Funções SQL (RPC) com os mesmos nomes de regra e as mesmas mensagens |
| `LockService` (trava)                          | Trava por aluno no próprio banco (`pg_advisory_xact_lock`)       |
| `CacheService`                                 | Não é necessário: o banco responde direto                        |
| Radar de Editais (RSS)                         | Edge Function `radar` (fase 2)                                   |

**Segurança.**
- Cada aluno só lê o que é dele (RLS).
- Rankings e comparativos saem por funções que nunca mostram e-mails.
- Campos sensíveis (`expira_em`, `is_admin`, escudos) não podem ser alterados pelo aplicativo, só pelas funções que conferem as regras.

## Fase 1: criar o projeto (você, cerca de 20 minutos)

1. **Criar o projeto.**
   - Entre em <https://supabase.com> e faça login com o GitHub `pqdteng`.
   - Clique em **New project** e preencha:
     - Nome: `protocolo-controle`
     - Região: **South America (São Paulo)**
     - Plano: **Free**
   - Crie uma **senha do banco** forte e guarde no seu gerenciador de senhas. Não mande essa senha para ninguém, nem para mim.
2. **Criar o banco.** Vá em **SQL Editor → New query**, cole o conteúdo de `supabase/schema.sql` e clique em **Run**. Deve aparecer *Success. No rows returned*.
3. **Testar as regras.** Abra outra query, cole `supabase/teste_cenarios.sql` e clique em **Run**.
   - O resultado esperado é **TODOS OS CENÁRIOS PASSARAM**.
   - O teste desfaz tudo no fim: nenhum dado fica no banco.
   - Se aparecer `FALHOU: …`, me mande um print.
4. **Configurar o login** em **Authentication → Sign In / Providers → Email**:
   - deixe **Enable Email provider** ligado;
   - desligue **Confirm email** por enquanto. Hoje a plataforma também não confirma e-mail. Ligamos quando o SMTP próprio estiver pronto (item 7).
5. **Endereço do site.** Em **Authentication → URL Configuration**, coloque em **Site URL** o endereço do site no GitHub Pages.
6. **Agendar as métricas diárias.**
   - Em **Database → Extensions**, ligue o `pg_cron`.
   - No SQL Editor, rode:
     ```sql
     select cron.schedule('metricas-diarias', '0 2 * * *', 'select public.registrar_metricas()');
     ```
     O horário é 02h UTC, que equivale a 23h de Brasília.
7. **E-mail de recuperação de senha.**
   - O e-mail padrão do Supabase só envia para os membros do projeto e tem limite muito baixo.
   - Crie uma conta grátis no **Resend** (<https://resend.com>, 3.000 e-mails por mês) ou no **Brevo**.
   - Depois preencha os dados em **Authentication → Emails → SMTP Settings**. Posso guiar esse passo.
8. **Me envie** o que fica em **Project Settings → API**:
   - a **Project URL**;
   - a chave **anon / publishable**. Ela é pública por natureza e vai no `index.html`; a proteção vem das regras do banco.
   - **Nunca** me envie a `service_role` / `secret key`. Ela só vai nas Propriedades do script do Apps Script, colada por você.

## Fase 2: código de transição (pronto; os passos abaixo são seus)

O código já está no repositório:

- [`fase2.sql`](fase2.sql): pequenos ajustes no banco já criado.
- [`functions/login-legado`](functions/login-legado/index.ts): login com a senha da planilha. Confere o hash antigo e passa a senha para o Supabase Auth.
- [`functions/radar`](functions/radar/index.ts): Radar de Editais (RSS) fora do Apps Script.
- [`../apps-script/MigrarSupabase.gs`](../apps-script/MigrarSupabase.gs): cópia da planilha para o Supabase. **Só histórico: não recolocar no Apps Script nem rodar.** Apagaria os lançamentos atuais.
- Adaptador no `index.html`:
  - com `?backend=supabase`, o navegador passa a usar o banco novo;
  - aparece o selo verde **SUPABASE · TESTE** no canto da tela;
  - `?backend=sheets` volta ao normal;
  - sem o parâmetro, nada muda para os alunos.

### Passo a passo

1. **Ajuste do banco:** no SQL Editor, rode `supabase/fase2.sql`. Deve aparecer *Fase 2 aplicada*.
2. **Função `login-legado`:**
   1. Vá em **Edge Functions → Deploy a new function → Via Editor**.
   2. Dê o nome `login-legado` e cole o conteúdo de `supabase/functions/login-legado/index.ts`.
   3. Clique em **Deploy**.
   4. Na aba **Details** da função, **desligue** "Verify JWT with legacy secret" (ou "Enforce JWT verification"). O aluno ainda não está logado quando chama essa função.
3. **Função `radar`:**
   1. Repita o caminho do item 2 com o nome `radar`, colando `supabase/functions/radar/index.ts`.
   2. Aqui a verificação de JWT fica **ligada**.
4. **Cópia da planilha:**
   1. Abra o Apps Script da planilha e clique em **+ → Script**.
   2. Dê o nome `MigrarSupabase` e cole `apps-script/MigrarSupabase.gs`.
   3. Em **Configurações do projeto → Propriedades do script**, adicione:
      - `SUPABASE_URL` = `https://nydspkbnbahclgkjfotc.supabase.co`
      - `SUPABASE_SECRET` = a chave **secreta**. Fica em Supabase → Project Settings → API Keys, em *Secret keys* (`sb_secret_…`) ou na `service_role` antiga. Ela fica só aqui; não mande para ninguém.
   4. Selecione `migrarParaSupabase` e clique em **▶ Executar**. O Google vai pedir autorização para conectar a um serviço externo.
   5. No **Registro de execução** aparece um resumo. Ele tem só contagens, sem dados pessoais. Me mande esse resumo.
   - Não é preciso publicar nova versão do Web App: a cópia roda pelo editor.
5. **Ensaio:** quando o `index.html` novo estiver no GitHub, abra o site com `?backend=supabase` no fim do endereço e entre com o seu e-mail e a senha de sempre.

### E-mail de recuperação de senha (antes da virada)

A tela "Esqueci minha senha" continua pedindo um **código de 6 dígitos**. Para isso:

- Configure o SMTP próprio (Fase 1, item 7).
- Em **Authentication → Emails → Templates → Reset password**, troque o texto por algo como:
  > Seu código para redefinir a senha do Protocolo Controle é: **{{ .Token }}**
  > Ele vale por 1 hora. Se não foi você que pediu, ignore esta mensagem.

## Fase 3: ensaio (nós dois)

- Copiar os dados reais, entrar com a sua conta em `?backend=supabase` e conferir painel, ranking, lançamento, escudos, edital e pedidos.
- Comparar os totais da planilha com os do Supabase.

## Fase 4: virada (domingo, 22/11/2026, às 21h)

A versão da virada (v29-92) já está pronta na branch `virada-supabase`, testada e ainda não publicada. Com ela:
- sem nenhum parâmetro, todos passam a usar o Supabase;
- `?backend=sheets` vira o **plano B**: aparece o selo amarelo "PLANILHA · PLANO B", e um clique volta ao padrão;
- quem estava logado pela planilha cai na tela de login uma vez e entra com a mesma senha.

### Roteiro
1. **20h30 — aviso aos alunos.**
   > Hoje às 21h a plataforma fica em manutenção por uns 30 minutos (troca de servidor). Depois é só entrar com o mesmo e-mail e senha de sempre.
2. **21h00 — você:** no Apps Script, rode `migrarParaSupabase` (última cópia) e me mande o resumo.
3. **Eu:** confiro o resumo, junto a branch `virada-supabase` na `main` e publico a v29-92 (o GitHub Pages leva 1–2 minutos).
4. **Você:**
   - abra o site **sem** parâmetro e use Ctrl + F5;
   - entre com a sua senha e confira o painel;
   - faça um lançamento de teste e apague-o com "retificar".
5. **Depois da virada:**
   - **Não rode mais `migrarParaSupabase`.** Ele apagaria no Supabase os lançamentos feitos depois da virada.
   - No Apps Script, em **Acionadores** (ícone de relógio), exclua o `registrarMetricasDiarias`. As métricas passam a ser gravadas pelo `pg_cron` no Supabase (Fase 1, item 6).
   - Rode `backupSupabase` uma vez (▶) para autorizar o acesso ao Drive e depois `instalarBackupSemanal` uma vez.
   - A planilha continua no Drive, intacta, como registro de tudo até a virada.

### Se algo der errado
- **Um aluno com problema:** ele usa `?backend=sheets` enquanto investigamos.
- **Problema geral:** eu publico de novo a v29-91, e todos voltam para a planilha. O que foi lançado no Supabase nesse meio-tempo fica guardado lá.

## Backup semanal (Supabase → Google Drive)

O arquivo [`apps-script/BackupSupabase.gs`](../apps-script/BackupSupabase.gs) roda toda segunda-feira, por volta das 3h, e cria na pasta **Backups Protocolo Controle** do seu Drive:
- `backup_AAAA-MM-DD.json`: cópia completa e exata, que é o arquivo que serve para restaurar;
- a planilha **Backup Protocolo Controle AAAA-MM-DD**: uma aba por tabela, para consulta.

Backups com mais de 8 semanas vão para a lixeira do Drive. As senhas antigas não entram no backup.

**Para instalar:**
1. No Apps Script, clique em **+ → Script**, dê o nome `BackupSupabase` e cole o conteúdo do arquivo.
2. Rode `backupSupabase` (▶) e autorize o acesso ao Drive.
3. Rode `instalarBackupSemanal` uma vez.

## Pendências que continuam com você

- A importação de CSV marca tudo como consolidado (fase 4). O comportamento foi mantido igual; decidir se muda.
- No plano Free não há backup automático. Antes de ter alunos pagantes, passar ao Pro ou agendar uma exportação semanal.

## Fase 3: Flashcards (v29-94)

1. No **SQL Editor**, rode `supabase/fase3_flashcards.sql`. Deve aparecer *Flashcards instalados*.
2. Rode `supabase/teste_flashcards.sql`. O resultado esperado é **FLASHCARDS OK**, e nada fica gravado.
3. Só depois disso a versão nova do site é publicada.
4. No Apps Script, atualize o `BackupSupabase.gs` com a versão do repositório, que inclui as tabelas `flashcards` e `revisoes_flashcards` no backup.

## Fase 4: Biblioteca de assuntos (links do TEC reaproveitados)

1. SQL Editor → cole `fase4_biblioteca.sql` → Run ("Run without RLS" se perguntar).
   Deve terminar com **BIBLIOTECA OK** e os números da biblioteca. Se aparecer "ABORTADO", nada foi gravado: mande a mensagem.
2. Cole `teste_biblioteca.sql` → Run. Deve terminar com **BIBLIOTECA TESTES OK** (tudo é desfeito).
3. No Apps Script, atualize o `BackupSupabase.gs` (agora inclui as tabelas da biblioteca).
4. Use `revisao_biblioteca.sql` quando quiser ver: assuntos sem link (por prioridade), exceções, duplicados e bancas.

Como cadastrar a partir de agora:
- **Edital novo:** continue inserindo as linhas em `editais_base` como sempre. Cada linha se liga sozinha ao assunto da biblioteca;
  se você colar um link e aquele assunto ainda não tiver link para a banca, ele vai para a biblioteca.
- **Trocar o link de um assunto em todos os editais:** Table Editor → `assuntos_links` → edite o `link`.
- **Link que vale para qualquer banca:** linha em `assuntos_links` com `banca` vazia.
- **Banca escrita de outro jeito** (ex.: "CESPE/UnB"): cadastre em `bancas_apelidos` (apelido sem acento, minúsculo → banca).

## Fase 5: Tela da biblioteca (v29-96)

1. SQL Editor → `fase5_biblioteca_admin.sql` → Run. Deve terminar com **BIBLIOTECA ADMIN OK**.
2. `teste_biblioteca_admin.sql` → Run. Deve terminar com **BIBLIOTECA ADMIN TESTES OK** (tudo é desfeito).
3. Na plataforma (logado como admin), o botão 📖 no topo, ao lado do sino, abre a **Biblioteca de assuntos**:
   - **Assuntos:** filtro "Faltando link" mostra primeiro os assuntos usados em mais editais; cole o link por banca e clique em Salvar.
   - **Possíveis duplicados:** marque os que são a mesma matéria escrita de outro jeito e clique em Juntar.

## Fase 6: Cronograma Semanal (v29-98)

1. SQL Editor → `fase6_cronograma.sql` → Run. Deve terminar com **CRONOGRAMA OK**.
2. `teste_cronograma.sql` → Run. Deve terminar com **CRONOGRAMA TESTES OK** (tudo é desfeito).
3. Só depois disso a versão nova do site é publicada.
4. No Apps Script, atualize o `BackupSupabase.gs` (agora inclui `metas_cronograma` e `assuntos_apelidos`).

## Fase 7: Assuntos de até 500 caracteres (v29-99)

1. SQL Editor: rode fase7_assuntos_longos.sql. Deve terminar com **ASSUNTOS LONGOS OK**. Se aparecer ABORTADO, nada foi gravado.
2. Rode teste_assuntos_longos.sql. Deve terminar com **ASSUNTOS LONGOS TESTES OK** (tudo é desfeito).
3. Depois publique a versão nova do site (campos de assunto de flashcards e metas aceitam 500).

## Fase 8: Desenhos nos flashcards (v29-102)

1. SQL Editor: rode fase8_desenhos.sql. Deve terminar com **DESENHOS OK** (pasta_desenhos = 1, regras = 4).
2. Rode teste_desenhos.sql. Deve terminar com **DESENHOS TESTES OK** (tudo é desfeito).
3. Depois publique a versão nova do site. Antes do SQL, o botão de desenhar aparece, mas salvar o desenho dá erro.

## Fase 9: Editais montados pelos alunos (v29-104)

1. SQL Editor: rode fase9_editais_alunos.sql. Deve terminar com **EDITAIS DOS ALUNOS OK** (tabelas = 2).
2. Rode teste_editais_alunos.sql. Deve terminar com **EDITAIS DOS ALUNOS TESTES OK** (tudo é desfeito).
3. Depois publique a versão nova do site. Sem o SQL, a seção "Meus editais" fica vazia e salvar dá erro; o resto da plataforma funciona.

## Fase 10: Imagens nos flashcards (v29-107)

1. Rodar `fase10_imagens_cards.sql` no SQL Editor. Esperado: `IMAGENS DOS CARDS OK`, 1 pasta e 3 regras.
2. Rodar `teste_imagens_cards.sql`. Esperado: `IMAGENS DOS CARDS TESTES OK` (tudo é desfeito no fim).
3. Só depois publicar o `index.html` da v29-107.

Pasta privada `imagens-cards`: 200 KB por imagem, 4 por card, 300 por aluno (até cerca de 60 MB por aluno).

## Fase 11: Plano grátis (v29-109)

1. Rodar primeiro `teste_plano_gratis.sql`: é um ensaio completo, que aplica a mudança, confere e desfaz tudo. Esperado: `PLANO GRATIS TESTES OK`.
2. Rodar `fase11_plano_gratis.sql`. Esperado: `PLANO GRATIS OK`, com a contagem de contas premium e grátis.
3. Só depois publicar o `index.html` da v29-109.

Quem tem validade vazia ou futura é premium. Validade vencida = plano grátis (a conta não é mais bloqueada).
Para dar premium a alguém: em `perfis`, mudar `expira_em` para a data final. Limite de cards do grátis: função `limite_cards_gratis()`.
Se a fase 8 ou a fase 10 for rodada de novo, rodar a fase 11 em seguida (as três definem regras das pastas de imagens).

## Fase 12: Mural dos alunos (v29-111)

1. Rodar primeiro `teste_mural.sql`: é um ensaio completo, que aplica a mudança, confere e desfaz tudo. Esperado: `MURAL TESTES OK`.
2. Rodar `fase12_mural.sql`. Esperado: `MURAL OK`, com 5 tabelas.
3. Só depois publicar o `index.html` da v29-111.

Limites por aluno: 5 publicações e 40 comentários por dia. Com 3 denúncias, a publicação some até a equipe revisar.

## Fase 13: Notícias do Radar no Mural (v29-113)

1. Rodar `teste_noticias_mural.sql` (ensaio, desfaz tudo). Esperado: `NOTICIAS DO MURAL TESTES OK`.
2. Rodar `fase13_noticias_mural.sql`. Esperado: `NOTICIAS DO MURAL OK`.
3. Em **Edge Functions**, abrir `radar`, trocar todo o código por `functions/radar/index.ts` e clicar em **Deploy**. "Verify JWT" continua ligado.
4. Só depois publicar o `index.html` da v29-113.

Quem publica é a função `radar`, uma vez por dia, quando alguém abre a plataforma a partir das 6h. Se a fase 12 for rodada de novo, rodar a 13 em seguida.

## Fase 14: Dúvidas por matéria e aviso de resposta (v29-114)

1. Rodar `teste_duvidas_mural.sql` (ensaio, desfaz tudo). Esperado: `DUVIDAS DO MURAL TESTES OK`.
2. Rodar `fase14_duvidas_mural.sql`. Esperado: `DUVIDAS DO MURAL OK`.
3. Só depois publicar o `index.html` da v29-114.

Se a fase 12 ou a 13 for rodada de novo, rodar a 14 em seguida.

## Fase 15: Importar flashcards do Anki (v29-115)

1. Rodar `teste_importar_anki.sql` (ensaio, desfaz tudo). Esperado: `IMPORTAR DO ANKI TESTES OK`.
2. Rodar `fase15_importar_anki.sql`. Esperado: `IMPORTAR DO ANKI OK`, com a quantidade de cards que já existiam, todos intactos.
3. Só depois publicar o `index.html` da v29-115 **junto com o `anki-leitor.js`** (é ele que lê o arquivo no navegador).

Se a fase 3 for rodada de novo, rodar a 15 em seguida (ela corrige o "Fácil" para não encurtar intervalos acima de 120 dias).

## Fase 16: Certo/Errado na importação do Anki (v29-116)

1. Rodar `teste_anki_certo_errado.sql` (ensaio, desfaz tudo). Esperado: `CERTO E ERRADO DO ANKI TESTES OK`.
2. Rodar `fase16_anki_certo_errado.sql`. Esperado: `CERTO E ERRADO DO ANKI OK`, com os cards existentes intactos.
3. Só depois publicar o `index.html` da v29-116. O `anki-leitor.js` não mudou.

Se a fase 15 for rodada de novo, rodar a 16 em seguida (a 15 volta a gravar tudo como pergunta e resposta).

## Fase 17: sistema antigo desligado e ajustes de segurança (v29-117)

1. Rodar `teste_cadastro_neutro.sql` (ensaio, desfaz tudo). Esperado: `CADASTRO NEUTRO TESTES OK`.
2. Rodar `fase17_cadastro_neutro.sql`. Esperado: `CADASTRO NEUTRO OK`.
3. Logo depois, publicar o `index.html` da v29-117 **junto com a pasta `libs`** (gráficos e ícones).

- O plano B (`?backend=sheets`) não existe mais, e o Web App do Google foi arquivado em 30/12/2026.
- O `BackupSupabase.gs` não depende mais do `MigrarSupabase.gs`.
- Se a fase 11 for rodada de novo, rodar a 17 em seguida.

## Fase 18: privacidade (v29-118)

1. Rodar `teste_privacidade.sql` (ensaio, desfaz tudo). Esperado: `PRIVACIDADE TESTES OK`.
2. Rodar `fase18_privacidade.sql`. Esperado: `PRIVACIDADE OK`.
3. Só depois publicar `index.html`, `privacidade.html` e `termos.html` da v29-118. O e-mail de contato precisa estar preenchido nas duas páginas.

- Mudou o texto de forma importante? Trocar a versão em `termos_versao_atual()`, em `TERMOS_VERSAO` (index.html) e nas duas páginas. Todos os alunos veem o aviso de novo.
- Para a tela de exclusão, o servidor exige a senha digitada há no máximo 10 minutos e as pastas de imagens vazias.

## Fase 19: idade mínima e conta do responsável (v29-118)

1. Rodar `teste_idade.sql` (ensaio, desfaz tudo). Esperado: `IDADE TESTES OK`.
2. Rodar `fase19_idade.sql`. Esperado: `IDADE OK`. O site no ar continua funcionando: quem ainda não informou a data não é afetado.
3. Só depois publicar a v29-118, junto com `privacidade.html` e `termos.html`.

- 16 anos no mínimo. Com 16 ou 17, a conta fica em pausa até um responsável (conta de maior de 18) digitar o código do aluno.
- A pausa é feita em `exigir_acesso()`. Baixar os dados e excluir a conta continuam funcionando.
- O aluno informa a data uma vez. Para corrigir, a pedido por e-mail: `update public.perfis set nascimento = 'AAAA-MM-DD' where email = '...';`
- Menor fica fora do Ranking e não publica, comenta, apoia nem compartilha edital (barrado no banco). Ao fazer 18, a conta vira comum sozinha.

## Fase 20: apagar as senhas antigas da planilha (a partir de 31/01/2027)

1. Rodar `teste_apagar_senhas_antigas.sql` (não apaga nada). Esperado: `SENHAS ANTIGAS TESTE OK`.
2. Rodar `fase20_apagar_senhas_antigas.sql`. Esperado: `SENHAS ANTIGAS APAGADAS OK`. Antes da data, ele se recusa a rodar.

- Não tem volta. As contas e os dados continuam: quem ainda não entrou desde a mudança usa "Esqueci a senha".
- Depois disso, a função `login-legado` pode ser desligada no Supabase, junto com a chamada dela em `index.html`.

## Fase 21: aviso de edital novo (v29-119)

1. Rodar `teste_avisos_edital.sql` (ensaio, desfaz tudo). Esperado: `AVISOS DE EDITAL TESTES OK`.
2. Rodar `fase21_avisos_edital.sql`. Esperado: `AVISOS DE EDITAL OK`. O site no ar continua funcionando.
3. Só depois publicar a v29-119 (`index.html` e `privacidade.html`).

- Mapeado no sininho: escolhe o edital, avisa quem pediu e, se quiser, publica no Mural. O mesmo edital não é publicado duas vezes em 30 dias.
- O apelido só aparece no Mural se o aluno permitiu no pedido, é maior de 18 anos e não está bloqueado.
- Os próximos SQL de edital NÃO devem marcar o pedido como "Mapeado": quem faz isso é o botão.
- Se a fase 13 ou a 14 for rodada de novo, rodar a 21 em seguida.
