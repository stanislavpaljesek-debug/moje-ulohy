-- Spustiť ručne v SQL editore Supabase PO nasadení funkcií (zvlášť pre dev a prod).
-- Predtým uložte do Vault: project_url (https://<ref>.supabase.co) a internal_cron_secret (rovnaký ako INTERNAL_CRON_SECRET funkcie).
create extension if not exists pg_cron;
create extension if not exists pg_net;

select cron.schedule('outbox-worker', '* * * * *', $$
  select net.http_post(
    url := (select decrypted_secret from vault.decrypted_secrets where name = 'project_url') || '/functions/v1/outbox-worker',
    headers := jsonb_build_object(
      'content-type', 'application/json',
      'x-internal-secret', (select decrypted_secret from vault.decrypted_secrets where name = 'internal_cron_secret')),
    body := '{}'::jsonb
  );
$$);
