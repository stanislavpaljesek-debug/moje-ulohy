-- MOJE ÚLOHY – etapa 1: základná schéma
-- Cieľ: Supabase (PostgreSQL 15+). Spúšťať najprv v projekte DEV.
-- Obsah: enumy, tabuľky, indexy, ochrana proti duplicitám, história zmien,
--        outbox pre synchronizáciu, rozpoznanie čísiel objednávok RRVOXXXX, RLS.

begin;

create extension if not exists pgcrypto;

-- ---------------------------------------------------------------------------
-- 1. Enumy
-- ---------------------------------------------------------------------------
create type public.task_priority as enum ('kriticka', 'vysoka', 'normalna', 'nizka');
create type public.task_status   as enum ('nova', 'aktivna', 'caka_na_odpoved', 'caka_na_dodavku',
                                          'odlozena', 'dokoncena', 'zrusena');
create type public.task_type     as enum ('vseobecna', 'odpoved', 'dodavka', 'faktura', 'ponuka', 'ine');
create type public.change_source as enum ('app', 'widget', 'calendar', 'email', 'import', 'system');
create type public.order_kind    as enum ('objednavka_nakup', 'objednavka_predaj', 'zakazka');
create type public.order_status  as enum ('dopyt', 'ponuka', 'objednane', 'potvrdene', 'dodane',
                                          'fakturovane', 'uzavrete', 'zrusene');
create type public.email_status  as enum ('prijaty', 'analyzovany', 'zaradeny', 'na_zaradenie',
                                          'ignorovany', 'chyba');
create type public.doc_type      as enum ('dopyt', 'cenova_ponuka', 'objednavka', 'potvrdenie_objednavky',
                                          'faktura', 'dodaci_list', 'komunikacia', 'ina_priloha');
create type public.sync_state    as enum ('ok', 'pending_push', 'conflict', 'deleted_remote', 'error');
create type public.notif_kind    as enum ('blizi_sa', 'dnes', 'omeskana', 'zmena_terminu',
                                          'dolezita_caka', 'pripomienka', 'na_zaradenie', 'chyba_sync');
create type public.notif_channel as enum ('fcm', 'webpush', 'in_app');

-- ---------------------------------------------------------------------------
-- 2. Pomocné funkcie
-- ---------------------------------------------------------------------------
create or replace function public.set_updated_at() returns trigger
language plpgsql as $$
begin
  new.updated_at := now();
  return new;
end $$;

-- Normalizácia čísla objednávky: '26 vo-0125' -> '26VO0125'; neplatné -> null.
-- Formát RRVOXXXX: RR = rok (20 .. aktuálny rok + 1), VO, XXXX = presne 4 číslice.
create or replace function public.normalize_order_number(p text) returns text
language plpgsql stable as $$
declare
  m text[];
  yy int;
  max_yy int := (extract(year from (now() at time zone 'Europe/Bratislava'))::int % 100) + 1;
begin
  if p is null then return null; end if;
  m := regexp_match(p, '^\s*([0-9]{2})\s*[-/.]?\s*[Vv][Oo]\s*[-/.]?\s*([0-9]{4})\s*$');
  if m is null then return null; end if;
  yy := m[1]::int;
  if yy < 20 or yy > max_yy then return null; end if;
  return m[1] || 'VO' || m[2];
end $$;

-- Vyhľadanie všetkých čísiel objednávok v texte (predmet, telo, text príloh).
-- Deterministické: žiadny odhad, iba presný vzor. Vracia unikátne normalizované čísla.
create or replace function public.extract_order_numbers(p text) returns setof text
language sql stable as $$
  select distinct n
  from (
    select public.normalize_order_number(m[1] || 'VO' || m[2]) as n
    from regexp_matches(
           coalesce(p, ''),
           '(?<![0-9A-Za-z])([0-9]{2})\s?[-/.]?\s?[Vv][Oo]\s?[-/.]?\s?([0-9]{4})(?![0-9])',
           'g') as m
  ) s
  where n is not null
$$;

