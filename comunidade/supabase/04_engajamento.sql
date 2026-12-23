-- ENQUETE: um post com opções. Votos só saem somados.
alter table public.posts drop constraint posts_kind_check;
alter table public.posts add constraint posts_kind_check check (kind in ('aviso','audio','live','ferramenta','material','gratis','enquete'));
alter table public.posts add column poll_options text[];
alter table public.posts add constraint posts_enquete_check check (kind <> 'enquete' or (poll_options is not null and title is not null and cardinality(poll_options) between 2 and 6));
create table public.poll_votes (
  post_id uuid not null references public.posts(id) on delete cascade,
  user_id uuid not null references public.profiles(id) on delete cascade,
  opcao int not null, created_at timestamptz not null default now(),
  primary key (post_id, user_id)
);
-- CAIXINHA
create table public.questions (
  id uuid primary key default gen_random_uuid(),
  community_id text not null references public.communities(id) on delete cascade,
  user_id uuid not null references public.profiles(id) on delete cascade,
  body text not null check (char_length(body) between 5 and 500),
  answer text check (char_length(answer) between 1 and 4000),
  answered_at timestamptz, created_at timestamptz not null default now()
);
create index on public.questions (community_id, created_at desc);
create index on public.questions (user_id, created_at desc);
create table public.question_votes (
  question_id uuid not null references public.questions(id) on delete cascade,
  user_id uuid not null references public.profiles(id) on delete cascade,
  created_at timestamptz not null default now(),
  primary key (question_id, user_id)
);
-- NÃO LIDO e MEDIÇÃO
create table public.reads (
  user_id uuid not null references public.profiles(id) on delete cascade,
  area text not null, seen_at timestamptz not null default now(), primary key (user_id, area)
);
create table public.activity (
  user_id uuid not null references public.profiles(id) on delete cascade,
  dia date not null, primary key (user_id, dia)
);
create index on public.activity (dia);
create index on public.poll_votes (user_id);
create index on public.question_votes (user_id);

-- Tudo passa pelas funções abaixo; ninguém acessa as tabelas direto.
alter table public.poll_votes enable row level security;
alter table public.questions enable row level security;
alter table public.question_votes enable row level security;
alter table public.reads enable row level security;
alter table public.activity enable row level security;
revoke all on public.poll_votes, public.questions, public.question_votes, public.reads, public.activity from anon, authenticated;

create or replace function public.trava_golpe() returns trigger
language plpgsql security definer set search_path to '' as $$
declare v_com text; v_aberto boolean;
begin
  if tg_table_name in ('messages','questions') then v_com := new.community_id;
  else select p.community_id into v_com from public.posts p where p.id = new.post_id; end if;
  v_aberto := v_com is null or exists (select 1 from public.communities c where c.id = v_com and c.aberta);
  if v_aberto and not public.is_admin() and (
    new.body ~* '(https?:|www\.|wa\.me|t\.me|[a-z0-9-]+\.(com|net|org|br|me|io|app|link|site|online|shop|store|ly|gg|co|info|xyz|club|top|live|page)([^a-z0-9]|$))'
    or new.body ~ '(\+?[0-9][ .()\-]*){10,}'
  ) then
    raise exception 'Aqui não dá para mandar link, e-mail nem telefone.' using errcode = 'P0001', hint = 'trava_golpe';
  end if;
  return new;
end $$;
create trigger questions_trava_golpe before insert on public.questions for each row execute function public.trava_golpe();

create function public.votar(p_post uuid, p_opcao int) returns void
language plpgsql security definer set search_path to '' as $$
begin
  if not exists (select 1 from public.posts p where p.id = p_post and p.kind = 'enquete' and p_opcao between 1 and cardinality(p.poll_options)
    and auth.uid() is not null and (p.community_id is null or public.has_access(p.community_id))) then raise exception 'Voto inválido'; end if;
  insert into public.poll_votes (post_id, user_id, opcao) values (p_post, auth.uid(), p_opcao)
  on conflict (post_id, user_id) do update set opcao = excluded.opcao;
end $$;

-- O resultado só aparece para quem votou (ou para o admin).
create function public.enquetes(p_ids uuid[]) returns table(post_id uuid, meu int, total bigint, votos bigint[])
language sql stable security definer set search_path to '' as $$
  select p.id, m.opcao, (select count(*) from public.poll_votes v where v.post_id = p.id),
    case when m.opcao is not null or public.is_admin() then
      (select array_agg((select count(*) from public.poll_votes v where v.post_id = p.id and v.opcao = i) order by i) from generate_series(1, cardinality(p.poll_options)) i) end
  from public.posts p left join public.poll_votes m on m.post_id = p.id and m.user_id = auth.uid()
  where p.id = any(p_ids[1:100]) and p.kind = 'enquete' and (p.community_id is null or public.has_access(p.community_id))
