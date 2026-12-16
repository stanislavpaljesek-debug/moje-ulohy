-- MOJE ÚLOHY – etapa 1: funkcie pre spracovateľa outboxu (volá iba Edge Function so service_role)
begin;

-- Vyzdvihne čakajúce položky; SKIP LOCKED zabráni dvojitému spracovaniu pri súbežných behoch.
create or replace function public.outbox_claim(p_limit int default 20, p_lease_seconds int default 120)
returns setof public.outbox
language sql security definer set search_path = public as $$
  update outbox o
     set attempts = o.attempts + 1,
         next_attempt_at = now() + make_interval(secs => p_lease_seconds)
   where o.id in (
     select id from outbox
      where done_at is null and next_attempt_at <= now()
      order by id
      limit p_limit
      for update skip locked)
  returning o.*;
$$;

create or replace function public.outbox_complete(p_id bigint)
returns void language sql security definer set search_path = public as $$
  update outbox set done_at = now(), last_error = null where id = p_id;
$$;

-- Exponenciálne čakanie: 1, 2, 4 … max 60 minút. Po 8 pokusoch zostane položka nespracovaná a hlási sa chyba.
create or replace function public.outbox_fail(p_id bigint, p_error text)
returns void language plpgsql security definer set search_path = public as $$
declare a int;
begin
  update outbox
     set last_error = left(p_error, 2000),
         next_attempt_at = case when attempts >= 8 then 'infinity'::timestamptz
                                else now() + make_interval(mins => least(60, power(2, greatest(attempts - 1, 0))::int)) end
   where id = p_id
  returning attempts into a;
  if a >= 8 then
    insert into sync_logs(owner_id, subsystem, direction, status, error_message, details)
    select owner_id, case target when 'calendar' then 'calendar' when 'fcm' then 'fcm' else 'webpush' end,
           'out', 'error', 'Položka outboxu zlyhala 8-krát, čaká na ručné riešenie', jsonb_build_object('outbox_id', id, 'error', p_error)
      from outbox where id = p_id;
  end if;
end $$;

revoke all on function public.outbox_claim(int, int), public.outbox_complete(bigint), public.outbox_fail(bigint, text) from public, anon, authenticated;
grant execute on function public.outbox_claim(int, int), public.outbox_complete(bigint), public.outbox_fail(bigint, text) to service_role;

commit;
