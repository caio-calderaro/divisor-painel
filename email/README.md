# E-mail próprio (substituto do ActiveCampaign)

Envio pelo **Amazon SES**, dados e lógica no **Supabase**. Fase 1: contatos, listas, tags,
campanhas, envio, rastreamento, descadastro e bounce. Automações e o webhook da Hubla
entram na fase 3.

```
SES  <──  send-worker (a cada minuto, pg_cron)  <──  fila messages  <──  enqueue_campaign()
 │
 └─ SNS ──> ses-events  (entrega, bounce, spam → bloqueia o contato)

e-mail ──> track/o  (abertura)   track/c  (clique → redireciona)
       ──> sair/index.html (página de saída) ──POST──> track/u (descadastro)
       ──> header List-Unsubscribe ──POST──> track/u (botão "descadastrar" do Gmail)

ActiveCampaign API ──> import-ac (a cada minuto até terminar)
```

| Pasta | O que é |
|---|---|
| `supabase/migrations/0001_schema.sql` | Tabelas, fila, `enqueue_campaign`, `claim_messages`, relatório `campaign_report` |
| `supabase/migrations/0002_import_ac.sql` | Importação página a página do AC |
| `supabase/migrations/0003_tracking.sql` | Abertura, clique, descadastro, eventos do SES |
| `supabase/migrations/0004_cron.sql` | Agendamentos (precisa do Vault preenchido antes) |
| `supabase/functions/*` | Edge Functions (Deno) |
| `sair/index.html` | Página de descadastro (GitHub Pages; o Supabase não serve HTML no domínio padrão) |

## Regras iguais às do AC

- Só recebe quem está **ativo em pelo menos uma lista**. Tag sozinha não basta.
- Descadastro, bounce permanente e reclamação de spam bloqueiam o contato para sempre.
- Os modelos aceitam `%FIRSTNAME%`, `%LASTNAME%`, `%EMAIL%` e `%UNSUBSCRIBELINK%`.
  Sem `%UNSUBSCRIBELINK%` no HTML, o rodapé com o link é adicionado sozinho.

## Configuração (uma vez)

### 1. AWS (feito pelo dono da conta)

1. Criar conta na AWS e abrir o SES na região `sa-east-1` (São Paulo) ou `us-east-1`.
2. **Identities → Create identity → Domain**: o domínio de envio, com Easy DKIM.
   Colocar no DNS os 3 CNAMEs de DKIM e um **MAIL FROM** (ex.: `bounce.dominio.com`: MX + TXT de SPF).
3. DMARC no DNS: `_dmarc.dominio.com  TXT  "v=DMARC1; p=none; rua=mailto:dmarc@dominio.com"`.
4. **Request production access** (sair do sandbox): volume esperado, tipo de e-mail
   (marketing para quem se cadastrou), como trata bounce/descadastro (este sistema).
5. **Configuration sets → Create** `principal`, com *Event destination* → SNS, eventos
   Delivery, Bounce, Complaint, Reject. Criar o tópico SNS e uma assinatura HTTPS para
   `https://<ref>.supabase.co/functions/v1/ses-events?key=<SNS_SECRET>` (confirma sozinha).
6. IAM → usuário com permissão só `ses:SendEmail`. Gerar a chave de acesso.

### 2. Supabase: segredos das Edge Functions

Em *Project Settings → Edge Functions → Secrets* (nunca no código ou no chat):

| Nome | Valor |
|---|---|
| `AWS_ACCESS_KEY_ID`, `AWS_SECRET_ACCESS_KEY` | chave do usuário IAM |
| `AWS_REGION` | região do SES |
| `SES_CONFIGURATION_SET` | `principal` |
| `SNS_SECRET` | texto aleatório longo (vai na URL do SNS) |
| `SNS_TOPIC_ARN` | ARN do tópico (opcional, recomendado) |
| `LINK_SECRET` | texto aleatório longo (assina os links) |
| `CRON_SECRET` | texto aleatório longo (o mesmo vai no Vault como `cron_secret`) |
| `TRACK_BASE_URL` | `https://<ref>.supabase.co/functions/v1/track` |
| `UNSUB_PAGE_URL` | `https://caio-calderaro.github.io/divisor-painel/email/sair/` |
| `AC_API_URL`, `AC_API_TOKEN` | AC → Configurações → Desenvolvedor |

Gerar texto aleatório: `openssl rand -base64 32`.

### 3. Deploy

1. Aplicar as migrations 0001 → 0003.
2. Deploy das funções: `send-worker`, `import-ac` e `ses-events` e `track` **sem verificação de JWT**
   (cada uma faz a própria autenticação: segredo do cron, chave do SNS ou assinatura do link).
3. Preencher `TRACK` em `sair/index.html` com a URL do projeto.
4. Vault: `project_url` e `cron_secret`; depois aplicar a 0004.
5. Acompanhar a importação: `select * from import_state;`. Quando `finalize` ficar `done`:
   `select cron.unschedule('email-import-ac');`

## Aquecimento do domínio

Começar só com quem abriu ou clicou recentemente (`"engaged_days": 30` no público) e
subir o teto aos poucos:

```sql
update settings set daily_cap = 2000,  max_per_second = 10;  -- semana 1
update settings set daily_cap = 10000;                       -- semana 2, se bounce < 2% e spam < 0,1%
update settings set daily_cap = 40000;                       -- semana 3
update settings set daily_cap = 150000, max_per_second = 50; -- depois, dentro do limite do SES
update settings set physical_address = 'Empresa · Endereço · CNPJ';
```

Parar tudo na hora: `update settings set paused = true;`

## Criar e enviar uma campanha

```sql
insert into campaigns (name, subject, preheader, from_name, from_email, reply_to, html, audience, status, scheduled_at)
values ('BLACK HUBFI | 01', 'Oi %FIRSTNAME%, é hoje', 'Abre às 20h', 'Caio Calderaro',
        'caio@dominio.com', 'caio@dominio.com', '<html><body>…</body></html>',
        '{"include_lists":[1,2], "exclude_tags":[7], "engaged_days":90}', 'scheduled', '2026-12-10 12:00-03');
-- ou mandar já:  select enqueue_campaign(<id>);

select * from campaign_report order by id desc;
```

Os ids de listas e tags vêm de `select id, name from lists` / `tags` (o nome traz o id do AC entre colchetes).