-- ---------------------------------------------------------------------------
-- 3. Číselníky a zákazky
-- ---------------------------------------------------------------------------
create table public.suppliers (
  id            uuid primary key default gen_random_uuid(),
  owner_id      uuid not null default auth.uid() references auth.users(id),
  name          text not null check (length(trim(name)) > 0),
  ico           text,
  dic           text,
  email_domains text[] not null default '{}',
  contacts      jsonb not null default '[]',
  notes         text,
  created_at    timestamptz not null default now(),
  updated_at    timestamptz not null default now(),
  deleted_at    timestamptz
);
create unique index suppliers_owner_ico_uq on public.suppliers(owner_id, ico) where ico is not null and deleted_at is null;
create unique index suppliers_owner_name_uq on public.suppliers(owner_id, lower(name)) where deleted_at is null;
create index suppliers_domains_gin on public.suppliers using gin(email_domains);

create table public.orders (
  id                     uuid primary key default gen_random_uuid(),
  owner_id               uuid not null default auth.uid() references auth.users(id),
  order_number           text not null,
  order_number_norm      text generated always as (upper(regexp_replace(order_number, '[\s\-/.]', '', 'g'))) stored,
  kind                   public.order_kind not null default 'objednavka_nakup',
  status                 public.order_status not null default 'objednane',
  supplier_id            uuid references public.suppliers(id),
  customer_name          text,
  expected_delivery_date date,
  value                  numeric(14,2),
  currency               char(3) default 'EUR',
  notes                  text,
  verified               boolean not null default true,   -- false = založená automaticky, čaká na potvrdenie
  created_source         public.change_source not null default 'app',
  created_at             timestamptz not null default now(),
  updated_at             timestamptz not null default now(),
  deleted_at             timestamptz
);
create unique index orders_owner_number_uq on public.orders(owner_id, order_number_norm) where deleted_at is null;
create index orders_supplier_idx on public.orders(supplier_id);
create index orders_status_idx on public.orders(owner_id, status) where deleted_at is null;

-- ---------------------------------------------------------------------------
-- 4. E-maily (etapa 5 – štruktúra pripravená už teraz)
-- ---------------------------------------------------------------------------
create table public.emails (
  id                 uuid primary key default gen_random_uuid(),
  owner_id           uuid not null default auth.uid() references auth.users(id),
  message_id         text,
  raw_sha256         text not null check (raw_sha256 ~ '^[0-9a-f]{64}$'),
  source             text not null check (source in ('imap', 'pop3', 'eml_export', 'manual')),
  source_uid         text,               -- IMAP UID / POP3 UIDL
  source_uidvalidity bigint,
  from_addr          text,
  to_addrs           text[] not null default '{}',
  cc_addrs           text[] not null default '{}',
  subject            text,
  sent_at            timestamptz,
  received_at        timestamptz,
  in_reply_to        text,
  thread_key         text,
  raw_storage_path   text not null,      -- origiál .eml, uložený raz
  body_text          text,
  attachments_text   text,               -- vytiahnutý text z PDF príloh (na rozpoznanie čísiel)
  processing_status  public.email_status not null default 'prijaty',
  classification     jsonb,
  reviewed_by_user   boolean not null default false,
  created_at         timestamptz not null default now(),
  updated_at         timestamptz not null default now()
);
create unique index emails_owner_msgid_uq on public.emails(owner_id, message_id) where message_id is not null;
create unique index emails_owner_sha_uq on public.emails(owner_id, raw_sha256);
create index emails_status_idx on public.emails(owner_id, processing_status);

create table public.attachments (
  id           uuid primary key default gen_random_uuid(),
  owner_id     uuid not null default auth.uid() references auth.users(id),
  email_id     uuid not null references public.emails(id),
  filename     text not null,
  mime         text,
  size_bytes   bigint,
  sha256       text not null check (sha256 ~ '^[0-9a-f]{64}$'),
  storage_path text not null,            -- archiv/prilohy/<sha256>, súbor raz
  created_at   timestamptz not null default now(),
  unique (email_id, sha256, filename)
);
create index attachments_sha_idx on public.attachments(owner_id, sha256);

create table public.email_orders (
  email_id          uuid not null references public.emails(id),
  order_id          uuid not null references public.orders(id),
  owner_id          uuid not null default auth.uid() references auth.users(id),
  link_type         text not null check (link_type in ('automaticky', 'manualny')),
  matched_number    text,
  confirmed_by_user boolean not null default false,
  created_at        timestamptz not null default now(),
  primary key (email_id, order_id)
);
create index email_orders_order_idx on public.email_orders(order_id);

