-- Grupo de toda a base: comunidade "aberta" libera qualquer pessoa com conta.
alter table public.communities add column aberta boolean not null default false;
insert into public.communities (id, name, description, aberta, sort) values ('geral', 'Grupo Caio Calderaro', 'O grupo de toda a base: avisos, conversa e materiais', true, 0);

create or replace function public.has_access(cid text) returns boolean
language sql stable security definer set search_path to 'public' as $$
  select public.is_admin()
  or (auth.uid() is not null and exists (select 1 from public.communities c where c.id = cid and c.aberta and c.active))
  or exists (
    select 1 from public.community_access ca
    where ca.community_id = cid and ca.email = public.current_email() and ca.revoked_at is null
      and (ca.cpf is null or ca.cpf = (select p.cpf from public.profiles p where p.id = auth.uid()))
  )
$$;

drop function public.minhas_comunidades();
create function public.minhas_comunidades() returns table(id text, name text, description text, sales_url text, sort integer, situacao text, aberta boolean)
language sql stable security definer set search_path to 'public' as $$
  select c.id, c.name, c.description, c.sales_url, c.sort,
    case
      when public.has_access(c.id) then 'liberada'
      when exists (select 1 from public.community_access ca where ca.community_id=c.id and ca.email=public.current_email() and ca.revoked_at is null) then 'precisa_cpf'
      else 'bloqueada' end, c.aberta
  from public.communities c where c.active order by c.sort, c.name
$$;
revoke all on function public.minhas_comunidades() from public, anon;
grant execute on function public.minhas_comunidades() to authenticated;

-- Onde qualquer um entra, só o admin manda link, e-mail ou telefone.
create function public.trava_golpe() returns trigger
language plpgsql security definer set search_path to '' as $$
declare v_com text; v_aberto boolean;
begin
  if tg_table_name = 'messages' then v_com := new.community_id;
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
revoke all on function public.trava_golpe() from public, anon, authenticated;
create trigger messages_trava_golpe before insert on public.messages for each row execute function public.trava_golpe();
create trigger comments_trava_golpe before insert on public.post_comments for each row execute function public.trava_golpe();

-- Quem recebe a notificação de um post, em lotes.
create function public.push_alvos(p_community text, p_depois text, p_limite int)
returns table(endpoint text, p256dh text, auth text)
language sql stable security definer set search_path to '' as $$
  select s.endpoint, s.p256dh, s.auth
  from public.push_subscriptions s join public.profiles p on p.id = s.user_id
  where s.endpoint > coalesce(p_depois, '') and (
    p_community is null
    or exists (select 1 from public.communities c where c.id = p_community and c.aberta)
    or exists (select 1 from public.admins a where a.user_id = p.id)
    or exists (select 1 from public.community_access ca where ca.community_id = p_community and ca.email = p.email and ca.revoked_at is null and (ca.cpf is null or ca.cpf = p.cpf)))
  order by s.endpoint limit p_limite
$$;
revoke all on function public.push_alvos(text, text, int) from public, anon, authenticated;
grant execute on function public.push_alvos(text, text, int) to service_role;
