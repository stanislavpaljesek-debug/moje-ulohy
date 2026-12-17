-- Testy základnej schémy. Spustenie: psql -v ON_ERROR_STOP=1 -f ... (chyba = neúspech testu)
\set QUIET on
create or replace function pg_temp.ok(cond boolean, msg text) returns void language plpgsql as $$
begin
  if cond is not true then raise exception 'TEST ZLYHAL: %', msg; end if;
  raise notice 'OK: %', msg;
end $$;

insert into auth.users values ('11111111-1111-1111-1111-111111111111'), ('22222222-2222-2222-2222-222222222222');

-- 1. Rozpoznanie čísiel objednávok
select pg_temp.ok(public.normalize_order_number('26VO0125') = '26VO0125', 'normalizácia 26VO0125');
select pg_temp.ok(public.normalize_order_number(' 26 vo-0125 ') = '26VO0125', 'normalizácia s medzerou, pomlčkou, malými písmenami');
select pg_temp.ok(public.normalize_order_number('26VO125') is null, '3-ciferné poradové číslo sa odmietne');
select pg_temp.ok(public.normalize_order_number('19VO0001') is null, 'rok pred 2020 sa odmietne');
select pg_temp.ok(public.normalize_order_number('99VO0001') is null, 'rok v budúcnosti sa odmietne');
select pg_temp.ok((select array_agg(x order by x) from public.extract_order_numbers(
  'Re: potvrdenie obj. 26VO0125 a 26-VO-0126, opakovane 26vo0125; faktúra 2026/0125; kód A26VO0127; 26VO01289') as t(x)) = array['26VO0125','26VO0126'],
  'extrakcia: viac čísiel, deduplikácia, ignoruje 2026/0125, A26VO0127 a 5-ciferné');
select pg_temp.ok(not exists(select 1 from public.extract_order_numbers('Dobrý deň, posielam ponuku')), 'text bez čísla');

-- 2. Práca ako používateľ A
set role authenticated;
select set_config('request.jwt.claim.sub', '11111111-1111-1111-1111-111111111111', false);

insert into public.suppliers(name, email_domains) values ('Hutník s.r.o.', '{hutnik.sk}');
insert into public.orders(order_number, supplier_id) select '26 VO 0125', id from public.suppliers;
select pg_temp.ok((select order_number_norm from public.orders) = '26VO0125', 'zákazka sa ukladá normalizovane');

do $$ begin
  insert into public.orders(order_number) values ('26VO0125');
  raise exception 'duplicita prešla';
exception when unique_violation then raise notice 'OK: duplicitná zákazka odmietnutá'; end $$;

insert into public.tasks(title, due_date, due_time, priority, order_id)
select 'Overiť termín dodania', current_date + 1, '10:00', 'vysoka', id from public.orders;
select pg_temp.ok((select count(*) from public.task_history) = 1, 'história: insert zapísaný');

update public.tasks set due_date = current_date + 3, updated_source = 'app';
select pg_temp.ok((select version from public.tasks) = 2, 'verzia sa zvýšila');
select pg_temp.ok((select changed_fields from public.task_history where operation='update') = array['due_date'], 'história: zmenené pole due_date');

-- História je iba na čítanie
do $$ begin
  update public.task_history set actor = 'system';
  raise exception 'úprava histórie prešla';
exception when insufficient_privilege then raise notice 'OK: história sa nedá meniť'; end $$;

-- Fyzické mazanie zakázané
do $$ begin
  delete from public.tasks;
  raise exception 'mazanie prešlo';
exception when raise_exception then
  if sqlerrm like 'Mazanie%' then raise notice 'OK: fyzické mazanie úlohy zakázané'; else raise; end if;
end $$;

-- Dedup kľúč
insert into public.tasks(title, dedup_key) values ('Z e-mailu', 'email:abc:odpoved');
do $$ begin
  insert into public.tasks(title, dedup_key) values ('Z e-mailu znova', 'email:abc:odpoved');
  raise exception 'duplicitná úloha prešla';
exception when unique_violation then raise notice 'OK: duplicitná úloha z e-mailu odmietnutá'; end $$;

-- Dokončenie nastaví completed_at
update public.tasks set status = 'dokoncena' where title = 'Overiť termín dodania';
select pg_temp.ok((select completed_at is not null from public.tasks where title = 'Overiť termín dodania'), 'dokončenie nastaví completed_at');
select pg_temp.ok((select color from public.v_tasks where title = 'Overiť termín dodania') = 'zelena', 'farba dokončenej úlohy = zelená');

-- Klient nevidí outbox
do $$ begin
  perform 1 from public.outbox;
  raise exception 'outbox je čitateľný';
exception when insufficient_privilege then raise notice 'OK: outbox je pre klienta neprístupný'; end $$;