create table public.documents (
  id            uuid primary key default gen_random_uuid(),
  owner_id      uuid not null default auth.uid() references auth.users(id),
  order_id      uuid not null references public.orders(id),
  email_id      uuid references public.emails(id),
  attachment_id uuid references public.attachments(id),
  doc_type      public.doc_type not null,
  doc_number    text,
  doc_date      date,
  created_at    timestamptz not null default now(),
  check (email_id is not null or attachment_id is not null)
);
create unique index documents_uq on public.documents(order_id, coalesce(attachment_id, email_id), doc_type);

-- ---------------------------------------------------------------------------
-- 5. Úlohy
-- ---------------------------------------------------------------------------
create sequence public.task_no_seq;

create table public.tasks (
  id              uuid primary key default gen_random_uuid(),
  owner_id        uuid not null default auth.uid() references auth.users(id),
  task_no         text not null default ('U-' || to_char(now() at time zone 'Europe/Bratislava', 'YYYY') || '-'
                                         || lpad(nextval('public.task_no_seq')::text, 5, '0')),
  title           text not null check (length(trim(title)) > 0),
  description     text,
  notes           text,
  order_id        uuid references public.orders(id),
  supplier_id     uuid references public.suppliers(id),
  priority        public.task_priority not null default 'normalna',
  status          public.task_status not null default 'aktivna',
  task_type       public.task_type not null default 'vseobecna',
  due_date        date,
  due_time        time,                  -- null = celodenná úloha
  duration_min    int not null default 30 check (duration_min between 5 and 1440),
  snoozed_until   timestamptz,
  completed_at    timestamptz,
  cancelled_at    timestamptz,
  source          public.change_source not null default 'app',
  source_email_id uuid references public.emails(id),
  dedup_key       text,
  version         int not null default 1,
  updated_source  public.change_source not null default 'app',
  created_at      timestamptz not null default now(),
  updated_at      timestamptz not null default now(),
  deleted_at      timestamptz,
  check (due_time is null or due_date is not null)
);
create unique index tasks_task_no_uq on public.tasks(task_no);
create unique index tasks_dedup_uq on public.tasks(owner_id, dedup_key) where dedup_key is not null;
create index tasks_due_idx on public.tasks(owner_id, due_date) where deleted_at is null;
create index tasks_status_idx on public.tasks(owner_id, status) where deleted_at is null;
create index tasks_order_idx on public.tasks(order_id);

-- Pripomienky pri úlohe (nastaviteľné; predvolené vloží aplikácia podľa nastavení).
create table public.task_reminders (
  id              uuid primary key default gen_random_uuid(),
  owner_id        uuid not null default auth.uid() references auth.users(id),
  task_id         uuid not null references public.tasks(id) on delete cascade,
  offset_minutes  int check (offset_minutes >= 0),  -- koľko minút pred termínom
  at_time         timestamptz,                      -- alebo presný čas
  repeat_minutes  int check (repeat_minutes is null or repeat_minutes >= 15),
  channels        public.notif_channel[] not null default '{fcm,webpush}',
  created_at      timestamptz not null default now(),
  check ((offset_minutes is null) <> (at_time is null))
);
create index task_reminders_task_idx on public.task_reminders(task_id);

-- ---------------------------------------------------------------------------
-- 6. História zmien úloh (plní ju trigger, klient ju nemôže meniť)
-- ---------------------------------------------------------------------------
create table public.task_history (
  id             bigint generated always as identity primary key,
  owner_id       uuid not null,
  task_id        uuid not null,
  changed_at     timestamptz not null default now(),
  actor          public.change_source not null,
  operation      text not null check (operation in ('insert', 'update', 'delete')),
  changed_fields text[] not null default '{}',
  old            jsonb,
  new            jsonb
);
create index task_history_task_idx on public.task_history(task_id, changed_at desc);
create index task_history_owner_idx on public.task_history(owner_id, changed_at desc);

-- ---------------------------------------------------------------------------
-- 7. Synchronizácia: Google Kalendár, outbox, logy, zariadenia, notifikácie
-- ---------------------------------------------------------------------------
create table public.calendar_sync (
  task_id            uuid primary key references public.tasks(id),
  owner_id           uuid not null default auth.uid() references auth.users(id),
  google_calendar_id text not null,
  google_event_id    text,
  html_link          text,
  etag               text,
  last_synced_hash   text,
  last_pushed_at     timestamptz,
  last_pulled_at     timestamptz,
  state              public.sync_state not null default 'pending_push',
  conflict           jsonb,             -- {pole: {app:…, calendar:…, app_at, calendar_at}}
  updated_at         timestamptz not null default now()
);
create unique index calendar_sync_event_uq on public.calendar_sync(google_calendar_id, google_event_id)
  where google_event_id is not null;

