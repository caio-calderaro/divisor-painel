-- E-mail e CPF deixam de ser legíveis por outros usuários (só id, nome e data).
revoke all on public.profiles from anon, authenticated;
grant select (id, name, created_at) on public.profiles to authenticated;
grant update (name) on public.profiles to authenticated;

-- Em mensagem e comentário, a única alteração permitida é apagar.
revoke update on public.messages, public.post_comments from anon, authenticated;
grant update (deleted_at) on public.messages, public.post_comments to authenticated;

-- Admin passa a ser a CONTA ativada, não quem tiver o e-mail.
alter table public.admins add column if not exists user_id uuid unique references auth.users(id) on delete set null;
create or replace function public.is_admin() returns boolean
language sql stable security definer set search_path to 'public' as $$
  select exists (select 1 from public.admins a where a.user_id = auth.uid())
$$;
create or replace function public.staff_ids() returns uuid[]
language sql stable security definer set search_path to 'public' as $$
  select coalesce(array_agg(a.user_id), '{}') from public.admins a where a.user_id is not null
$$;

create table if not exists privado.admin_ativacao (
  email text primary key, codigo_hash text not null, expira_em timestamptz not null
);
revoke all on privado.admin_ativacao from anon, authenticated;
create or replace function public.usar_ativacao(p_email text, p_codigo text) returns boolean
language plpgsql security definer set search_path to '' as $$
begin
  delete from privado.admin_ativacao
  where email = lower(p_email) and expira_em > now()
    and codigo_hash = encode(sha256(convert_to(p_codigo, 'UTF8')), 'hex');
  return found;
end $$;
revoke all on function public.usar_ativacao(text, text) from public, anon, authenticated;
grant execute on function public.usar_ativacao(text, text) to service_role;

-- Erros ao postar: "Grátis" e post sem título eram recusados.
alter table public.posts drop constraint posts_kind_check;
alter table public.posts add constraint posts_kind_check
  check (kind in ('aviso','audio','live','ferramenta','material','gratis'));
alter table public.posts alter column title drop not null;
