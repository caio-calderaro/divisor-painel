-- Sistema de e-mail próprio (substitui o ActiveCampaign nas funções de e-mail).
-- Tudo no schema public com RLS ligado e SEM policies: só o service role
-- (Edge Functions e painel admin) lê e escreve. Nada fica exposto pela chave pública.

create extension if not exists citext;

-- ---------------------------------------------------------------- contatos
create table contacts (
  id              bigserial primary key,
  email           citext not null unique,
  first_name      text,
  last_name       text,
  phone           text,
  -- active: pode receber | unsubscribed: pediu para sair | bounced: bounce permanente
  -- complained: marcou como spam. Só 'active' recebe qualquer envio.
  status          text not null default 'active'
                  check (status in ('active','unsubscribed','bounced','complained')),
  status_at       timestamptz,
  ac_id           bigint,                 -- id do contato no ActiveCampaign (importação)
  last_open_at    timestamptz,
  last_click_at   timestamptz,
  created_at      timestamptz not null default now(),
  updated_at      timestamptz not null default now()
);
create index contacts_status_idx on contacts (status);
create index contacts_ac_idx on contacts (ac_id);
create index contacts_engaged_idx on contacts (greatest(last_open_at, last_click_at));

create table lists (
  id         bigserial primary key,
  name       text not null unique,
  ac_id      bigint unique,
  created_at timestamptz not null default now()
);

create table contact_lists (
  contact_id bigint not null references contacts(id) on delete cascade,
  list_id    bigint not null references lists(id) on delete cascade,
  status     text not null default 'active' check (status in ('active','unsubscribed')),
  created_at timestamptz not null default now(),
  primary key (contact_id, list_id)
);
create index contact_lists_list_idx on contact_lists (list_id, status);

create table tags (
  id         bigserial primary key,
  name       text not null unique,
  ac_id      bigint unique,
  created_at timestamptz not null default now()
);

create table contact_tags (
  contact_id bigint not null references contacts(id) on delete cascade,
  tag_id     bigint not null references tags(id) on delete cascade,
  created_at timestamptz not null default now(),
  primary key (contact_id, tag_id)
);
create index contact_tags_tag_idx on contact_tags (tag_id);

-- ---------------------------------------------------------------- campanhas
create table campaigns (
  id           bigserial primary key,
  name         text not null,
  subject      text not null,
  preheader    text,
  from_name    text not null,
  from_email   text not null,
  reply_to     text,
  html         text not null,
  text_body    text,
  -- {"include_lists":[ids], "include_tags":[ids], "exclude_lists":[ids], "exclude_tags":[ids],
  --  "engaged_days": 90}  -> engaged_days opcional: só quem abriu/clicou nos últimos N dias
  audience     jsonb not null default '{}'::jsonb,
  status       text not null default 'draft'
               check (status in ('draft','scheduled','queued','sending','sent','cancelled')),
  scheduled_at timestamptz,
  queued_at    timestamptz,
  finished_at  timestamptz,
  created_at   timestamptz not null default now()
);

-- Uma linha por destinatário de cada campanha (ou e-mail de automação, na fase 3).
create table messages (
  id             uuid primary key default gen_random_uuid(),
  campaign_id    bigint references campaigns(id) on delete cascade,
  contact_id     bigint not null references contacts(id) on delete cascade,
  email          citext not null,
  status         text not null default 'queued'
                 check (status in ('queued','sending','sent','failed','skipped')),
  attempts       int not null default 0,
  ses_message_id text unique,
  error          text,
  queued_at      timestamptz not null default now(),
  sent_at        timestamptz,
  delivered_at   timestamptz,
  opened_at      timestamptz,   -- primeira abertura
  clicked_at     timestamptz,   -- primeiro clique
  bounced_at     timestamptz,
  complained_at  timestamptz,
  unique (campaign_id, contact_id)
);
create index messages_queue_idx on messages (queued_at) where status = 'queued';
create index messages_campaign_idx on messages (campaign_id, status);
create index messages_sent_idx on messages (sent_at);