create table public.calendar_channels (
  id                 uuid primary key default gen_random_uuid(),
  owner_id           uuid not null references auth.users(id),
  google_calendar_id text not null,
  channel_id         text not null unique,
  resource_id        text,
  expiration         timestamptz,
  sync_token         text,
  created_at         timestamptz not null default now()
);

create table public.integrations (
  owner_id           uuid not null references auth.users(id),
  provider           text not null check (provider in ('google_calendar', 'imap')),
  vault_secret_id    uuid,             -- refresh token / heslo je vo Supabase Vault, nie tu
  account_label      text,
  calendar_id        text,             -- ID kalendára PRACOVNÉ ÚLOHY
  is_test_account    boolean not null default true,
  status             text not null default 'disconnected'
                     check (status in ('connected', 'disconnected', 'error', 'reauth_required')),
  updated_at         timestamptz not null default now(),
  primary key (owner_id, provider)
);

create table public.outbox (
  id              bigint generated always as identity primary key,
  owner_id        uuid not null,
  target          text not null check (target in ('calendar', 'fcm', 'webpush')),
  entity          text not null,
  entity_id       uuid not null,
  action          text not null check (action in ('upsert', 'delete', 'notify')),
  payload         jsonb not null default '{}',
  attempts        int not null default 0,
  next_attempt_at timestamptz not null default now(),
  last_error      text,
  done_at         timestamptz,
  created_at      timestamptz not null default now()
);
create index outbox_pending_idx on public.outbox(next_attempt_at) where done_at is null;
-- Jedna čakajúca položka na entitu a cieľ – opakované zmeny sa zlúčia (žiadne duplicitné udalosti).
create unique index outbox_pending_uq on public.outbox(target, entity, entity_id) where done_at is null;

create table public.devices (
  id          uuid primary key default gen_random_uuid(),
  owner_id    uuid not null default auth.uid() references auth.users(id),
  platform    text not null check (platform in ('android', 'web')),
  push_token  text not null,
  label       text,
  last_seen   timestamptz not null default now(),
  unique (owner_id, push_token)
);

create table public.notifications (
  id            uuid primary key default gen_random_uuid(),
  owner_id      uuid not null default auth.uid() references auth.users(id),
  task_id       uuid references public.tasks(id),
  kind          public.notif_kind not null,
  scheduled_for timestamptz not null,
  title         text not null,
  body          text,
  sent_at       timestamptz,
  read_at       timestamptz,
  created_at    timestamptz not null default now()
);
create unique index notifications_uq on public.notifications(owner_id, coalesce(task_id, '00000000-0000-0000-0000-000000000000'::uuid), kind, scheduled_for);

create table public.sync_logs (
  id            bigint generated always as identity primary key,
  owner_id      uuid,
  subsystem     text not null check (subsystem in ('calendar', 'email_imap', 'email_local', 'fcm', 'webpush', 'import', 'system')),
  direction     text check (direction in ('in', 'out', 'both')),
  started_at    timestamptz not null default now(),
  finished_at   timestamptz,
  status        text not null check (status in ('ok', 'warning', 'error')),
  items_in      int default 0,
  items_out     int default 0,
  error_message text,
  details       jsonb
);
create index sync_logs_recent_idx on public.sync_logs(owner_id, started_at desc);

create table public.ingest_keys (
  id         uuid primary key default gen_random_uuid(),
  owner_id   uuid not null references auth.users(id),
  key_hash   text not null unique,     -- sha256 kľúča lokálnej služby; kľúč samotný sa neukladá
  label      text not null,
  created_at timestamptz not null default now(),
  revoked_at timestamptz
);

-- ---------------------------------------------------------------------------
-- 8. Triggre: updated_at, verzia, história, outbox (s ochranou proti cyklu)
-- ---------------------------------------------------------------------------
create trigger suppliers_updated_at before update on public.suppliers for each row execute function public.set_updated_at();
create trigger orders_updated_at    before update on public.orders    for each row execute function public.set_updated_at();
create trigger emails_updated_at    before update on public.emails    for each row execute function public.set_updated_at();
create trigger calsync_updated_at   before update on public.calendar_sync for each row execute function public.set_updated_at();