-- 3. Používateľ B nevidí dáta A
select set_config('request.jwt.claim.sub', '22222222-2222-2222-2222-222222222222', false);
select pg_temp.ok((select count(*) from public.tasks) = 0, 'RLS: B nevidí úlohy A');
select pg_temp.ok((select count(*) from public.orders) = 0, 'RLS: B nevidí zákazky A');
update public.tasks set title = 'hack';
insert into public.orders(order_number) values ('26VO0125');  -- B môže mať vlastné číslo
select pg_temp.ok((select count(*) from public.orders) = 1, 'RLS: B má vlastnú zákazku s rovnakým číslom');

-- 4. anon nemá prístup
reset role;
set role anon;
do $$ begin
  perform 1 from public.tasks;
  raise exception 'anon číta úlohy';
exception when insufficient_privilege then raise notice 'OK: anon nemá prístup k úlohám'; end $$;
reset role;

select pg_temp.ok((select count(*) from public.tasks where title = 'hack') = 0, 'RLS: B nezmenil úlohu A');

-- 5. Outbox a ochrana proti cyklu (ako systém)
select pg_temp.ok((select count(*) from public.outbox where entity='task' and done_at is null) = 1,
  'outbox: 1 čakajúca položka na úlohu s termínom (zmeny zlúčené)');
update public.outbox set done_at = now();
update public.tasks set due_date = current_date + 5, updated_source = 'calendar' where title = 'Overiť termín dodania';
select pg_temp.ok((select count(*) from public.outbox where done_at is null) = 0, 'zmena z kalendára sa späť do kalendára neposiela');
select pg_temp.ok((select actor from public.task_history order by id desc limit 1) = 'calendar', 'história eviduje zdroj zmeny = calendar');
update public.tasks set status = 'zrusena', updated_source = 'app' where title = 'Overiť termín dodania';
select pg_temp.ok((select action from public.outbox where done_at is null) = 'delete', 'zrušenie úlohy -> odstránenie udalosti');

-- 6. Zaradenie e-mailov
set role authenticated;
select set_config('request.jwt.claim.sub', '11111111-1111-1111-1111-111111111111', false);
insert into public.emails(id, raw_sha256, source, subject, body_text, raw_storage_path) values
 ('aaaaaaaa-0000-0000-0000-000000000001', repeat('a',64), 'eml_export', 'Potvrdenie 26VO0125', 'Ďakujeme', 'archiv/emails/a.eml'),
 ('aaaaaaaa-0000-0000-0000-000000000002', repeat('b',64), 'eml_export', 'Cenová ponuka', 'bez čísla', 'archiv/emails/b.eml'),
 ('aaaaaaaa-0000-0000-0000-000000000003', repeat('c',64), 'eml_export', 'Faktúra', 'k objednávkam 26VO0125 a 26VO0999', 'archiv/emails/c.eml'),
 ('aaaaaaaa-0000-0000-0000-000000000004', repeat('d',64), 'eml_export', 'Dodací list', null, 'archiv/emails/d.eml');
update public.emails set attachments_text = 'Dodací list č. 88 k obj. 26 VO 0125' where id = 'aaaaaaaa-0000-0000-0000-000000000004';

select pg_temp.ok(public.assign_email_to_orders('aaaaaaaa-0000-0000-0000-000000000001') = 'zaradeny', 'e-mail s existujúcim číslom sa zaradí');
select pg_temp.ok(public.assign_email_to_orders('aaaaaaaa-0000-0000-0000-000000000002') = 'na_zaradenie', 'e-mail bez čísla -> NA_ZARADENIE');
select pg_temp.ok(public.assign_email_to_orders('aaaaaaaa-0000-0000-0000-000000000003') = 'na_zaradenie', 'neznáme číslo -> NA_ZARADENIE (bez automatického zakladania)');
select pg_temp.ok(public.assign_email_to_orders('aaaaaaaa-0000-0000-0000-000000000004') = 'zaradeny', 'číslo iba v prílohe sa nájde');
select pg_temp.ok(public.assign_email_to_orders('aaaaaaaa-0000-0000-0000-000000000003', true) = 'zaradeny', 's p_create_missing sa založí neoverená zákazka');
select pg_temp.ok((select count(*) from public.email_orders where email_id='aaaaaaaa-0000-0000-0000-000000000003') = 2, 'e-mail prepojený s 2 zákazkami bez kópie');
select pg_temp.ok((select verified from public.orders where order_number_norm='26VO0999') = false, 'automaticky založená zákazka je neoverená');
select pg_temp.ok(public.assign_email_to_orders('aaaaaaaa-0000-0000-0000-000000000001') = 'zaradeny'
  and (select count(*) from public.email_orders where email_id='aaaaaaaa-0000-0000-0000-000000000001') = 1, 'opakované spracovanie nevytvorí duplicitu');
do $$ begin
  insert into public.emails(raw_sha256, source, raw_storage_path) values (repeat('a',64), 'imap', 'x');
  raise exception 'duplicitný e-mail prešiel';
exception when unique_violation then raise notice 'OK: rovnaký e-mail sa druhýkrát neuloží'; end $$;
reset role;

\echo 'VŠETKY TESTY PREŠLI'
