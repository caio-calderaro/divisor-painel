-- Agendamentos. Antes de rodar, guarde no Vault (Supabase > Project Settings > Vault)
-- ou via SQL:
--   select vault.create_secret('https://<ref>.supabase.co', 'project_url');
--   select vault.create_secret('<mesmo valor do CRON_SECRET das Edge Functions>', 'cron_secret');

create extension if not exists pg_cron;
create extension if not exists pg_net;

create or replace function call_function(p_name text)
returns bigint
language sql
security definer
set search_path = public
as $$
  select net.http_post(
    url     := (select decrypted_secret from vault.decrypted_secrets where name = 'project_url')
               || '/functions/v1/' || p_name,
    headers := jsonb_build_object(
                 'content-type', 'application/json',
                 'x-cron-secret', (select decrypted_secret from vault.decrypted_secrets where name = 'cron_secret')),
    body    := '{}'::jsonb,
    timeout_milliseconds := 150000
  );
$$;
revoke all on function call_function(text) from public, anon, authenticated;

-- Envio: a cada minuto.
select cron.schedule('email-send-worker', '* * * * *', $$ select call_function('send-worker') $$);

-- Importação do AC: a cada minuto até terminar. Depois de import_state.finalize = done:
--   select cron.unschedule('email-import-ac');
select cron.schedule('email-import-ac', '* * * * *', $$ select call_function('import-ac') $$);