create or replace function public.tasks_before_write() returns trigger
language plpgsql as $$
begin
  if tg_op = 'UPDATE' then
    if new.owner_id <> old.owner_id then
      raise exception 'owner_id sa nesmie meniť';
    end if;
    new.version    := old.version + 1;
    new.updated_at := now();
    new.task_no    := old.task_no;
    new.created_at := old.created_at;
  end if;
  -- stavové časové pečiatky
  if new.status = 'dokoncena' and (tg_op = 'INSERT' or old.status <> 'dokoncena') then
    new.completed_at := coalesce(new.completed_at, now());
  elsif new.status <> 'dokoncena' then
    new.completed_at := null;
  end if;
  if new.status = 'zrusena' and (tg_op = 'INSERT' or old.status <> 'zrusena') then
    new.cancelled_at := coalesce(new.cancelled_at, now());
  elsif new.status <> 'zrusena' then
    new.cancelled_at := null;
  end if;
  return new;
end $$;

create trigger tasks_before_write before insert or update on public.tasks
  for each row execute function public.tasks_before_write();

-- Polia, ktorých zmena sa má prejaviť v kalendári.
create or replace function public.task_calendar_fields(t public.tasks) returns jsonb
language sql immutable as $$
  select jsonb_build_object('title', t.title, 'due_date', t.due_date, 'due_time', t.due_time,
                            'duration_min', t.duration_min, 'status', t.status,
                            'order_id', t.order_id, 'deleted', t.deleted_at is not null)
$$;

create or replace function public.tasks_after_write() returns trigger
language plpgsql security definer set search_path = public as $$
declare
  fields text[];
  cal_changed boolean;
begin
  if tg_op = 'INSERT' then
    insert into task_history(owner_id, task_id, actor, operation, changed_fields, old, new)
    values (new.owner_id, new.id, new.updated_source, 'insert', '{}', null, to_jsonb(new));
    cal_changed := new.due_date is not null;
  else
    select coalesce(array_agg(n.key order by n.key), '{}') into fields
    from jsonb_each(to_jsonb(new)) n
    join jsonb_each(to_jsonb(old)) o using (key)
    where n.value is distinct from o.value
      and n.key not in ('updated_at', 'version', 'updated_source');
    if array_length(fields, 1) is null then
      return new;  -- nič podstatné sa nezmenilo
    end if;
    insert into task_history(owner_id, task_id, actor, operation, changed_fields, old, new)
    values (new.owner_id, new.id, new.updated_source, 'update', fields, to_jsonb(old), to_jsonb(new));
    cal_changed := task_calendar_fields(new) is distinct from task_calendar_fields(old);
  end if;

  -- Ochrana proti cyklu: zmena, ktorá prišla z kalendára, sa do kalendára späť neposiela.
  if cal_changed and new.updated_source <> 'calendar' then
    insert into outbox(owner_id, target, entity, entity_id, action, payload)
    values (new.owner_id, 'calendar', 'task', new.id,
            case when new.deleted_at is not null or new.status = 'zrusena' then 'delete' else 'upsert' end,
            task_calendar_fields(new))
    on conflict (target, entity, entity_id) where done_at is null
    do update set action = excluded.action, payload = excluded.payload,
                  attempts = 0, next_attempt_at = now(), last_error = null;
  end if;
  return new;
end $$;

create trigger tasks_after_write after insert or update on public.tasks
  for each row execute function public.tasks_after_write();

-- Fyzické mazanie úloh je zakázané; používa sa deleted_at (mäkké mazanie).
create or replace function public.forbid_delete() returns trigger
language plpgsql as $$
begin
  raise exception 'Mazanie z tabuľky % je zakázané, použite deleted_at', tg_table_name;
end $$;
create trigger tasks_no_delete  before delete on public.tasks  for each row execute function public.forbid_delete();
create trigger orders_no_delete before delete on public.orders for each row execute function public.forbid_delete();
create trigger emails_no_delete before delete on public.emails for each row execute function public.forbid_delete();