create table events (
  id          bigserial primary key,
  message_id  uuid references messages(id) on delete set null,
  contact_id  bigint references contacts(id) on delete cascade,
  type        text not null check (type in
              ('delivery','open','click','bounce','complaint','unsubscribe','reject')),
  url         text,
  detail      jsonb,
  created_at  timestamptz not null default now()
);
create index events_message_idx on events (message_id);
create index events_type_time_idx on events (type, created_at);

-- ---------------------------------------------------------------- configuração
-- Uma linha só. O ritmo de envio sobe aos poucos durante o aquecimento do domínio.
create table settings (
  id               int primary key default 1 check (id = 1),
  max_per_second   int not null default 10,      -- respeitar o "max send rate" do SES
  daily_cap        int not null default 2000,     -- teto diário (aquecimento)
  batch_size       int not null default 400,      -- quantos o worker pega por rodada
  paused           boolean not null default false,
  physical_address text not null default '',     -- endereço no rodapé (exigência legal)
  updated_at       timestamptz not null default now()
);
insert into settings (id) values (1);

-- Estado da importação do ActiveCampaign (retomável em pedaços).
create table import_state (
  step       text primary key,      -- 'lists' | 'tags' | 'contacts' | 'contact_lists' | 'contact_tags'
  cursor     text,
  done       boolean not null default false,
  rows       bigint not null default 0,
  updated_at timestamptz not null default now()
);

alter table contacts      enable row level security;
alter table lists         enable row level security;
alter table contact_lists enable row level security;
alter table tags          enable row level security;
alter table contact_tags  enable row level security;
alter table campaigns     enable row level security;
alter table messages      enable row level security;
alter table events        enable row level security;
alter table settings      enable row level security;
alter table import_state  enable row level security;

-- ---------------------------------------------------------------- funções

-- Monta a fila de uma campanha: cria uma linha em messages por contato elegível.
-- Elegível = status active, está em alguma lista/tag incluída (ativo na lista) e em nenhuma excluída.
create or replace function enqueue_campaign(p_campaign_id bigint)
returns bigint
language plpgsql
security definer
set search_path = public
as $$
declare
  a      jsonb;
  n      bigint;
  inc_l  bigint[];
  inc_t  bigint[];
  exc_l  bigint[];
  exc_t  bigint[];
  days   int;
begin
  select audience into a from campaigns
   where id = p_campaign_id and status in ('draft','scheduled')
   for update;
  if not found then
    raise exception 'campanha % não existe ou já foi enfileirada', p_campaign_id;
  end if;

  inc_l := coalesce(array(select jsonb_array_elements_text(a->'include_lists')::bigint), '{}');
  inc_t := coalesce(array(select jsonb_array_elements_text(a->'include_tags')::bigint), '{}');
  exc_l := coalesce(array(select jsonb_array_elements_text(a->'exclude_lists')::bigint), '{}');
  exc_t := coalesce(array(select jsonb_array_elements_text(a->'exclude_tags')::bigint), '{}');
  days  := nullif(a->>'engaged_days','')::int;

  if cardinality(inc_l) = 0 and cardinality(inc_t) = 0 then
    raise exception 'campanha % sem lista ou tag de inclusão', p_campaign_id;
  end if;

  insert into messages (campaign_id, contact_id, email)
  select p_campaign_id, c.id, c.email
    from contacts c
   where c.status = 'active'
     -- como no AC: só recebe quem está ATIVO em pelo menos uma lista
     -- (tag sozinha não basta; descadastrado da lista não recebe por tag)
     and exists (select 1 from contact_lists cl where cl.contact_id = c.id and cl.status = 'active')
     and (
          exists (select 1 from contact_lists cl
                   where cl.contact_id = c.id and cl.status = 'active' and cl.list_id = any(inc_l))
       or exists (select 1 from contact_tags ct
                   where ct.contact_id = c.id and ct.tag_id = any(inc_t))
     )
     and not exists (select 1 from contact_lists cl
                      where cl.contact_id = c.id and cl.list_id = any(exc_l))
     and not exists (select 1 from contact_tags ct
                      where ct.contact_id = c.id and ct.tag_id = any(exc_t))
     and (days is null
          or greatest(c.last_open_at, c.last_click_at) > now() - make_interval(days => days))
  on conflict (campaign_id, contact_id) do nothing;
  get diagnostics n = row_count;

  update campaigns set status = 'queued', queued_at = now() where id = p_campaign_id;
  return n;
