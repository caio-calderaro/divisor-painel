-- Importação do ActiveCampaign, uma página (até 100 contatos) por chamada.
-- Só entram contatos que estão em alguma lista ou tag: quem não está em nenhuma
-- não recebe campanha nenhuma, então não vale a pena carregar.

insert into import_state (step) values ('lock'), ('lists'), ('tags'), ('list_members'), ('tag_members'), ('finalize')
on conflict do nothing;

-- Trava simples: só um import roda por vez. Retorna true se pegou a trava.
create or replace function import_try_lock(p_seconds int)
returns boolean
language sql
security definer
set search_path = public
as $$
  update import_state
     set cursor = (now() + make_interval(secs => p_seconds))::text, updated_at = now()
   where step = 'lock' and (cursor is null or cursor::timestamptz < now())
  returning true;
$$;

create or replace function import_unlock()
returns void
language sql
security definer
set search_path = public
as $$ update import_state set cursor = null where step = 'lock'; $$;

-- p_rows: [{"ac_id":1,"email":"x@y","first_name":"","last_name":"","phone":"",
--           "last_open_at":null,"last_click_at":null,"bounced_hard":false}, ...]
-- p_kind: 'list' (p_ref_ac_id = id da lista no AC, p_list_status 'active'|'unsubscribed')
--         'tag'  (p_ref_ac_id = id da tag no AC)
create or replace function import_ac_page(p_rows jsonb, p_kind text, p_ref_ac_id bigint, p_list_status text default 'active')
returns int
language plpgsql
security definer
set search_path = public
as $$
declare
  n int;
  ref_id bigint;
begin
  create temp table _in on commit drop as
  select distinct on (lower(r.email))
         r.ac_id, lower(trim(r.email))::citext as email,
         nullif(trim(r.first_name),'') as first_name,
         nullif(trim(r.last_name),'')  as last_name,
         nullif(trim(r.phone),'')      as phone,
         r.last_open_at, r.last_click_at, coalesce(r.bounced_hard, false) as bounced_hard
    from jsonb_to_recordset(p_rows) as r(ac_id bigint, email text, first_name text, last_name text,
                                         phone text, last_open_at timestamptz, last_click_at timestamptz,
                                         bounced_hard boolean)
   where r.email ~* '^[^@\s]+@[^@\s]+\.[^@\s]+$'
   order by lower(r.email), r.ac_id;

  insert into contacts as c (ac_id, email, first_name, last_name, phone, last_open_at, last_click_at, status, status_at)
  select ac_id, email, first_name, last_name, phone, last_open_at, last_click_at,
         case when bounced_hard then 'bounced' else 'active' end,
         case when bounced_hard then now() end
    from _in
  on conflict (email) do update set
    ac_id         = coalesce(c.ac_id, excluded.ac_id),
    first_name    = coalesce(c.first_name, excluded.first_name),
    last_name     = coalesce(c.last_name, excluded.last_name),
    phone         = coalesce(c.phone, excluded.phone),
    last_open_at  = greatest(c.last_open_at, excluded.last_open_at),
    last_click_at = greatest(c.last_click_at, excluded.last_click_at),
    status        = case when c.status = 'active' and excluded.status = 'bounced' then 'bounced' else c.status end,
    updated_at    = now();

  if p_kind = 'list' then
    select id into ref_id from lists where ac_id = p_ref_ac_id;
    insert into contact_lists (contact_id, list_id, status)
    select c.id, ref_id, p_list_status from _in i join contacts c on c.email = i.email
    on conflict (contact_id, list_id) do update set status = excluded.status;
  elsif p_kind = 'tag' then
    select id into ref_id from tags where ac_id = p_ref_ac_id;
    insert into contact_tags (contact_id, tag_id)
    select c.id, ref_id from _in i join contacts c on c.email = i.email
    on conflict do nothing;
  end if;

  select count(*) into n from _in;
  return n;
end $$;

-- Depois de tudo importado: quem se descadastrou de alguma lista e não está ativo
-- em nenhuma outra fica 'unsubscribed' de vez (o AC também não mandaria mais nada).
create or replace function import_finalize()
returns bigint
language plpgsql
security definer
set search_path = public
as $$
declare n bigint;
begin
  update contacts c set status = 'unsubscribed', status_at = now(), updated_at = now()
   where c.status = 'active'
     and exists (select 1 from contact_lists cl where cl.contact_id = c.id and cl.status = 'unsubscribed')
     and not exists (select 1 from contact_lists cl where cl.contact_id = c.id and cl.status = 'active');
  get diagnostics n = row_count;
  return n;
end $$;

revoke all on function import_try_lock(int), import_unlock(), import_ac_page(jsonb, text, bigint, text),
                       import_finalize() from public, anon, authenticated;
