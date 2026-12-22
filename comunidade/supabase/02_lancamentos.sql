-- Canais de lançamento: só o admin publica; o lead só lê, com um token do aparelho.
create table public.launches (
  id uuid primary key default gen_random_uuid(),
  slug text not null unique check (slug ~ '^[a-z0-9-]{2,60}$'),
  name text not null check (char_length(name) between 1 and 80),
  description text check (char_length(description) <= 600),
  photo_url text,
  closes_at timestamptz,
  closed_at timestamptz,
  created_at timestamptz not null default now()
);
create table public.launch_posts (
  id uuid primary key default gen_random_uuid(),
  launch_id uuid not null references public.launches(id) on delete cascade,
  body text check (char_length(body) <= 5000),
  media_url text, media_type text, media_name text,
  created_at timestamptz not null default now(),
  check (body is not null or media_url is not null)
);
create index on public.launch_posts (launch_id, created_at desc);
create table public.launch_leads (
  id uuid primary key default gen_random_uuid(),
  launch_id uuid not null references public.launches(id) on delete restrict,
  name text not null, email text not null,
  utm_source text, utm_medium text, utm_campaign text, utm_content text, utm_term text,
  created_at timestamptz not null default now(),
  last_seen_at timestamptz not null default now(),
  left_at timestamptz,
  unique (launch_id, email)
);
create table public.launch_tokens (
  token_hash text primary key,
  lead_id uuid not null references public.launch_leads(id) on delete cascade,
  created_at timestamptz not null default now()
);
create index on public.launch_tokens (lead_id);
create table public.launch_push (
  endpoint text not null,
  lead_id uuid not null references public.launch_leads(id) on delete cascade,
  launch_id uuid not null references public.launches(id) on delete cascade,
  p256dh text not null, auth text not null,
  created_at timestamptz not null default now(),
  primary key (launch_id, endpoint)
);
create index on public.launch_push (lead_id);
create table public.launch_rate (ip_hash text, hora timestamptz, n int not null default 1, primary key (ip_hash, hora));

alter table public.launches enable row level security;
alter table public.launch_posts enable row level security;
alter table public.launch_leads enable row level security;
alter table public.launch_tokens enable row level security;
alter table public.launch_push enable row level security;
alter table public.launch_rate enable row level security;
revoke all on public.launches, public.launch_posts, public.launch_leads, public.launch_tokens, public.launch_push, public.launch_rate from anon, authenticated;
grant select, insert, update on public.launches to authenticated;
grant select, insert, delete on public.launch_posts to authenticated;
grant select on public.launch_leads to authenticated;
create policy "admin lancamentos" on public.launches for all to authenticated using (public.is_admin()) with check (public.is_admin());
create policy "admin avisos do lancamento" on public.launch_posts for all to authenticated using (public.is_admin()) with check (public.is_admin());
create policy "admin ve leads" on public.launch_leads for select to authenticated using (public.is_admin());

create function public.launch_fechado(l public.launches) returns boolean
language sql stable set search_path to '' as $$
  select l.closed_at is not null or (l.closes_at is not null and l.closes_at <= now())
$$;

-- Página do convite
create function public.lanc_info(p_slug text) returns json
language sql stable security definer set search_path to '' as $$
  select json_build_object('name', l.name, 'description', l.description, 'photo_url', l.photo_url, 'fechado', public.launch_fechado(l))
  from public.launches l where l.slug = lower(p_slug)
$$;

-- Lead entra só com nome e e-mail. Nunca devolve dado já guardado.
create function public.lanc_entrar(p_slug text, p_nome text, p_email text, p_utm jsonb default '{}') returns json
language plpgsql security definer set search_path to '' as $$
declare
  l public.launches; v_lead uuid; v_n int; v_token text;
  v_email text := lower(trim(coalesce(p_email, '')));
  v_nome text := left(trim(coalesce(p_nome, '')), 60);
  v_ip text := coalesce(nullif(current_setting('request.headers', true), '')::json ->> 'cf-connecting-ip', '');
begin
  if v_nome = '' then return json_build_object('erro', 'Digite seu nome.'); end if;
  if char_length(v_email) > 200 or v_email !~ '^[^@\s,;<>"]+@[^@\s,;<>"]+\.[^@\s,;<>"]{2,}$' then
    return json_build_object('erro', 'Digite um e-mail válido.'); end if;
  select * into l from public.launches where slug = lower(p_slug);
  if l.id is null then return json_build_object('erro', 'Esse convite não existe.'); end if;
  if public.launch_fechado(l) then return json_build_object('erro', 'As entradas para esse lançamento já encerraram.'); end if;
  if v_ip <> '' then
    delete from public.launch_rate where hora < now() - interval '1 day';
    insert into public.launch_rate as r (ip_hash, hora) values (md5(v_ip), date_trunc('hour', now()))
    on conflict (ip_hash, hora) do update set n = r.n + 1 returning n into v_n;
    if v_n > 300 then return json_build_object('erro', 'Muitas entradas dessa rede agora. Tente de novo mais tarde.'); end if;
  end if;
  insert into public.launch_leads as x (launch_id, name, email, utm_source, utm_medium, utm_campaign, utm_content, utm_term)
  values (l.id, v_nome, v_email, left(p_utm->>'utm_source',200), left(p_utm->>'utm_medium',200), left(p_utm->>'utm_campaign',200), left(p_utm->>'utm_content',200), left(p_utm->>'utm_term',200))
  on conflict (launch_id, email) do update set last_seen_at = now(), left_at = null
  returning id into v_lead;
  v_token := replace(gen_random_uuid()::text || gen_random_uuid()::text, '-', '');
  insert into public.launch_tokens (token_hash, lead_id) values (encode(sha256(convert_to(v_token,'UTF8')),'hex'), v_lead);
  return json_build_object('token', v_token);
