create table public.checkins (
  user_id uuid not null references public.profiles(id) on delete cascade,
  semana date not null, feitos int[] not null check (cardinality(feitos) between 1 and 6 and feitos <@ array[1,2,3,4,5,6]),
  body text check (char_length(body) <= 280), created_at timestamptz not null default now(),
  primary key (user_id, semana)
);
create index on public.checkins (semana);
create table public.resgates (
  user_id uuid primary key references public.profiles(id) on delete cascade,
  pedido bigint, confirmado boolean not null default false, enviado_em timestamptz not null default now()
);
alter table public.checkins enable row level security;
alter table public.resgates enable row level security;
revoke all on public.checkins, public.resgates from anon, authenticated;

create or replace function public.trava_golpe() returns trigger
language plpgsql security definer set search_path to '' as $$
declare v_com text; v_aberto boolean;
begin
  if tg_table_name in ('messages','questions') then v_com := new.community_id;
  elsif tg_table_name = 'post_comments' then select p.community_id into v_com from public.posts p where p.id = new.post_id; end if;
  v_aberto := v_com is null or exists (select 1 from public.communities c where c.id = v_com and c.aberta);
  if v_aberto and not public.is_admin() and (
    new.body ~* '(https?:|www\.|wa\.me|t\.me|[a-z0-9-]+\.(com|net|org|br|me|io|app|link|site|online|shop|store|ly|gg|co|info|xyz|club|top|live|page)([^a-z0-9]|$))'
    or new.body ~ '(\+?[0-9][ .()\-]*){10,}'
  ) then
    raise exception 'Aqui não dá para mandar link, e-mail nem telefone.' using errcode = 'P0001', hint = 'trava_golpe';
  end if;
  return new;
end $$;
create trigger checkins_trava_golpe before insert or update on public.checkins for each row execute function public.trava_golpe();

create function public.semana_atual() returns date language sql stable set search_path to '' as $$
  select date_trunc('week', now() at time zone 'America/Sao_Paulo')::date
$$;

create function public.sequencia(p_user uuid) returns int
language sql stable security definer set search_path to '' as $$
  with s as (select semana, row_number() over (order by semana desc) n, max(semana) over () ultima from public.checkins where user_id = p_user)
  select count(*)::int from s where ultima >= public.semana_atual() - 7 and semana = ultima - 7 * (n - 1)::int
$$;

create function public.registrar_semana(p_feitos int[], p_texto text) returns void
language plpgsql security definer set search_path to '' as $$
begin
  if auth.uid() is null or public.is_muted('geral') then raise exception 'Sem acesso'; end if;
  insert into public.checkins (user_id, semana, feitos, body)
  values (auth.uid(), public.semana_atual(), (select array_agg(distinct f order by f) from unnest(p_feitos) f), nullif(trim(p_texto), ''))
  on conflict (user_id, semana) do update set feitos = excluded.feitos, body = excluded.body;
end $$;

create function public.placar() returns json
language sql stable security definer set search_path to '' as $$
  select case when auth.uid() is null then null else json_build_object(
    'semana', public.semana_atual(),
    'sequencia', public.sequencia(auth.uid()),
    'meu', (select json_build_object('feitos', c.feitos, 'body', c.body) from public.checkins c where c.user_id = auth.uid() and c.semana = public.semana_atual()),
    'total', (select count(*) from public.checkins c where c.semana = public.semana_atual()),
    'lista', (select coalesce(json_agg(x order by x.seq desc, x.created_at), '[]'::json) from (
      select p.name nome, c.user_id = auth.uid() eu, c.feitos, c.body, public.sequencia(c.user_id) seq, c.created_at
      from (select * from public.checkins where semana = public.semana_atual() order by created_at desc limit 100) c join public.profiles p on p.id = c.user_id) x)
  ) end
$$;

