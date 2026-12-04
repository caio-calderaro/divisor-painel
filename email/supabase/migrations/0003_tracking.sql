-- Registro de abertura, clique e descadastro (vindos dos links do e-mail).
create or replace function track_event(p_message_id uuid, p_type text, p_url text default null)
returns boolean
language plpgsql
security definer
set search_path = public
as $$
declare
  cid bigint;
begin
  select contact_id into cid from messages where id = p_message_id;
  if cid is null then return false; end if;

  -- descadastro pode chegar 2x (Gmail + página); conta uma vez só
  if p_type = 'unsubscribe' and exists (select 1 from events
       where message_id = p_message_id and type = 'unsubscribe') then
    return true;
  end if;

  insert into events (message_id, contact_id, type, url) values (p_message_id, cid, p_type, p_url);

  if p_type = 'open' then
    update messages set opened_at = coalesce(opened_at, now()) where id = p_message_id;
    update contacts set last_open_at = now() where id = cid;
  elsif p_type = 'click' then
    -- clique também conta como abertura (imagens bloqueadas não disparam o pixel)
    update messages set clicked_at = coalesce(clicked_at, now()), opened_at = coalesce(opened_at, now())
     where id = p_message_id;
    update contacts set last_click_at = now(), last_open_at = now() where id = cid;
  elsif p_type = 'unsubscribe' then
    update contacts set status = 'unsubscribed', status_at = now(), updated_at = now()
     where id = cid and status = 'active';
    update contact_lists set status = 'unsubscribed' where contact_id = cid;
  end if;
  return true;
end $$;

-- Eventos do SES (via SNS): entrega, bounce, reclamação de spam, rejeição.
create or replace function ses_event(p_ses_message_id text, p_type text, p_permanent boolean, p_detail jsonb)
returns boolean
language plpgsql
security definer
set search_path = public
as $$
declare
  mid uuid;
  cid bigint;
begin
  select id, contact_id into mid, cid from messages where ses_message_id = p_ses_message_id;
  if mid is null then return false; end if;

  insert into events (message_id, contact_id, type, detail) values (mid, cid, p_type, p_detail);

  if p_type = 'delivery' then
    update messages set delivered_at = coalesce(delivered_at, now()) where id = mid;
  elsif p_type = 'bounce' then
    update messages set bounced_at = coalesce(bounced_at, now()) where id = mid;
    -- Só bounce permanente bloqueia o contato. Temporário (caixa cheia etc.) só registra.
    if p_permanent then
      update contacts set status = 'bounced', status_at = now(), updated_at = now()
       where id = cid and status = 'active';
    end if;
  elsif p_type = 'complaint' then
    update messages set complained_at = coalesce(complained_at, now()) where id = mid;
    update contacts set status = 'complained', status_at = now(), updated_at = now()
     where id = cid and status in ('active','unsubscribed');
  end if;
  return true;
end $$;

revoke all on function track_event(uuid, text, text), ses_event(text, text, boolean, jsonb)
  from public, anon, authenticated;