end $$;

create function public.lanc_feed(p_token text) returns json
language plpgsql security definer set search_path to '' as $$
declare v_launch uuid;
begin
  update public.launch_leads x set last_seen_at = now()
  from public.launch_tokens t
  where t.token_hash = encode(sha256(convert_to(p_token,'UTF8')),'hex') and x.id = t.lead_id and x.left_at is null
  returning x.launch_id into v_launch;
  if v_launch is null then return null; end if;
  return (select json_build_object('slug', l.slug, 'name', l.name, 'description', l.description, 'photo_url', l.photo_url,
    'posts', coalesce((select json_agg(p order by p.created_at desc) from (
      select id, body, media_url, media_type, media_name, created_at from public.launch_posts
      where launch_id = l.id order by created_at desc limit 100) p), '[]'::json))
    from public.launches l where l.id = v_launch);
end $$;

create function public.lanc_push(p_token text, p_endpoint text, p_p256dh text, p_auth text) returns boolean
language plpgsql security definer set search_path to '' as $$
declare v public.launch_leads;
begin
  -- só serviços de notificação conhecidos
  if char_length(p_endpoint) > 1000 or char_length(p_p256dh) > 200 or char_length(p_auth) > 100 or p_endpoint !~
    '^https://(fcm\.googleapis\.com|[a-z0-9.-]+\.push\.apple\.com|[a-z0-9.-]+\.push\.services\.mozilla\.com|[a-z0-9.-]+\.notify\.windows\.com)/' then return false; end if;
  select x.* into v from public.launch_leads x join public.launch_tokens t on t.lead_id = x.id
  where t.token_hash = encode(sha256(convert_to(p_token,'UTF8')),'hex') and x.left_at is null;
  if v.id is null then return false; end if;
  insert into public.launch_push (endpoint, lead_id, launch_id, p256dh, auth) values (p_endpoint, v.id, v.launch_id, p_p256dh, p_auth)
  on conflict (launch_id, endpoint) do update set lead_id = excluded.lead_id, p256dh = excluded.p256dh, auth = excluded.auth;
  return true;
end $$;

create function public.lanc_sair(p_token text) returns void
language plpgsql security definer set search_path to '' as $$
declare v uuid;
begin
  select lead_id into v from public.launch_tokens where token_hash = encode(sha256(convert_to(p_token,'UTF8')),'hex');
  if v is null then return; end if;
  delete from public.launch_push where lead_id = v;
  delete from public.launch_tokens where lead_id = v;
  update public.launch_leads set left_at = now() where id = v;
end $$;

create function public.admin_lancamentos() returns json
language plpgsql stable security definer set search_path to '' as $$
begin
  if not public.is_admin() then raise exception 'Só admin'; end if;
  return (select coalesce(json_agg(json_build_object('id', l.id, 'slug', l.slug, 'name', l.name, 'description', l.description,
    'photo_url', l.photo_url, 'closes_at', l.closes_at, 'fechado', public.launch_fechado(l),
    'leads', (select count(*) from public.launch_leads x where x.launch_id = l.id),
    'sairam', (select count(*) from public.launch_leads x where x.launch_id = l.id and x.left_at is not null),
    'push', (select count(distinct lead_id) from public.launch_push p where p.launch_id = l.id)
  ) order by l.created_at desc), '[]'::json) from public.launches l);
end $$;

create function public.admin_origens(p_launch uuid) returns json
language plpgsql stable security definer set search_path to '' as $$
begin
  if not public.is_admin() then raise exception 'Só admin'; end if;
  return (select coalesce(json_agg(o order by o.leads desc), '[]'::json) from (
    select x.utm_source as origem, x.utm_campaign as campanha, x.utm_content as anuncio, count(*) as leads,
      count(*) filter (where exists (select 1 from public.launch_push p where p.lead_id = x.id)) as push
    from public.launch_leads x where x.launch_id = p_launch group by 1,2,3 order by 4 desc limit 50) o);
end $$;

revoke all on function public.launch_fechado(public.launches), public.lanc_info(text), public.lanc_entrar(text,text,text,jsonb), public.lanc_feed(text),
  public.lanc_push(text,text,text,text), public.lanc_sair(text), public.admin_lancamentos(), public.admin_origens(uuid) from public, anon, authenticated;
grant execute on function public.lanc_info(text), public.lanc_entrar(text,text,text,jsonb), public.lanc_feed(text), public.lanc_push(text,text,text,text), public.lanc_sair(text) to anon, authenticated;
grant execute on function public.admin_lancamentos(), public.admin_origens(uuid) to authenticated;