$$;

create function public.perguntar(p_community text, p_body text) returns void
language plpgsql security definer set search_path to '' as $$
begin
  if auth.uid() is null or not public.has_access(p_community) or public.is_muted(p_community) then raise exception 'Sem acesso'; end if;
  if char_length(trim(p_body)) not between 5 and 500 then raise exception 'Escreva a pergunta com 5 a 500 letras.' using hint = 'aviso'; end if;
  if not public.is_admin() and (select count(*) from public.questions where user_id = auth.uid() and created_at > now() - interval '1 day') >= 3 then
    raise exception 'São 3 perguntas por dia. Volte amanhã com a próxima.' using hint = 'aviso'; end if;
  insert into public.questions (community_id, user_id, body) values (p_community, auth.uid(), trim(p_body));
end $$;

create function public.perguntas(p_community text) returns table(id uuid, nome text, minha boolean, body text, answer text, answered_at timestamptz, created_at timestamptz, votos bigint, votei boolean)
language sql stable security definer set search_path to '' as $$
  select * from (
    (select q.id, p.name, q.user_id = auth.uid(), q.body, q.answer, q.answered_at, q.created_at, (select count(*) from public.question_votes v where v.question_id = q.id) n,
      exists (select 1 from public.question_votes v where v.question_id = q.id and v.user_id = auth.uid())
    from public.questions q join public.profiles p on p.id = q.user_id
    where q.community_id = p_community and q.answered_at is null and public.has_access(p_community) order by n desc, q.created_at limit 100)
    union all
    (select q.id, p.name, q.user_id = auth.uid(), q.body, q.answer, q.answered_at, q.created_at, (select count(*) from public.question_votes v where v.question_id = q.id),
      exists (select 1 from public.question_votes v where v.question_id = q.id and v.user_id = auth.uid())
    from public.questions q join public.profiles p on p.id = q.user_id
    where q.community_id = p_community and q.answered_at is not null and public.has_access(p_community) order by q.answered_at desc limit 50)
  ) x
$$;

create function public.votar_pergunta(p_id uuid) returns void
language plpgsql security definer set search_path to '' as $$
begin
  if auth.uid() is null or not exists (select 1 from public.questions q where q.id = p_id and q.answered_at is null and public.has_access(q.community_id)) then raise exception 'Voto inválido'; end if;
  delete from public.question_votes where question_id = p_id and user_id = auth.uid();
  if not found then insert into public.question_votes (question_id, user_id) values (p_id, auth.uid()); end if;
end $$;

create function public.responder_pergunta(p_id uuid, p_resposta text) returns void
language plpgsql security definer set search_path to '' as $$
begin
  if not public.is_admin() then raise exception 'Só admin'; end if;
  update public.questions set answer = trim(p_resposta), answered_at = coalesce(answered_at, now()) where id = p_id;
end $$;

create function public.apagar_pergunta(p_id uuid) returns void
language plpgsql security definer set search_path to '' as $$
begin
  delete from public.questions where id = p_id and (public.is_admin() or (user_id = auth.uid() and answered_at is null));
end $$;

create function public.marcar_lido(p_area text) returns void
language plpgsql security definer set search_path to '' as $$
begin
  if auth.uid() is null or p_area !~ '^(canal|gratis|c:[a-z0-9_-]{1,60}:(conversa|avisos|materiais|caixinha))$' then return; end if;
  if p_area like 'c:%' and not public.has_access(split_part(p_area, ':', 2)) then return; end if;
  insert into public.reads (user_id, area) values (auth.uid(), p_area) on conflict (user_id, area) do update set seen_at = now();
end $$;