-- ---------------------------------------------------------------------------
-- 9. Zaradenie e-mailu k zákazkám (deterministické, bez odhadu)
-- ---------------------------------------------------------------------------
-- Pravidlá:
--  * čísla RRVOXXXX sa hľadajú v predmete, tele a texte príloh,
--  * e-mail sa prepojí so všetkými nájdenými existujúcimi zákazkami (môže ich byť viac),
--  * nájdené číslo bez zákazky: p_create_missing=false -> NA_ZARADENIE;
--    p_create_missing=true -> založí sa zákazka s verified=false,
--  * žiadne číslo -> NA_ZARADENIE.
create or replace function public.assign_email_to_orders(p_email_id uuid, p_create_missing boolean default false)
returns public.email_status
language plpgsql security invoker set search_path = public as $$
declare
  e emails%rowtype;
  num text;
  oid uuid;
  found_any boolean := false;
  missing boolean := false;
  result email_status;
begin
  select * into e from emails where id = p_email_id for update;
  if not found then raise exception 'E-mail % neexistuje', p_email_id; end if;

  for num in select extract_order_numbers(concat_ws(E'\n', e.subject, e.body_text, e.attachments_text)) loop
    found_any := true;
    select id into oid from orders
     where owner_id = e.owner_id and order_number_norm = num and deleted_at is null;
    if oid is null and p_create_missing then
      insert into orders(owner_id, order_number, verified, created_source)
      values (e.owner_id, num, false, 'email') returning id into oid;
    end if;
    if oid is null then
      missing := true;
    else
      insert into email_orders(email_id, order_id, owner_id, link_type, matched_number)
      values (e.id, oid, e.owner_id, 'automaticky', num)
      on conflict do nothing;
    end if;
    oid := null;
  end loop;

  result := case when found_any and not missing then 'zaradeny' else 'na_zaradenie' end::email_status;
  update emails set processing_status = result where id = e.id;
  return result;
end $$;

-- ---------------------------------------------------------------------------
-- 10. Pohľady
-- ---------------------------------------------------------------------------
-- Farebný stav úlohy: cervena / oranzova / zelena / modra / siva
create or replace view public.v_tasks with (security_invoker = true) as
select t.*,
       o.order_number_norm as order_number,
       case
         when t.status = 'dokoncena' then 'zelena'
         when t.status in ('caka_na_odpoved', 'caka_na_dodavku', 'odlozena', 'zrusena') then 'siva'
         when t.priority = 'kriticka'
           or t.due_date < (now() at time zone 'Europe/Bratislava')::date
           or (t.due_date = (now() at time zone 'Europe/Bratislava')::date
               and t.due_time is not null
               and t.due_time < (now() at time zone 'Europe/Bratislava')::time) then 'cervena'
         when t.due_date <= (now() at time zone 'Europe/Bratislava')::date + 2 then 'oranzova'
         else 'modra'
       end as color,
       (t.status not in ('dokoncena', 'zrusena')
        and t.due_date < (now() at time zone 'Europe/Bratislava')::date) as is_overdue
from public.tasks t
left join public.orders o on o.id = t.order_id
where t.deleted_at is null;

create or replace view public.v_na_zaradenie with (security_invoker = true) as
select * from public.emails where processing_status = 'na_zaradenie' order by received_at desc;

-- ---------------------------------------------------------------------------
-- 11. RLS – každý vidí iba svoje dáta; anon nemá prístup nikam
-- ---------------------------------------------------------------------------
do $$
declare t text;
begin
  foreach t in array array['suppliers','orders','emails','attachments','email_orders','documents',
                           'tasks','task_reminders','calendar_sync','devices','notifications']
  loop
    execute format('alter table public.%I enable row level security', t);
    execute format('create policy %I on public.%I for all to authenticated
                    using (owner_id = auth.uid()) with check (owner_id = auth.uid())', t || '_owner', t);
  end loop;

  -- len na čítanie pre klienta, zápis iba triggre / Edge Functions (service_role)
  foreach t in array array['task_history','sync_logs','integrations']
  loop
    execute format('alter table public.%I enable row level security', t);
    execute format('create policy %I on public.%I for select to authenticated
                    using (owner_id = auth.uid())', t || '_owner_read', t);
  end loop;

  -- bez prístupu pre klienta
  foreach t in array array['outbox','calendar_channels','ingest_keys']
  loop
    execute format('alter table public.%I enable row level security', t);
  end loop;
end $$;

revoke all on all tables in schema public from anon;
revoke insert, update, delete on public.task_history, public.sync_logs, public.integrations from authenticated;
revoke all on public.outbox, public.calendar_channels, public.ingest_keys from authenticated;
grant usage on sequence public.task_no_seq to authenticated;

commit;