create function public.passos() returns json
language sql stable security definer set search_path to '' as $$
  select json_build_object(
    'aviso', exists (select 1 from public.push_subscriptions s where s.user_id = auth.uid()),
    'apresentou', exists (select 1 from public.messages m where m.user_id = auth.uid() and m.community_id = 'geral'),
    'votou', exists (select 1 from public.poll_votes v where v.user_id = auth.uid()),
    'tem_enquete', exists (select 1 from public.posts p where p.community_id is null and p.kind = 'enquete'))
$$;

do $x$ begin
  execute replace(pg_get_functiondef('public.admin_medicao()'::regprocedure),
    'union all select user_id, created_at from public.question_votes)',
    'union all select user_id, created_at from public.question_votes union all select user_id, created_at from public.checkins)');
end $x$;

-- Lembrete só para o Caio: segunda, quarta e sexta às 9h de Brasília.
insert into privado.config (chave, valor) values ('CRON_LEMBRETE', encode(extensions.gen_random_bytes(32), 'hex'));
create function public.push_admins() returns table(endpoint text, p256dh text, auth text)
language sql stable security definer set search_path to '' as $$
  select s.endpoint, s.p256dh, s.auth from public.push_subscriptions s join public.admins a on a.user_id = s.user_id
$$;
select cron.schedule('lembrete-semana', '0 12 * * 1,3,5', $c$select net.http_post(url:='https://xokoveceyyokqdyknagn.supabase.co/functions/v1/lembrete', headers:=jsonb_build_object('x-cron-secret',public.config_privada('CRON_LEMBRETE'),'Content-Type','application/json'), body:='{}'::jsonb, timeout_milliseconds:=20000)$c$);

-- Resgate: quem está há 14 dias sem abrir ganha uma tag no ActiveCampaign. Não faz nada enquanto AC_URL e AC_KEY não existirem.
create function public.resgatar_sumidos() returns int
language plpgsql security definer set search_path to '' as $$
declare v_url text := public.config_privada('AC_URL'); v_key text := public.config_privada('AC_KEY'); h date := (now() at time zone 'America/Sao_Paulo')::date; v_ids uuid[]; v_corpo jsonb; v_req bigint;
begin
  update public.resgates r set confirmado = true from net._http_response x where x.id = r.pedido and not r.confirmado and x.status_code between 200 and 299;
  delete from public.resgates where not confirmado;
  if v_url is null or v_key is null then return 0; end if;
  select array_agg(t.id), jsonb_agg(jsonb_build_object('email', t.email, 'first_name', split_part(t.name, ' ', 1), 'tags', jsonb_build_array('APP - 14 DIAS SEM ABRIR')))
  into v_ids, v_corpo from (
    select p.id, p.email, p.name from public.profiles p
    where (p.created_at at time zone 'America/Sao_Paulo')::date <= h - 14
      and not exists (select 1 from public.admins a where a.user_id = p.id)
      and not exists (select 1 from public.activity a where a.user_id = p.id and a.dia > h - 14)
      and not exists (select 1 from public.resgates r where r.user_id = p.id and r.enviado_em > now() - interval '60 days')
    order by p.created_at limit 200) t;
  if v_ids is null then return 0; end if;
  v_req := net.http_post(url := rtrim(v_url, '/') || '/api/3/import/bulk_import', headers := jsonb_build_object('Api-Token', v_key, 'Content-Type', 'application/json'), body := jsonb_build_object('contacts', v_corpo), timeout_milliseconds := 30000);
  insert into public.resgates (user_id, pedido) select unnest(v_ids), v_req
  on conflict (user_id) do update set pedido = excluded.pedido, confirmado = false, enviado_em = now();
  return cardinality(v_ids);
end $$;
select cron.schedule('resgate-14-dias', '10,40 13 * * *', 'select public.resgatar_sumidos()');

revoke all on function public.semana_atual(), public.sequencia(uuid), public.registrar_semana(int[],text), public.placar(), public.passos(), public.push_admins(), public.resgatar_sumidos() from public, anon, authenticated;
grant execute on function public.registrar_semana(int[],text), public.placar(), public.passos() to authenticated;
grant execute on function public.push_admins() to service_role;
revoke all on function public.config_privada(text) from public, anon, authenticated;
grant execute on function public.config_privada(text) to service_role;