end $$;

-- Pega um lote da fila com trava (dois workers nunca pegam a mesma mensagem)
-- e respeita o teto diário.
create or replace function claim_messages(p_limit int)
returns table (id uuid, campaign_id bigint, contact_id bigint, email citext)
language plpgsql
security definer
set search_path = public
as $$
declare
  s          settings%rowtype;
  sent_today bigint;
  room       int;
begin
  select * into s from settings where settings.id = 1;
  if s.paused then return; end if;

  select count(*) into sent_today from messages m
   where m.sent_at >= date_trunc('day', now() at time zone 'America/Sao_Paulo') at time zone 'America/Sao_Paulo';
  room := least(p_limit, greatest(s.daily_cap - sent_today, 0));
  if room = 0 then return; end if;

  -- Mensagens presas em 'sending' há mais de 15 min (worker caiu) voltam para a fila;
  -- depois de 3 tentativas viram 'failed' para a campanha poder terminar.
  update messages m
     set status = case when m.attempts < 3 then 'queued' else 'failed' end,
         error  = case when m.attempts < 3 then m.error else 'travou em sending 3 vezes' end
   where m.status = 'sending' and m.queued_at < now() - interval '15 minutes';

  return query
  with picked as (
    select m.id from messages m
      join campaigns c on c.id = m.campaign_id
     where m.status = 'queued'
       and c.status in ('queued','sending')
     order by m.queued_at
     limit room
     for update of m skip locked
  )
  update messages m
     set status = 'sending', attempts = m.attempts + 1, queued_at = now()
    from picked
   where m.id = picked.id
  returning m.id, m.campaign_id, m.contact_id, m.email;
end $$;

-- Marca campanhas como enviadas quando a fila delas zera.
create or replace function finish_campaigns()
returns void
language sql
security definer
set search_path = public
as $$
  update campaigns c set status = 'sent', finished_at = now()
   where c.status in ('queued','sending')
     and not exists (select 1 from messages m
                      where m.campaign_id = c.id and m.status in ('queued','sending'));
$$;

-- Enfileira campanhas agendadas cuja hora chegou.
create or replace function enqueue_due_campaigns()
returns void
language plpgsql
security definer
set search_path = public
as $$
declare r record;
begin
  for r in select id from campaigns where status = 'scheduled' and scheduled_at <= now() loop
    perform enqueue_campaign(r.id);
  end loop;
end $$;

-- Relatório por campanha (equivalente ao relatório do ActiveCampaign).
create or replace view campaign_report as
select c.id, c.name, c.status, c.queued_at, c.finished_at,
       count(m.*)                                        as recipients,
       count(m.sent_at)                                  as sent,
       count(m.delivered_at)                             as delivered,
       count(m.opened_at)                                as unique_opens,
       count(m.clicked_at)                               as unique_clicks,
       count(m.bounced_at)                               as bounces,
       count(m.complained_at)                            as complaints,
       (select count(*) from events e join messages m2 on m2.id = e.message_id
         where m2.campaign_id = c.id and e.type = 'unsubscribe') as unsubscribes,
       round(100.0 * count(m.opened_at)  / nullif(count(m.sent_at),0), 1) as open_rate,
       round(100.0 * count(m.clicked_at) / nullif(count(m.sent_at),0), 1) as click_rate
  from campaigns c
  left join messages m on m.campaign_id = c.id
 group by c.id;

revoke all on function enqueue_campaign(bigint), claim_messages(int), finish_campaigns(),
                       enqueue_due_campaigns() from public, anon, authenticated;
revoke all on campaign_report from anon, authenticated;