-- Registra que a pessoa abriu hoje e devolve o que ela ainda não leu.
create function public.pulso() returns json
language plpgsql security definer set search_path to '' as $$
declare u uuid := auth.uid(); v_adm boolean := public.is_admin(); base timestamptz;
begin
  select created_at into base from public.profiles where id = u;
  if base is null then return '{}'::json; end if;
  insert into public.activity (user_id, dia) values (u, (now() at time zone 'America/Sao_Paulo')::date) on conflict do nothing;
  return (
    with coms as (select c.id, c.aberta from public.communities c where c.active and public.has_access(c.id)),
    areas as (
      select 'canal' area, null::text com, 'canal' tipo union all select 'gratis', null, 'gratis'
      union all select 'c:' || id || ':' || t, id, t from coms, unnest(array['conversa','avisos','materiais']) t
      union all select 'c:' || id || ':caixinha', id, 'caixinha' from coms where aberta),
    v as (select a.*, coalesce(r.seen_at, base) desde from areas a left join public.reads r on r.user_id = u and r.area = a.area)
    select coalesce(json_object_agg(area, n) filter (where n > 0), '{}'::json) from (
      select v.area, case v.tipo
        when 'canal' then (select count(*) from public.posts p where p.community_id is null and p.kind in ('aviso','audio','live','enquete') and p.created_at > v.desde and p.author_id is distinct from u)
        when 'gratis' then (select count(*) from public.posts p where p.community_id is null and p.kind = 'gratis' and p.created_at > v.desde and p.author_id is distinct from u)
        when 'avisos' then (select count(*) from public.posts p where p.community_id = v.com and p.kind <> 'material' and p.created_at > v.desde and p.author_id is distinct from u)
        when 'materiais' then (select count(*) from public.posts p where p.community_id = v.com and p.kind = 'material' and p.created_at > v.desde and p.author_id is distinct from u)
        when 'conversa' then (select count(*) from (select 1 from public.messages m where m.community_id = v.com and m.deleted_at is null and m.created_at > v.desde and m.user_id <> u limit 100) x)
        when 'caixinha' then case when v_adm then (select count(*) from public.questions q where q.community_id = v.com and q.answered_at is null and q.created_at > v.desde and q.user_id <> u)
          else (select count(*) from public.questions q where q.community_id = v.com and q.answered_at > v.desde) end
      end n from v) t);
end $$;

create function public.admin_medicao() returns json
language plpgsql stable security definer set search_path to '' as $$
declare h date := (now() at time zone 'America/Sao_Paulo')::date;
begin
  if not public.is_admin() then raise exception 'Só admin'; end if;
  return (
    with g as (select p.id, (p.created_at at time zone 'America/Sao_Paulo')::date entrou from public.profiles p where not exists (select 1 from public.admins a where a.user_id = p.id)),
    a as (select x.* from public.activity x join g on g.id = x.user_id),
    fez as (
      select user_id, created_at from public.messages union all select user_id, created_at from public.post_comments union all select user_id, created_at from public.post_likes
      union all select user_id, created_at from public.poll_votes union all select user_id, created_at from public.questions union all select user_id, created_at from public.question_votes)
    select json_build_object(
      'cadastros', (select count(*) from g),
      'hoje', (select count(*) from a where dia = h),
      'semana', (select count(distinct user_id) from a where dia > h - 7),
      'semana_antes', (select count(distinct user_id) from a where dia > h - 14 and dia <= h - 7),
      'participaram', (select count(distinct f.user_id) from fez f join g on g.id = f.user_id where f.created_at > now() - interval '7 days'),
      'push', (select count(distinct s.user_id) from public.push_subscriptions s join g on g.id = s.user_id),
      'sumidos', (select count(*) from g where entrou <= h - 14 and not exists (select 1 from a where a.user_id = g.id and a.dia > h - 14)),
      'desde', (select min(dia) from public.activity),
      'semanas', (select json_agg(json_build_object('ini', i, 'n', (select count(distinct user_id) from a where dia >= i and dia < i + 7)) order by i desc)
        from (select (date_trunc('week', h)::date - 7 * k) i from generate_series(0, 7) k) w where i + 6 >= coalesce((select min(dia) from public.activity), h))
    ));
end $$;

create function public.dono_da_pergunta(p_id uuid) returns table(community_id text, answer text, endpoint text, p256dh text, auth text)
language sql stable security definer set search_path to '' as $$
  select q.community_id, q.answer, s.endpoint, s.p256dh, s.auth from public.questions q join public.push_subscriptions s on s.user_id = q.user_id
  where q.id = p_id and q.answered_at is not null
$$;

revoke all on function public.votar(uuid,int), public.enquetes(uuid[]), public.perguntar(text,text), public.perguntas(text), public.votar_pergunta(uuid), public.responder_pergunta(uuid,text),
  public.apagar_pergunta(uuid), public.marcar_lido(text), public.pulso(), public.admin_medicao(), public.dono_da_pergunta(uuid) from public, anon, authenticated;
grant execute on function public.votar(uuid,int), public.enquetes(uuid[]), public.perguntar(text,text), public.perguntas(text), public.votar_pergunta(uuid), public.responder_pergunta(uuid,text),
  public.apagar_pergunta(uuid), public.marcar_lido(text), public.pulso(), public.admin_medicao() to authenticated;
grant execute on function public.dono_da_pergunta(uuid) to service_role;
