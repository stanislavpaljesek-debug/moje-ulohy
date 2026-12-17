-- Testy spracovania outboxu
\set QUIET on
create or replace function pg_temp.ok(cond boolean, msg text) returns void language plpgsql as $$
begin
  if cond is not true then raise exception 'TEST ZLYHAL: %', msg; end if;
  raise notice 'OK: %', msg;
end $$;

insert into auth.users values ('33333333-3333-3333-3333-333333333333') on conflict do nothing;
set role authenticated;
select set_config('request.jwt.claim.sub', '33333333-3333-3333-3333-333333333333', false);
insert into public.tasks(title, due_date) values ('Outbox test', current_date);
do $$ begin
  perform public.outbox_claim(5);
  raise exception 'klient môže volať outbox_claim';
exception when insufficient_privilege then raise notice 'OK: klient nemôže vyzdvihnúť outbox'; end $$;
reset role;

set role service_role;
select pg_temp.ok((select count(*) from public.outbox_claim(10) where entity_id = (select id from public.tasks where title='Outbox test')) = 1, 'service_role vyzdvihne položku');
select pg_temp.ok((select count(*) from public.outbox_claim(10)) = 0, 'vyzdvihnutá položka sa hneď znova nevydá (lease)');
select public.outbox_fail((select id from public.outbox where done_at is null order by id desc limit 1), 'test chyba');
select pg_temp.ok((select next_attempt_at > now() and last_error = 'test chyba' from public.outbox where done_at is null order by id desc limit 1), 'chyba odloží ďalší pokus');
select public.outbox_complete((select id from public.outbox where done_at is null order by id desc limit 1));
select pg_temp.ok((select count(*) from public.outbox where done_at is null and owner_id='33333333-3333-3333-3333-333333333333') = 0, 'dokončená položka je uzavretá');
reset role;
\echo 'VŠETKY TESTY OUTBOXU PREŠLI'
