-- Parqo database schema
-- Run this once in Supabase: Project -> SQL Editor -> New query -> paste -> Run.
-- Safe to re-run: every statement is idempotent (if-not-exists / drop-if-exists).

create extension if not exists "pgcrypto";

create table if not exists spots (
  id uuid primary key default gen_random_uuid(),
  name text not null,
  lat double precision not null,
  lng double precision not null,
  ownership text not null check (ownership in ('public', 'private')),
  type text not null,
  price_per_hour integer not null default 0,
  price_note text not null default '',
  charging boolean not null default false,
  connector_type text,
  charging_speed_kw double precision,
  -- {"days": [1,2,3,4,5], "start": "09:00", "end": "18:00"} or null = always
  -- available. Only meaningful for private (owner-rented) spots.
  availability jsonb,
  verified boolean not null default false,
  status text not null default 'unknown' check (status in ('open', 'limited', 'full', 'unknown')),
  status_updated_at timestamptz not null default now(),
  created_at timestamptz not null default now()
);

-- Adds these columns if you already ran an earlier version of this script.
alter table spots add column if not exists connector_type text;
alter table spots add column if not exists charging_speed_kw double precision;
alter table spots add column if not exists availability jsonb;

-- Every status report a driver submits. Kept as its own table (rather than
-- just overwriting a field on spots) so we have a real history to build
-- reporter trust/reputation scoring on later.
create table if not exists reports (
  id uuid primary key default gen_random_uuid(),
  spot_id uuid not null references spots(id) on delete cascade,
  status text not null check (status in ('open', 'limited', 'full', 'unknown')),
  -- A per-browser pseudonymous id (not an account) — lets us count how many
  -- distinct devices agree on a status without needing real user auth.
  reporter_device_id text,
  -- Where the reporter was when they submitted. The rules below only accept
  -- reports from drivers within 1 km of the spot.
  reporter_lat double precision,
  reporter_lng double precision,
  created_at timestamptz not null default now()
);

alter table reports add column if not exists reporter_device_id text;
alter table reports add column if not exists reporter_lat double precision;
alter table reports add column if not exists reporter_lng double precision;

create index if not exists reports_spot_id_idx on reports (spot_id);
create index if not exists reports_spot_status_created_idx on reports (spot_id, status, created_at);

-- Great-circle distance in km between two lat/lng points.
create or replace function haversine_km(
  lat1 double precision, lng1 double precision,
  lat2 double precision, lng2 double precision
) returns double precision language sql immutable as $$
  select 6371 * 2 * asin(least(1, sqrt(
    power(sin(radians(lat2 - lat1) / 2), 2) +
    cos(radians(lat1)) * cos(radians(lat2)) * power(sin(radians(lng2 - lng1) / 2), 2)
  )));
$$;

-- Anti-abuse rules for reports. Runs before every insert and rejects with a
-- "parqo:<reason>" message that the app turns into a friendly explanation.
--   * a device id and the reporter's location are required
--   * the reporter must be within 1 km of the spot
--   * one report per device per spot every 2 minutes
--   * at most 20 reports per device per hour
-- The server also stamps created_at so clients can't back- or post-date.
-- security definer so the counting queries are not filtered by row security.
create or replace function enforce_report_rules() returns trigger
language plpgsql security definer set search_path = public as $$
declare
  spot_lat double precision;
  spot_lng double precision;
begin
  if new.reporter_device_id is null or char_length(new.reporter_device_id) < 8 then
    raise exception 'parqo:device_required';
  end if;
  if new.status = 'unknown' then
    raise exception 'parqo:invalid_status';
  end if;
  if new.reporter_lat is null or new.reporter_lng is null then
    raise exception 'parqo:location_required';
  end if;

  select lat, lng into spot_lat, spot_lng from spots where id = new.spot_id;
  if not found then
    raise exception 'parqo:spot_not_found';
  end if;

  if haversine_km(new.reporter_lat, new.reporter_lng, spot_lat, spot_lng) > 1.0 then
    raise exception 'parqo:too_far';
  end if;

  if exists (
    select 1 from reports
    where reporter_device_id = new.reporter_device_id
      and spot_id = new.spot_id
      and created_at > now() - interval '2 minutes'
  ) then
    raise exception 'parqo:rate_limited_spot';
  end if;

  if (
    select count(*) from reports
    where reporter_device_id = new.reporter_device_id
      and created_at > now() - interval '1 hour'
  ) >= 20 then
    raise exception 'parqo:rate_limited_device';
  end if;

  new.created_at := now();
  return new;
end;
$$;

drop trigger if exists reports_enforce_rules on reports;
create trigger reports_enforce_rules
  before insert on reports
  for each row execute function enforce_report_rules();

-- Keep spots.status in sync with the latest report automatically.
-- security definer: clients have no UPDATE policy on spots, so this trigger
-- must run with the table owner's rights or the status would never change.
create or replace function apply_report() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  update spots
  set status = new.status, status_updated_at = new.created_at
  where id = new.spot_id;
  return new;
end;
$$;

drop trigger if exists reports_apply_report on reports;
create trigger reports_apply_report
  after insert on reports
  for each row execute function apply_report();

-- Spots suggested by users. They land here as "pending" and only reach the
-- map when a maintainer approves them (see approve_suggestion below).
create table if not exists spot_suggestions (
  id uuid primary key default gen_random_uuid(),
  name text not null check (char_length(name) between 3 and 120),
  -- Delhi-NCR service area.
  lat double precision not null check (lat between 28.2 and 29.0),
  lng double precision not null check (lng between 76.7 and 77.7),
  ownership text not null check (ownership in ('public', 'private')),
  type text not null check (char_length(type) between 3 and 60),
  price_per_hour integer not null check (price_per_hour between 0 and 500),
  price_note text not null default '' check (char_length(price_note) <= 160),
  charging boolean not null default false,
  connector_type text,
  charging_speed_kw double precision check (charging_speed_kw is null or (charging_speed_kw > 0 and charging_speed_kw <= 350)),
  availability jsonb,
  submitter_device_id text not null,
  status text not null default 'pending' check (status in ('pending', 'approved', 'rejected')),
  created_at timestamptz not null default now()
);

create index if not exists spot_suggestions_device_created_idx
  on spot_suggestions (submitter_device_id, created_at);

-- At most 5 suggestions per device per day; always enters as pending.
create or replace function enforce_suggestion_rules() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if new.submitter_device_id is null or char_length(new.submitter_device_id) < 8 then
    raise exception 'parqo:device_required';
  end if;
  if (
    select count(*) from spot_suggestions
    where submitter_device_id = new.submitter_device_id
      and created_at > now() - interval '1 day'
  ) >= 5 then
    raise exception 'parqo:suggestion_limit';
  end if;
  new.status := 'pending';
  new.created_at := now();
  return new;
end;
$$;

drop trigger if exists spot_suggestions_enforce_rules on spot_suggestions;
create trigger spot_suggestions_enforce_rules
  before insert on spot_suggestions
  for each row execute function enforce_suggestion_rules();

-- Maintainer tool: run in the SQL editor to publish a reviewed suggestion.
--   select approve_suggestion('<suggestion id>');
-- New spots start unverified with an unknown status.
create or replace function approve_suggestion(suggestion_id uuid) returns uuid
language plpgsql security definer set search_path = public as $$
declare
  new_id uuid;
begin
  insert into spots (
    name, lat, lng, ownership, type, price_per_hour, price_note,
    charging, connector_type, charging_speed_kw, availability, verified, status
  )
  select
    name, lat, lng, ownership, type, price_per_hour, price_note,
    charging, connector_type, charging_speed_kw, availability, false, 'unknown'
  from spot_suggestions
  where id = suggestion_id and status = 'pending'
  returning id into new_id;

  if new_id is null then
    raise exception 'suggestion not found or not pending';
  end if;

  update spot_suggestions set status = 'approved' where id = suggestion_id;
  return new_id;
end;
$$;

revoke all on function approve_suggestion(uuid) from public, anon, authenticated;

-- Row Level Security: anyone can read spots/reports, anyone can add a
-- report (this is a crowdsourced app), but spots can only be edited via
-- the trigger above, not directly by clients.
alter table spots enable row level security;
alter table reports enable row level security;

drop policy if exists "Public read spots" on spots;
create policy "Public read spots" on spots for select using (true);

drop policy if exists "Public read reports" on reports;
create policy "Public read reports" on reports for select using (true);

drop policy if exists "Public insert reports" on reports;
create policy "Public insert reports" on reports for insert with check (true);

-- Suggestions can be submitted by anyone but are never publicly readable,
-- so there is intentionally no select policy: maintainers review them in
-- the Supabase dashboard.
alter table spot_suggestions enable row level security;

drop policy if exists "Public insert suggestions" on spot_suggestions;
create policy "Public insert suggestions" on spot_suggestions for insert with check (true);

-- Let the app receive live updates when anyone reports a status change.
-- (Wrapped so re-running this script doesn't error if it's already added.)
do $$
begin
  alter publication supabase_realtime add table spots;
exception
  when duplicate_object then null;
end $$;

-- Initial catalogue of Delhi listings. Pricing follows published tariff
-- categories (NDMC ₹20/hr up to 5 hrs then ₹100 flat; MCD standard ₹20/hr,
-- ₹100/day cap; MCD premium Karol Bagh site tiered from ₹40; posted mall
-- tariffs). Private listings are owner-set, not government rates.
-- Every listing starts unverified with an unknown status: status comes from
-- driver reports, and "verified" should only be set after a maintainer has
-- checked the location and tariff. Guarded on the spot name so re-running
-- the script won't duplicate rows.
insert into spots (
  name, lat, lng, ownership, type, price_per_hour, price_note,
  charging, connector_type, charging_speed_kw, availability, verified, status
)
select * from (values
  ('Connaught Place — Inner Circle', 28.6315, 77.2167, 'public', 'Multilevel parking', 20, '₹20/hr up to 5 hrs, ₹100 flat beyond (NDMC rate)', true, 'Type 2 (AC)', 7, null::jsonb, false, 'unknown'),
  ('Khan Market', 28.6001, 77.2276, 'public', 'Surface lot', 20, '₹20/hr up to 5 hrs, ₹100 flat beyond (NDMC rate)', false, null, null, null::jsonb, false, 'unknown'),
  ('Hauz Khas Village', 28.5535, 77.1892, 'public', 'On-street parking', 20, '₹20/hr, ₹100 max per day (MCD standard rate)', false, null, null, null::jsonb, false, 'unknown'),
  ('Select Citywalk, Saket', 28.5286, 77.2192, 'public', 'Basement parking', 25, '₹100 for the first 4 hrs, ₹20/hr after (mall tariff)', true, 'CCS2 (DC fast)', 30, null::jsonb, false, 'unknown'),
  ('India Gate Lawns', 28.6129, 77.2295, 'public', 'Surface lot', 0, 'Free — DDA-maintained public lawns', false, null, null, null::jsonb, false, 'unknown'),
  ('Karol Bagh Market', 28.6519, 77.1909, 'public', 'On-street parking', 40, '₹40 for hour 1, rising to ₹70 by hour 5, ₹300 max/day (MCD premium site)', false, null, null, null::jsonb, false, 'unknown'),
  ('Nehru Place', 28.5487, 77.2519, 'public', 'Multilevel parking', 30, '≈₹30/hr (MCD multilevel site, commercial district rate)', true, 'Type 2 (AC)', 7, null::jsonb, false, 'unknown'),
  ('Lajpat Nagar Central Market', 28.5677, 77.2431, 'public', 'On-street parking', 20, '₹20/hr, ₹100 max per day (MCD standard rate)', false, null, null, null::jsonb, false, 'unknown'),
  ('Panchsheel Enclave — Resident Driveway', 28.5525, 77.2001, 'private', 'Private driveway', 15, '₹15/hr — set by the owner', false, null, null, '{"days":[1,2,3,4,5],"start":"09:00","end":"18:00"}'::jsonb, false, 'unknown'),
  ('Vasant Vihar — Society Slot', 28.559, 77.1591, 'private', 'Private society parking', 25, '₹25/hr — set by the owner', true, 'Bharat AC-001', 3.3, '{"days":[0,1,2,3,4,5,6],"start":"08:00","end":"22:00"}'::jsonb, false, 'unknown'),
  ('Chandni Chowk', 28.6506, 77.2303, 'public', 'On-street parking', 20, '₹20/hr, ₹100 max per day (MCD standard rate)', false, null, null, null::jsonb, false, 'unknown'),
  ('Red Fort', 28.6559, 77.2415, 'public', 'Surface lot', 20, '₹20/hr (ASI-managed monument parking)', false, null, null, null::jsonb, false, 'unknown'),
  ('Paharganj Main Bazaar', 28.6448, 77.2167, 'public', 'On-street parking', 20, '₹20/hr, ₹100 max per day (MCD standard rate)', false, null, null, null::jsonb, false, 'unknown'),
  ('ITO', 28.6289, 77.241, 'public', 'Multilevel parking', 30, '≈₹30/hr (MCD multilevel site, commercial district rate)', false, null, null, null::jsonb, false, 'unknown'),
  ('Palika Bazaar, Connaught Place', 28.6321, 77.2197, 'public', 'Basement parking', 25, '₹100 for the first 4 hrs, ₹20/hr after (mall tariff)', true, 'Type 2 (AC)', 7, null::jsonb, false, 'unknown'),
  ('Jama Masjid', 28.6507, 77.2334, 'public', 'On-street parking', 20, '₹20/hr, ₹100 max per day (MCD standard rate)', false, null, null, null::jsonb, false, 'unknown'),
  ('Kamla Nagar Market', 28.6813, 77.2077, 'public', 'On-street parking', 20, '₹20/hr, ₹100 max per day (MCD standard rate)', false, null, null, null::jsonb, false, 'unknown'),
  ('Sadar Bazaar', 28.6608, 77.2107, 'public', 'On-street parking', 20, '₹20/hr, ₹100 max per day (MCD standard rate)', false, null, null, null::jsonb, false, 'unknown'),
  ('GTB Nagar Market', 28.6997, 77.2065, 'public', 'On-street parking', 20, '₹20/hr, ₹100 max per day (MCD standard rate)', false, null, null, null::jsonb, false, 'unknown'),
  ('Model Town Market', 28.7115, 77.1912, 'public', 'Surface lot', 20, '₹20/hr, ₹100 max per day (MCD standard rate)', false, null, null, null::jsonb, false, 'unknown'),
  ('Civil Lines', 28.6775, 77.2213, 'public', 'On-street parking', 20, '₹20/hr, ₹100 max per day (MCD standard rate)', false, null, null, null::jsonb, false, 'unknown'),
  ('Green Park Market', 28.5588, 77.2064, 'public', 'On-street parking', 20, '₹20/hr, ₹100 max per day (MCD standard rate)', false, null, null, null::jsonb, false, 'unknown'),
  ('GK-1 M Block Market', 28.5622, 77.2416, 'public', 'Surface lot', 30, '≈₹30/hr (MCD multilevel site, commercial district rate)', true, 'Type 2 (AC)', 7, null::jsonb, false, 'unknown'),
  ('GK-2 Market', 28.5495, 77.2493, 'public', 'On-street parking', 20, '₹20/hr, ₹100 max per day (MCD standard rate)', false, null, null, null::jsonb, false, 'unknown'),
  ('Saket District Centre', 28.5232, 77.2168, 'public', 'Multilevel parking', 30, '≈₹30/hr (MCD multilevel site, commercial district rate)', true, 'CCS2 (DC fast)', 30, null::jsonb, false, 'unknown'),
  ('Malviya Nagar Market', 28.5307, 77.2093, 'public', 'On-street parking', 20, '₹20/hr, ₹100 max per day (MCD standard rate)', false, null, null, null::jsonb, false, 'unknown'),
  ('Sarojini Nagar Market', 28.5768, 77.1963, 'public', 'On-street parking', 20, '₹20/hr, ₹100 max per day (MCD standard rate)', false, null, null, null::jsonb, false, 'unknown'),
  ('Defence Colony Market', 28.5735, 77.232, 'public', 'Surface lot', 20, '₹20/hr, ₹100 max per day (MCD standard rate)', false, null, null, null::jsonb, false, 'unknown'),
  ('Vasant Kunj — Ambience Mall', 28.5245, 77.159, 'public', 'Basement parking', 25, '₹100 for the first 4 hrs, ₹20/hr after (mall tariff)', true, 'CCS2 (DC fast)', 30, null::jsonb, false, 'unknown'),
  ('Chattarpur', 28.4989, 77.175, 'public', 'On-street parking', 20, '₹20/hr, ₹100 max per day (MCD standard rate)', false, null, null, null::jsonb, false, 'unknown'),
  ('Qutub Minar', 28.5245, 77.1855, 'public', 'Surface lot', 20, '₹20/hr (ASI-managed monument parking)', false, null, null, null::jsonb, false, 'unknown'),
  ('Laxmi Nagar Market', 28.6345, 77.2767, 'public', 'On-street parking', 20, '₹20/hr, ₹100 max per day (MCD standard rate)', false, null, null, null::jsonb, false, 'unknown'),
  ('Preet Vihar Market', 28.6353, 77.2949, 'public', 'On-street parking', 20, '₹20/hr, ₹100 max per day (MCD standard rate)', false, null, null, null::jsonb, false, 'unknown'),
  ('Mayur Vihar Phase 1 Market', 28.6096, 77.2934, 'public', 'Surface lot', 20, '₹20/hr, ₹100 max per day (MCD standard rate)', false, null, null, null::jsonb, false, 'unknown'),
  ('Anand Vihar ISBT', 28.6469, 77.3152, 'public', 'Multilevel parking', 30, '≈₹30/hr (MCD multilevel site, commercial district rate)', false, null, null, null::jsonb, false, 'unknown'),
  ('Yamuna Bank', 28.6169, 77.274, 'public', 'Surface lot', 0, 'Free — DDA-maintained public grounds', false, null, null, null::jsonb, false, 'unknown'),
  ('Rajouri Garden Market', 28.6467, 77.1201, 'public', 'On-street parking', 20, '₹20/hr, ₹100 max per day (MCD standard rate)', false, null, null, null::jsonb, false, 'unknown'),
  ('Janakpuri District Centre', 28.6219, 77.0895, 'public', 'Multilevel parking', 30, '≈₹30/hr (MCD multilevel site, commercial district rate)', true, 'Type 2 (AC)', 7, null::jsonb, false, 'unknown'),
  ('Tilak Nagar Market', 28.6414, 77.0917, 'public', 'On-street parking', 20, '₹20/hr, ₹100 max per day (MCD standard rate)', false, null, null, null::jsonb, false, 'unknown'),
  ('Punjabi Bagh Market', 28.6692, 77.1315, 'public', 'On-street parking', 20, '₹20/hr, ₹100 max per day (MCD standard rate)', false, null, null, null::jsonb, false, 'unknown'),
  ('Paschim Vihar Market', 28.6692, 77.101, 'public', 'On-street parking', 20, '₹20/hr, ₹100 max per day (MCD standard rate)', false, null, null, null::jsonb, false, 'unknown'),
  ('Dwarka Sector 21', 28.5522, 77.0589, 'public', 'Surface lot', 20, '₹20/hr, ₹100 max per day (MCD standard rate)', false, null, null, null::jsonb, false, 'unknown'),
  ('Dwarka Sector 10 Market', 28.5921, 77.0498, 'public', 'On-street parking', 20, '₹20/hr, ₹100 max per day (MCD standard rate)', false, null, null, null::jsonb, false, 'unknown'),
  ('Pitampura — Netaji Subhash Place', 28.6984, 77.15, 'public', 'Multilevel parking', 30, '≈₹30/hr (MCD multilevel site, commercial district rate)', true, 'Type 2 (AC)', 7, null::jsonb, false, 'unknown'),
  ('Rohini Sector 7 Market', 28.7136, 77.1188, 'public', 'On-street parking', 20, '₹20/hr, ₹100 max per day (MCD standard rate)', false, null, null, null::jsonb, false, 'unknown'),
  ('Shalimar Bagh Market', 28.7145, 77.1642, 'public', 'On-street parking', 20, '₹20/hr, ₹100 max per day (MCD standard rate)', false, null, null, null::jsonb, false, 'unknown'),
  ('Ashok Vihar Market', 28.695, 77.181, 'public', 'On-street parking', 20, '₹20/hr, ₹100 max per day (MCD standard rate)', false, null, null, null::jsonb, false, 'unknown'),
  ('Yamuna Vihar Market', 28.6935, 77.2711, 'public', 'On-street parking', 20, '₹20/hr, ₹100 max per day (MCD standard rate)', false, null, null, null::jsonb, false, 'unknown'),
  ('Shahdara Market', 28.6692, 77.2897, 'public', 'On-street parking', 20, '₹20/hr, ₹100 max per day (MCD standard rate)', false, null, null, null::jsonb, false, 'unknown'),
  ('Dilli Haat, INA', 28.5732, 77.2069, 'public', 'Surface lot', 30, '≈₹30/hr (MCD multilevel site, commercial district rate)', false, null, null, null::jsonb, false, 'unknown'),
  ('AIIMS Area', 28.5672, 77.21, 'public', 'On-street parking', 20, '₹20/hr, ₹100 max per day (MCD standard rate)', false, null, null, null::jsonb, false, 'unknown'),
  ('Chanakyapuri', 28.5933, 77.1885, 'public', 'Surface lot', 0, 'Free — DDA-maintained public grounds', false, null, null, null::jsonb, false, 'unknown'),
  ('R K Puram Sector 5 Market', 28.565, 77.177, 'public', 'On-street parking', 20, '₹20/hr, ₹100 max per day (MCD standard rate)', false, null, null, null::jsonb, false, 'unknown'),
  ('Vikaspuri District Centre', 28.6377, 77.0688, 'public', 'Multilevel parking', 30, '≈₹30/hr (MCD multilevel site, commercial district rate)', false, null, null, null::jsonb, false, 'unknown'),
  ('Uttam Nagar Market', 28.6193, 77.0587, 'public', 'On-street parking', 20, '₹20/hr, ₹100 max per day (MCD standard rate)', false, null, null, null::jsonb, false, 'unknown'),
  ('GK-2 — Resident Driveway', 28.5502, 77.2465, 'private', 'Private driveway', 15, '₹15/hr — set by the owner', false, null, null, '{"days":[1,2,3,4,5],"start":"09:00","end":"18:00"}'::jsonb, false, 'unknown'),
  ('Vasant Kunj — Society Slot', 28.527, 77.158, 'private', 'Private society parking', 20, '₹20/hr — set by the owner', false, null, null, '{"days":[0,1,2,3,4,5,6],"start":"08:00","end":"22:00"}'::jsonb, false, 'unknown'),
  ('Rajouri Garden — Resident Driveway', 28.648, 77.1225, 'private', 'Private driveway', 15, '₹15/hr — set by the owner', false, null, null, '{"days":[1,2,3,4,5],"start":"09:00","end":"18:00"}'::jsonb, false, 'unknown'),
  ('Dwarka Sector 10 — Society Slot', 28.591, 77.051, 'private', 'Private society parking', 20, '₹20/hr — set by the owner', true, 'Bharat AC-001', 3.3, '{"days":[0,1,2,3,4,5,6],"start":"08:00","end":"22:00"}'::jsonb, false, 'unknown'),
  ('Rohini Sector 7 — Resident Driveway', 28.714, 77.12, 'private', 'Private driveway', 15, '₹15/hr — set by the owner', false, null, null, '{"days":[1,2,3,4,5],"start":"09:00","end":"18:00"}'::jsonb, false, 'unknown'),
  ('Safdarjung Enclave — Society Slot', 28.565, 77.195, 'private', 'Private society parking', 25, '₹25/hr — set by the owner', true, 'Bharat AC-001', 3.3, '{"days":[0,1,2,3,4,5,6],"start":"08:00","end":"22:00"}'::jsonb, false, 'unknown'),
  ('Punjabi Bagh — Resident Driveway', 28.67, 77.133, 'private', 'Private driveway', 15, '₹15/hr — set by the owner', false, null, null, '{"days":[1,2,3,4,5],"start":"09:00","end":"18:00"}'::jsonb, false, 'unknown'),
  ('Shalimar Bagh — Society Slot', 28.715, 77.165, 'private', 'Private society parking', 25, '₹25/hr — set by the owner', true, 'Type 2 (AC)', 7, '{"days":[0,1,2,3,4,5,6],"start":"08:00","end":"22:00"}'::jsonb, false, 'unknown'),
  ('EV charging · Ganesh Nagar', 28.622372, 77.290246, 'public', 'EV charging', 20, 'Charging price set by the operator. Parking price not verified yet.', true, 'Connector not listed', null, null::jsonb, false, 'unknown'),
  ('EV charging · Ganesh Nagar 2', 28.62236, 77.290251, 'public', 'EV charging', 20, 'Charging price set by the operator. Parking price not verified yet.', true, 'Connector not listed', null, null::jsonb, false, 'unknown'),
  ('ElectriVa', 28.542695, 77.221913, 'public', 'EV charging', 20, 'Charging price set by the operator. Parking price not verified yet.', true, 'Connector not listed', null, null::jsonb, false, 'unknown'),
  ('Parking · Ashok Place', 28.624309, 77.215152, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('EV charging · Kashmiri Market', 28.633573, 77.223473, 'public', 'EV charging', 20, 'Charging price set by the operator. Parking price not verified yet.', true, 'Connector not listed', null, null::jsonb, false, 'unknown'),
  ('EV charging · Jor Bagh', 28.590321, 77.220148, 'public', 'EV charging', 20, 'Charging price set by the operator. Parking price not verified yet.', true, 'Connector not listed', null, null::jsonb, false, 'unknown'),
  ('EV charging · Jor Bagh 2', 28.590281, 77.219759, 'public', 'EV charging', 20, 'Charging price set by the operator. Parking price not verified yet.', true, 'Connector not listed', null, null::jsonb, false, 'unknown'),
  ('EV charging · Jor Bagh 3', 28.590321, 77.220123, 'public', 'EV charging', 20, 'Charging price set by the operator. Parking price not verified yet.', true, 'Connector not listed', null, null::jsonb, false, 'unknown'),
  ('EV charging · Jor Bagh 4', 28.590305, 77.219956, 'public', 'EV charging', 20, 'Charging price set by the operator. Parking price not verified yet.', true, 'Connector not listed', null, null::jsonb, false, 'unknown'),
  ('Parking · Jor Bagh', 28.590308, 77.220063, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('EV charging · Rabindra Nagar', 28.600351, 77.226781, 'public', 'EV charging', 20, 'Charging price set by the operator. Parking price not verified yet.', true, 'Connector not listed', null, null::jsonb, false, 'unknown'),
  ('EV charging · Rabindra Nagar 2', 28.596925, 77.222909, 'public', 'EV charging', 20, 'Charging price set by the operator. Parking price not verified yet.', true, 'Connector not listed', null, null::jsonb, false, 'unknown'),
  ('EV charging · Sriniwaspuri Extension', 28.563383, 77.264775, 'public', 'EV charging', 20, 'Charging price set by the operator. Parking price not verified yet.', true, 'Connector not listed', null, null::jsonb, false, 'unknown'),
  ('EV charging · Jahangir Puri', 28.72636, 77.162844, 'public', 'EV charging', 20, 'Charging price set by the operator. Parking price not verified yet.', true, 'Connector not listed', null, null::jsonb, false, 'unknown'),
  ('EV charging · Connaught Place', 28.634228, 77.219527, 'public', 'EV charging', 20, 'Charging price set by the operator. Parking price not verified yet.', true, 'Connector not listed', null, null::jsonb, false, 'unknown'),
  ('EV charging · Hakikat Nagar', 28.699305, 77.203949, 'public', 'EV charging', 20, 'Charging price set by the operator. Parking price not verified yet.', true, 'Connector not listed', null, null::jsonb, false, 'unknown'),
  ('EV charging · Hakikat Nagar 2', 28.699286, 77.203999, 'public', 'EV charging', 20, 'Charging price set by the operator. Parking price not verified yet.', true, 'Connector not listed', null, null::jsonb, false, 'unknown'),
  ('Parking · Dwarka', 28.612085, 77.037998, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('EV charging · Panchsheel Enclave', 28.540444, 77.234947, 'public', 'EV charging', 20, 'Charging price set by the operator. Parking price not verified yet.', true, 'Connector not listed', null, null::jsonb, false, 'unknown'),
  ('EV charging · Defence Colony', 28.571511, 77.23695, 'public', 'EV charging', 20, 'Charging price set by the operator. Parking price not verified yet.', true, 'Connector not listed', null, null::jsonb, false, 'unknown'),
  ('EV charging · Defence Colony 2', 28.571571, 77.236988, 'public', 'EV charging', 20, 'Charging price set by the operator. Parking price not verified yet.', true, 'Connector not listed', null, null::jsonb, false, 'unknown'),
  ('Charge Karo', 28.544347, 77.245586, 'public', 'EV charging', 20, 'Charging price set by the operator. Parking price not verified yet.', true, 'Connector not listed', null, null::jsonb, false, 'unknown'),
  ('Charge Karo 2', 28.544327, 77.245516, 'public', 'EV charging', 20, 'Charging price set by the operator. Parking price not verified yet.', true, 'Connector not listed', null, null::jsonb, false, 'unknown'),
  ('EV charging · Lodhi Art District', 28.584438, 77.220534, 'public', 'EV charging', 20, 'Charging price set by the operator. Parking price not verified yet.', true, 'Connector not listed', null, null::jsonb, false, 'unknown'),
  ('EV charging · Ganesh Nagar 3', 28.622435, 77.289072, 'public', 'EV charging', 20, 'Charging price set by the operator. Parking price not verified yet.', true, 'Connector not listed', null, null::jsonb, false, 'unknown'),
  ('Palika Bhawan', 28.571089, 77.184546, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parallel parking', 28.63161, 77.278985, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('EV charging · Kalkaji', 28.549736, 77.259443, 'public', 'EV charging', 20, 'Charging price set by the operator. Parking price not verified yet.', true, 'Connector not listed', null, null::jsonb, false, 'unknown'),
  ('EV charging · Kalkaji 2', 28.549704, 77.259489, 'public', 'EV charging', 20, 'Charging price set by the operator. Parking price not verified yet.', true, 'Connector not listed', null, null::jsonb, false, 'unknown'),
  ('EV charging · Kalkaji 3', 28.549659, 77.259558, 'public', 'EV charging', 20, 'Charging price set by the operator. Parking price not verified yet.', true, 'Connector not listed', null, null::jsonb, false, 'unknown'),
  ('EV charging · Kalkaji 4', 28.549679, 77.259526, 'public', 'EV charging', 20, 'Charging price set by the operator. Parking price not verified yet.', true, 'Connector not listed', null, null::jsonb, false, 'unknown'),
  ('EV charging · Kalkaji 5', 28.549753, 77.259402, 'public', 'EV charging', 20, 'Charging price set by the operator. Parking price not verified yet.', true, 'Connector not listed', null, null::jsonb, false, 'unknown'),
  ('Charge Karo 3', 28.569761, 77.23811, 'public', 'EV charging', 20, 'Charging price set by the operator. Parking price not verified yet.', true, 'Connector not listed', null, null::jsonb, false, 'unknown'),
  ('Tata Power', 28.60194, 77.237275, 'public', 'EV charging', 20, 'Charging price set by the operator. Parking price not verified yet.', true, 'Type 2 (AC)', null, null::jsonb, false, 'unknown'),
  ('EV charging · Greater Kailash I', 28.550842, 77.234374, 'public', 'EV charging', 20, 'Charging price set by the operator. Parking price not verified yet.', true, 'Connector not listed', null, null::jsonb, false, 'unknown'),
  ('EV charging · Greater Kailash I 2', 28.55083, 77.234361, 'public', 'EV charging', 20, 'Charging price set by the operator. Parking price not verified yet.', true, 'Connector not listed', null, null::jsonb, false, 'unknown'),
  ('USO parking', 28.542297, 77.178505, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Qutab Institutional Area', 28.542269, 77.177791, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('EV charging · Pandav Nagar', 28.617701, 77.28703, 'public', 'EV charging', 20, 'Charging price set by the operator. Parking price not verified yet.', true, 'Connector not listed', null, null::jsonb, false, 'unknown'),
  ('EV charging · Pandav Nagar 2', 28.617686, 77.287037, 'public', 'EV charging', 20, 'Charging price set by the operator. Parking price not verified yet.', true, 'Connector not listed', null, null::jsonb, false, 'unknown'),
  ('EV charging · New Moti Nagar', 28.660657, 77.143339, 'public', 'EV charging', 20, 'Charging price set by the operator. Parking price not verified yet.', true, 'Connector not listed', null, null::jsonb, false, 'unknown'),
  ('EV charging · Valmiki Colony', 28.667252, 77.25323, 'public', 'EV charging', 20, 'Charging price set by the operator. Parking price not verified yet.', true, 'Connector not listed', null, null::jsonb, false, 'unknown'),
  ('EV charging · Valmiki Colony 2', 28.667253, 77.253286, 'public', 'EV charging', 20, 'Charging price set by the operator. Parking price not verified yet.', true, 'Connector not listed', null, null::jsonb, false, 'unknown'),
  ('EV charging · Valmiki Colony 3', 28.667252, 77.253258, 'public', 'EV charging', 20, 'Charging price set by the operator. Parking price not verified yet.', true, 'Connector not listed', null, null::jsonb, false, 'unknown'),
  ('EV charging · West Vinod Nagar', 28.622957, 77.298916, 'public', 'EV charging', 20, 'Charging price set by the operator. Parking price not verified yet.', true, 'Connector not listed', null, null::jsonb, false, 'unknown'),
  ('EV charging · New Patel Nagar', 28.653108, 77.156231, 'public', 'EV charging', 20, 'Charging price set by the operator. Parking price not verified yet.', true, 'Connector not listed', null, null::jsonb, false, 'unknown'),
  ('Switch Station', 28.653016, 77.15635, 'public', 'EV charging', 20, 'Charging price set by the operator. Parking price not verified yet.', true, 'Connector not listed', null, null::jsonb, false, 'unknown'),
  ('EV charging · New Patel Nagar 2', 28.653128, 77.156198, 'public', 'EV charging', 20, 'Charging price set by the operator. Parking price not verified yet.', true, 'Connector not listed', null, null::jsonb, false, 'unknown'),
  ('EV charging · Connaught Place 2', 28.63388, 77.217505, 'public', 'EV charging', 20, 'Charging price set by the operator. Parking price not verified yet.', true, 'Connector not listed', null, null::jsonb, false, 'unknown'),
  ('EV charging · Kashmiri Market 2', 28.627298, 77.231925, 'public', 'EV charging', 20, 'Charging price set by the operator. Parking price not verified yet.', true, 'Connector not listed', null, null::jsonb, false, 'unknown'),
  ('Auto Heaven Garage', 28.515798, 77.106147, 'public', 'Multilevel parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('EV charging · Sant Nagar', 28.550811, 77.251086, 'public', 'EV charging', 20, 'Charging price set by the operator. Parking price not verified yet.', true, 'Connector not listed', null, null::jsonb, false, 'unknown'),
  ('EV charging · Sant Nagar 2', 28.550859, 77.251057, 'public', 'EV charging', 20, 'Charging price set by the operator. Parking price not verified yet.', true, 'Connector not listed', null, null::jsonb, false, 'unknown'),
  ('Parking · Tughlakabad', 28.513036, 77.265599, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('EV charging · Hauz Khas', 28.554489, 77.195939, 'public', 'EV charging', 20, 'Charging price set by the operator. Parking price not verified yet.', true, 'Connector not listed', null, null::jsonb, false, 'unknown'),
  ('Xicom', 28.628611, 77.219687, 'public', 'EV charging', 20, 'Charging price set by the operator. Parking price not verified yet.', true, 'Connector not listed', null, null::jsonb, false, 'unknown'),
  ('Charj Karo', 28.679979, 77.208588, 'public', 'EV charging', 20, 'Charging price set by the operator. Parking price not verified yet.', true, 'Connector not listed', null, null::jsonb, false, 'unknown'),
  ('EV charging · Andrews Ganj', 28.564928, 77.224537, 'public', 'EV charging', 20, 'Charging price set by the operator. Parking price not verified yet.', true, 'Connector not listed', null, null::jsonb, false, 'unknown'),
  ('EV charging · Gulmohar Park', 28.554027, 77.212758, 'public', 'EV charging', 20, 'Charging price set by the operator. Parking price not verified yet.', true, 'Connector not listed', null, null::jsonb, false, 'unknown'),
  ('Ganpati Smart Point', 28.677532, 77.208046, 'public', 'EV charging', 20, 'Charging price set by the operator. Parking price not verified yet.', true, 'Connector not listed', null, null::jsonb, false, 'unknown'),
  ('EESL', 28.621971, 77.194824, 'public', 'EV charging', 0, 'Charging price set by the operator. Parking price not verified yet.', true, 'Connector not listed', null, null::jsonb, false, 'unknown'),
  ('EV charging · Panchsheel Enclave 2', 28.541606, 77.232827, 'public', 'EV charging', 20, 'Charging price set by the operator. Parking price not verified yet.', true, 'Connector not listed', null, null::jsonb, false, 'unknown'),
  ('EV charging · Savitri Nagar', 28.533378, 77.231772, 'public', 'EV charging', 20, 'Charging price set by the operator. Parking price not verified yet.', true, 'Connector not listed', null, null::jsonb, false, 'unknown'),
  ('EV charging · Panchsheel Enclave 3', 28.541597, 77.232855, 'public', 'EV charging', 20, 'Charging price set by the operator. Parking price not verified yet.', true, 'Connector not listed', null, null::jsonb, false, 'unknown'),
  ('EV charging · Kalkaji 6', 28.54833, 77.254743, 'public', 'EV charging', 20, 'Charging price set by the operator. Parking price not verified yet.', true, 'Connector not listed', null, null::jsonb, false, 'unknown'),
  ('EV charging · Kalkaji 7', 28.548292, 77.254755, 'public', 'EV charging', 20, 'Charging price set by the operator. Parking price not verified yet.', true, 'Connector not listed', null, null::jsonb, false, 'unknown'),
  ('EV charging · Nizamuddin West', 28.586642, 77.240791, 'public', 'EV charging', 20, 'Charging price set by the operator. Parking price not verified yet.', true, 'Connector not listed', null, null::jsonb, false, 'unknown'),
  ('One Delhi', 28.596414, 77.293557, 'public', 'EV charging', 20, 'Charging price set by the operator. Parking price not verified yet.', true, 'Connector not listed', null, null::jsonb, false, 'unknown'),
  ('CESL', 28.596414, 77.293557, 'public', 'EV charging', 20, 'Charging price set by the operator. Parking price not verified yet.', true, 'Connector not listed', null, null::jsonb, false, 'unknown'),
  ('Parking · Laxmi Nagar', 28.629733, 77.262948, 'public', 'Parking', 20, 'Paid. Likely the MCD standard ₹20/hr, not verified yet.', false, null, null, null::jsonb, false, 'unknown'),
  ('Swap Point', 28.544251, 77.264671, 'public', 'EV charging', 20, 'Charging price set by the operator. Parking price not verified yet.', true, 'Connector not listed', null, null::jsonb, false, 'unknown'),
  ('EV charging · Bharti Artist Colony', 28.638231, 77.287305, 'public', 'EV charging', 20, 'Charging price set by the operator. Parking price not verified yet.', true, 'Connector not listed', null, null::jsonb, false, 'unknown'),
  ('Energy Efficiency Services Limited (EESL)', 28.631626, 77.222004, 'public', 'EV charging', 20, 'Charging price set by the operator. Parking price not verified yet.', true, 'Connector not listed', null, null::jsonb, false, 'unknown'),
  ('Yuma', 28.695246, 77.215326, 'public', 'EV charging', 20, 'Charging price set by the operator. Parking price not verified yet.', true, 'Connector not listed', null, null::jsonb, false, 'unknown'),
  ('Statiq', 28.513304, 77.186074, 'public', 'EV charging', 20, 'Charging price set by the operator. Parking price not verified yet.', true, 'Connector not listed', null, null::jsonb, false, 'unknown'),
  ('Battery Smart', 28.688648, 77.206834, 'public', 'EV charging', 20, 'Charging price set by the operator. Parking price not verified yet.', true, 'Connector not listed', null, null::jsonb, false, 'unknown'),
  ('EV charging · Anand Vihar', 28.64926, 77.316582, 'public', 'EV charging', 20, 'Charging price set by the operator. Parking price not verified yet.', true, 'Connector not listed', null, null::jsonb, false, 'unknown'),
  ('Parking · Jia Sarai', 28.54741, 77.190302, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Electric Vehicle Charging Station', 28.66222, 77.30009, 'public', 'EV charging', 20, 'Charging price set by the operator. Parking price not verified yet.', true, 'Connector not listed', null, null::jsonb, false, 'unknown'),
  ('Yuma 2', 28.59106, 77.042982, 'public', 'EV charging', 20, 'Charging price set by the operator. Parking price not verified yet.', true, 'Connector not listed', null, null::jsonb, false, 'unknown'),
  ('EV charging · Golf Links', 28.590469, 77.233104, 'public', 'EV charging', 20, 'Charging price set by the operator. Parking price not verified yet.', true, 'Connector not listed', null, null::jsonb, false, 'unknown'),
  ('Parking · Gemini Park', 28.60683, 77.022861, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Gemini Park 2', 28.608143, 77.019919, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('EV charging · East Vinod Nagar', 28.625168, 77.305601, 'public', 'EV charging', 20, 'Charging price set by the operator. Parking price not verified yet.', true, 'Connector not listed', null, null::jsonb, false, 'unknown'),
  ('EV charging · Sunder Nagar', 28.611238, 77.244918, 'public', 'EV charging', 20, 'Charging price set by the operator. Parking price not verified yet.', true, 'Connector not listed', null, null::jsonb, false, 'unknown'),
  ('EV charging · Lodhi Colony', 28.587546, 77.226213, 'public', 'EV charging', 20, 'Charging price set by the operator. Parking price not verified yet.', true, 'Connector not listed', null, null::jsonb, false, 'unknown'),
  ('EV charging · Lodhi Colony 2', 28.58752, 77.226218, 'public', 'EV charging', 20, 'Charging price set by the operator. Parking price not verified yet.', true, 'Connector not listed', null, null::jsonb, false, 'unknown'),
  ('Yuma 3', 28.58107, 77.239095, 'public', 'EV charging', 20, 'Charging price set by the operator. Parking price not verified yet.', true, 'Connector not listed', null, null::jsonb, false, 'unknown'),
  ('EV charging · Netaji Nagar Market', 28.579302, 77.188398, 'public', 'EV charging', 20, 'Charging price set by the operator. Parking price not verified yet.', true, 'Connector not listed', null, null::jsonb, false, 'unknown'),
  ('Parking · Chhota Hasanpur', 28.632898, 77.307591, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('BAAZ', 28.68569, 77.205345, 'public', 'EV charging', 20, 'Charging price set by the operator. Parking price not verified yet.', true, 'Connector not listed', null, null::jsonb, false, 'unknown'),
  ('Charj Karo 2', 28.685717, 77.20536, 'public', 'EV charging', 20, 'Charging price set by the operator. Parking price not verified yet.', true, 'Connector not listed', null, null::jsonb, false, 'unknown'),
  ('EV charging · Nizamuddin West 2', 28.587169, 77.241362, 'public', 'EV charging', 20, 'Charging price set by the operator. Parking price not verified yet.', true, 'Connector not listed', null, null::jsonb, false, 'unknown'),
  ('EV charging · Pandav Nagar 3', 28.618525, 77.28716, 'public', 'EV charging', 20, 'Charging price set by the operator. Parking price not verified yet.', true, 'Connector not listed', null, null::jsonb, false, 'unknown'),
  ('Parking · Trilok Puri', 28.600035, 77.320158, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Lnjp staff parking', 28.637427, 77.239943, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('EESL 2', 28.556499, 77.232665, 'public', 'EV charging', 20, 'Charging price set by the operator. Parking price not verified yet.', true, 'CCS2 (DC), CHAdeMO (DC), Type 2 (AC)', null, null::jsonb, false, 'unknown'),
  ('EESL 3', 28.556463, 77.232663, 'public', 'EV charging', 20, 'Charging price set by the operator. Parking price not verified yet.', true, 'CCS2 (DC), CHAdeMO (DC), Type 2 (AC)', null, null::jsonb, false, 'unknown'),
  ('Honda e:swap', 28.625395, 77.2333, 'public', 'EV charging', 20, 'Charging price set by the operator. Parking price not verified yet.', true, 'Connector not listed', null, null::jsonb, false, 'unknown'),
  ('Yuma 4', 28.625397, 77.233169, 'public', 'EV charging', 20, 'Charging price set by the operator. Parking price not verified yet.', true, 'Connector not listed', null, null::jsonb, false, 'unknown'),
  ('Ather', 28.691501, 77.209213, 'public', 'EV charging', 20, 'Charging price set by the operator. Parking price not verified yet.', true, 'Connector not listed', null, null::jsonb, false, 'unknown'),
  ('Tesla Supercharger', 28.551531, 77.121889, 'public', 'EV charging', 20, 'Charging price set by the operator. Parking price not verified yet.', true, 'Connector not listed', null, null::jsonb, false, 'unknown'),
  ('EV charging · Mahipalpur', 28.551541, 77.121598, 'public', 'EV charging', 20, 'Charging price set by the operator. Parking price not verified yet.', true, 'Connector not listed', null, null::jsonb, false, 'unknown'),
  ('Parking · Janakpuri', 28.623552, 77.092155, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Shivaji Place', 28.64983, 77.122504, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('EV charging · Kidwai Nagar West', 28.569464, 77.20445, 'public', 'EV charging', 20, 'Charging price set by the operator. Parking price not verified yet.', true, 'Connector not listed', null, null::jsonb, false, 'unknown'),
  ('Yuma 5', 28.54663, 77.195012, 'public', 'EV charging', 20, 'Charging price set by the operator. Parking price not verified yet.', true, 'Connector not listed', null, null::jsonb, false, 'unknown'),
  ('EV charging · North Moti Bagh', 28.580565, 77.179697, 'public', 'EV charging', 20, 'Charging price set by the operator. Parking price not verified yet.', true, 'Connector not listed', null, null::jsonb, false, 'unknown'),
  ('EV charging · Safdarjung', 28.596269, 77.204608, 'public', 'EV charging', 20, 'Charging price set by the operator. Parking price not verified yet.', true, 'Connector not listed', null, null::jsonb, false, 'unknown'),
  ('EV charging · North Moti Bagh 2', 28.580509, 77.179372, 'public', 'EV charging', 20, 'Charging price set by the operator. Parking price not verified yet.', true, 'Connector not listed', null, null::jsonb, false, 'unknown'),
  ('Vida', 28.559293, 77.232144, 'public', 'EV charging', 20, 'Charging price set by the operator. Parking price not verified yet.', true, 'Connector not listed', null, null::jsonb, false, 'unknown'),
  ('IGL EV charging station', 28.589931, 77.229278, 'public', 'EV charging', 20, 'Charging price set by the operator. Parking price not verified yet.', true, 'Connector not listed', null, null::jsonb, false, 'unknown'),
  ('Street parking · Gandhi Vihar', 28.71433, 77.216799, 'public', 'Street parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('ElectriVa 2', 28.569847, 77.18529, 'public', 'EV charging', 20, 'Charging price set by the operator. Parking price not verified yet.', true, 'Connector not listed', null, null::jsonb, false, 'unknown'),
  ('EV charging · Sector 8', 28.569405, 77.16511, 'public', 'EV charging', 20, 'Charging price set by the operator. Parking price not verified yet.', true, 'Connector not listed', null, null::jsonb, false, 'unknown'),
  ('Parking · East Vinod Nagar', 28.621744, 77.305737, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Yuma 6', 28.561047, 77.231248, 'public', 'EV charging', 20, 'Charging price set by the operator. Parking price not verified yet.', true, 'Connector not listed', null, null::jsonb, false, 'unknown'),
  ('Switch Delhi', 28.576123, 77.069508, 'public', 'EV charging', 20, 'Charging price set by the operator. Parking price not verified yet.', true, 'Connector not listed', null, null::jsonb, false, 'unknown'),
  ('MCD Parking Kondli', 28.609075, 77.326962, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('EV charging · South Extension', 28.568805, 77.221468, 'public', 'EV charging', 20, 'Charging price set by the operator. Parking price not verified yet.', true, 'Connector not listed', null, null::jsonb, false, 'unknown'),
  ('ElectriVa 3', 28.568603, 77.219529, 'public', 'EV charging', 20, 'Charging price set by the operator. Parking price not verified yet.', true, 'Connector not listed', null, null::jsonb, false, 'unknown'),
  ('Yuma 7', 28.568607, 77.220488, 'public', 'EV charging', 20, 'Charging price set by the operator. Parking price not verified yet.', true, 'Connector not listed', null, null::jsonb, false, 'unknown'),
  ('Surface lot · Patrachar', 28.710311, 77.215446, 'public', 'Surface lot', 20, 'Paid. Likely the MCD standard ₹20/hr, not verified yet.', false, null, null, null::jsonb, false, 'unknown'),
  ('Surface lot · Indira Vikas Colony', 28.710451, 77.215082, 'public', 'Surface lot', 20, 'Paid. Likely the MCD standard ₹20/hr, not verified yet.', false, null, null, null::jsonb, false, 'unknown'),
  ('EV charging · Lodhi Art District 2', 28.584619, 77.220429, 'public', 'EV charging', 20, 'Charging price set by the operator. Parking price not verified yet.', true, 'Connector not listed', null, null::jsonb, false, 'unknown'),
  ('Glida', 28.56806, 77.223519, 'public', 'EV charging', 20, 'Charging price set by the operator. Parking price not verified yet.', true, 'Connector not listed', null, null::jsonb, false, 'unknown'),
  ('Reliable Charge', 28.582764, 77.251176, 'public', 'EV charging', 20, 'Charging price set by the operator. Parking price not verified yet.', true, 'Connector not listed', null, null::jsonb, false, 'unknown'),
  ('EV charging · Jaipur Estate', 28.583825, 77.250272, 'public', 'EV charging', 20, 'Charging price set by the operator. Parking price not verified yet.', true, 'Connector not listed', null, null::jsonb, false, 'unknown'),
  ('Honda', 28.564806, 77.24003, 'public', 'EV charging', 20, 'Charging price set by the operator. Parking price not verified yet.', true, 'Connector not listed', null, null::jsonb, false, 'unknown'),
  ('EV charging · Siddharth Enclave', 28.571904, 77.25788, 'public', 'EV charging', 20, 'Charging price set by the operator. Parking price not verified yet.', true, 'Connector not listed', null, null::jsonb, false, 'unknown'),
  ('EV charging · South Extension 2', 28.568529, 77.220548, 'public', 'EV charging', 20, 'Charging price set by the operator. Parking price not verified yet.', true, 'Connector not listed', null, null::jsonb, false, 'unknown'),
  ('EV charging · Prem Nagar', 28.580509, 77.220961, 'public', 'EV charging', 20, 'Charging price set by the operator. Parking price not verified yet.', true, 'Connector not listed', null, null::jsonb, false, 'unknown'),
  ('Gurudwara Bangla Sahib Parking Gate No 2', 28.625534, 77.209658, 'public', 'Underground parking', 0, 'Free, per OpenStreetMap. Not verified yet.', false, null, null, null::jsonb, false, 'unknown'),
  ('EV charging · Sector 5', 28.559785, 77.174579, 'public', 'EV charging', 20, 'Charging price set by the operator. Parking price not verified yet.', true, 'Connector not listed', null, null::jsonb, false, 'unknown'),
  ('4 wheeler Parking', 28.586046, 77.137271, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('2 wheeler parking', 28.58635, 77.136929, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('B1A 4 Wheeler Parking', 28.628014, 77.088891, 'public', 'Surface lot', 0, 'Free, per OpenStreetMap. Not verified yet.', false, null, null, null::jsonb, false, 'unknown'),
  ('IIMC parking', 28.539794, 77.17454, 'public', 'Surface lot', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('B1A Gate No 3 Back Parking', 28.626663, 77.087487, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('B1A Gate No 3 Parking', 28.627186, 77.087471, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Honda 2', 28.693884, 77.209335, 'public', 'EV charging', 20, 'Charging price set by the operator. Parking price not verified yet.', true, 'Connector not listed', null, null::jsonb, false, 'unknown'),
  ('EV charging · North Campus', 28.691484, 77.209272, 'public', 'EV charging', 20, 'Charging price set by the operator. Parking price not verified yet.', true, 'Connector not listed', null, null::jsonb, false, 'unknown'),
  ('EV charging · North Campus 2', 28.691495, 77.209235, 'public', 'EV charging', 20, 'Charging price set by the operator. Parking price not verified yet.', true, 'Connector not listed', null, null::jsonb, false, 'unknown'),
  ('Lectrix EV', 28.691488, 77.209259, 'public', 'EV charging', 20, 'Charging price set by the operator. Parking price not verified yet.', true, 'Connector not listed', null, null::jsonb, false, 'unknown'),
  ('Vinfast', 28.691475, 77.209283, 'public', 'EV charging', 20, 'Charging price set by the operator. Parking price not verified yet.', true, 'Connector not listed', null, null::jsonb, false, 'unknown'),
  ('ElectriVa 4', 28.572352, 77.180281, 'public', 'EV charging', 20, 'Charging price set by the operator. Parking price not verified yet.', true, 'Connector not listed', null, null::jsonb, false, 'unknown'),
  ('Tata Power EV Charging', 28.594771, 77.133349, 'public', 'EV charging', 20, 'Charging price set by the operator. Parking price not verified yet.', true, 'Connector not listed', null, null::jsonb, false, 'unknown'),
  ('Taurus Extension Counter Parking', 28.595485, 77.132575, 'public', 'Surface lot', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr. Customers only.', false, null, null, null::jsonb, false, 'unknown'),
  ('EV charging · Maurice Nagar', 28.689023, 77.207022, 'public', 'EV charging', 20, 'Charging price set by the operator. Parking price not verified yet.', true, 'Connector not listed', null, null::jsonb, false, 'unknown'),
  ('CSD Trucks Parking', 28.604418, 77.125605, 'public', 'Street parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Surface lot · Arjun Vihar', 28.59338, 77.151051, 'public', 'Surface lot', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('EV charging · Cavalry Line', 28.693914, 77.218393, 'public', 'EV charging', 20, 'Charging price set by the operator. Parking price not verified yet.', true, 'Connector not listed', null, null::jsonb, false, 'unknown'),
  ('EV charging · Lajpat Nagar IV', 28.558495, 77.239301, 'public', 'EV charging', 20, 'Charging price set by the operator. Parking price not verified yet.', true, 'Connector not listed', null, null::jsonb, false, 'unknown'),
  ('EV charging · South Extension I', 28.568894, 77.219475, 'public', 'EV charging', 20, 'Charging price set by the operator. Parking price not verified yet.', true, 'Connector not listed', null, null::jsonb, false, 'unknown'),
  ('Blu Smart Charge', 28.568028, 77.220094, 'public', 'EV charging', 20, 'Charging price set by the operator. Parking price not verified yet.', true, 'Connector not listed', null, null::jsonb, false, 'unknown'),
  ('EV charging · Sector 2', 28.557948, 77.186882, 'public', 'EV charging', 20, 'Charging price set by the operator. Parking price not verified yet.', true, 'Connector not listed', null, null::jsonb, false, 'unknown'),
  ('EV charging · Sector 2 2', 28.561189, 77.188063, 'public', 'EV charging', 20, 'Charging price set by the operator. Parking price not verified yet.', true, 'Connector not listed', null, null::jsonb, false, 'unknown'),
  ('EV charging · Sector 2 3', 28.556706, 77.186441, 'public', 'EV charging', 20, 'Charging price set by the operator. Parking price not verified yet.', true, 'Connector not listed', null, null::jsonb, false, 'unknown'),
  ('EV charging · Sector 3', 28.555641, 77.176567, 'public', 'EV charging', 20, 'Charging price set by the operator. Parking price not verified yet.', true, 'Connector not listed', null, null::jsonb, false, 'unknown'),
  ('EV charging · Panchsheel Enclave 4', 28.54227, 77.227271, 'public', 'EV charging', 20, 'Charging price set by the operator. Parking price not verified yet.', true, 'Connector not listed', null, null::jsonb, false, 'unknown'),
  ('EV charging · Kalu Sarai', 28.543983, 77.204596, 'public', 'EV charging', 20, 'Charging price set by the operator. Parking price not verified yet.', true, 'Connector not listed', null, null::jsonb, false, 'unknown'),
  ('EV charging · Sector 7', 28.56636, 77.166336, 'public', 'EV charging', 20, 'Charging price set by the operator. Parking price not verified yet.', true, 'Connector not listed', null, null::jsonb, false, 'unknown'),
  ('EV charging · Hauz Khas Enclave', 28.545924, 77.197087, 'public', 'EV charging', 20, 'Charging price set by the operator. Parking price not verified yet.', true, 'Connector not listed', null, null::jsonb, false, 'unknown'),
  ('EV charging · Sector 5 2', 28.560023, 77.170846, 'public', 'EV charging', 20, 'Charging price set by the operator. Parking price not verified yet.', true, 'Connector not listed', null, null::jsonb, false, 'unknown'),
  ('EV charging · Pandav Nagar 4', 28.618359, 77.287102, 'public', 'EV charging', 20, 'Charging price set by the operator. Parking price not verified yet.', true, 'Connector not listed', null, null::jsonb, false, 'unknown'),
  ('Vinfast 2', 28.688343, 77.221164, 'public', 'EV charging', 20, 'Charging price set by the operator. Parking price not verified yet.', true, 'Connector not listed', null, null::jsonb, false, 'unknown'),
  ('Ather 2', 28.688377, 77.22116, 'public', 'EV charging', 20, 'Charging price set by the operator. Parking price not verified yet.', true, 'Connector not listed', null, null::jsonb, false, 'unknown'),
  ('Lectrix EV 2', 28.688432, 77.221159, 'public', 'EV charging', 20, 'Charging price set by the operator. Parking price not verified yet.', true, 'Connector not listed', null, null::jsonb, false, 'unknown'),
  ('EV charging · Lajpat Nagar IV 2', 28.559292, 77.236139, 'public', 'EV charging', 20, 'Charging price set by the operator. Parking price not verified yet.', true, 'Connector not listed', null, null::jsonb, false, 'unknown'),
  ('EV charging · Victoria Gardens', 28.706652, 77.182092, 'public', 'EV charging', 20, 'Charging price set by the operator. Parking price not verified yet.', true, 'Connector not listed', null, null::jsonb, false, 'unknown'),
  ('BSES', 28.57329, 77.210808, 'public', 'EV charging', 20, 'Charging price set by the operator. Parking price not verified yet.', true, 'Connector not listed', null, null::jsonb, false, 'unknown'),
  ('EV charging · Hakikat Nagar 3', 28.696643, 77.21089, 'public', 'EV charging', 20, 'Charging price set by the operator. Parking price not verified yet.', true, 'Connector not listed', null, null::jsonb, false, 'unknown'),
  ('Ather 3', 28.688635, 77.206828, 'public', 'EV charging', 20, 'Charging price set by the operator. Parking price not verified yet.', true, 'Connector not listed', null, null::jsonb, false, 'unknown'),
  ('Charj Karo 3', 28.695725, 77.212852, 'public', 'EV charging', 20, 'Charging price set by the operator. Parking price not verified yet.', true, 'Connector not listed', null, null::jsonb, false, 'unknown'),
  ('EV charging · Hakikat Nagar 4', 28.696675, 77.210849, 'public', 'EV charging', 20, 'Charging price set by the operator. Parking price not verified yet.', true, 'Connector not listed', null, null::jsonb, false, 'unknown'),
  ('ElectriVa 5', 28.688619, 77.206817, 'public', 'EV charging', 20, 'Charging price set by the operator. Parking price not verified yet.', true, 'Connector not listed', null, null::jsonb, false, 'unknown'),
  ('EV charging · Hakikat Nagar 5', 28.696667, 77.210879, 'public', 'EV charging', 20, 'Charging price set by the operator. Parking price not verified yet.', true, 'Connector not listed', null, null::jsonb, false, 'unknown'),
  ('EV charging · DDA SFS Flats', 28.671087, 77.183924, 'public', 'EV charging', 20, 'Charging price set by the operator. Parking price not verified yet.', true, 'Connector not listed', null, null::jsonb, false, 'unknown'),
  ('EV charging · DDA SFS Flats 2', 28.671049, 77.183886, 'public', 'EV charging', 20, 'Charging price set by the operator. Parking price not verified yet.', true, 'Connector not listed', null, null::jsonb, false, 'unknown'),
  ('EV charging · DDA SFS Flats 3', 28.671111, 77.183951, 'public', 'EV charging', 20, 'Charging price set by the operator. Parking price not verified yet.', true, 'Connector not listed', null, null::jsonb, false, 'unknown'),
  ('EV charging · East Patel Nagar', 28.642792, 77.177442, 'public', 'EV charging', 20, 'Charging price set by the operator. Parking price not verified yet.', true, 'Connector not listed', null, null::jsonb, false, 'unknown'),
  ('Yuma 8', 28.642556, 77.177834, 'public', 'EV charging', 20, 'Charging price set by the operator. Parking price not verified yet.', true, 'Connector not listed', null, null::jsonb, false, 'unknown'),
  ('Honda 3', 28.69369, 77.151068, 'public', 'EV charging', 20, 'Charging price set by the operator. Parking price not verified yet.', true, 'Connector not listed', null, null::jsonb, false, 'unknown'),
  ('EV charging · Sector 9', 28.571817, 77.17236, 'public', 'EV charging', 20, 'Charging price set by the operator. Parking price not verified yet.', true, 'Connector not listed', null, null::jsonb, false, 'unknown'),
  ('EV charging · Sector 12', 28.573088, 77.173986, 'public', 'EV charging', 20, 'Charging price set by the operator. Parking price not verified yet.', true, 'Connector not listed', null, null::jsonb, false, 'unknown'),
  ('EV charging · Sector 12 2', 28.573108, 77.173967, 'public', 'EV charging', 20, 'Charging price set by the operator. Parking price not verified yet.', true, 'Connector not listed', null, null::jsonb, false, 'unknown'),
  ('EV charging · Netaji Subhash Place', 28.694434, 77.149045, 'public', 'EV charging', 20, 'Charging price set by the operator. Parking price not verified yet.', true, 'Connector not listed', null, null::jsonb, false, 'unknown'),
  ('EV charging · Netaji Subhash Place 2', 28.694413, 77.14912, 'public', 'EV charging', 20, 'Charging price set by the operator. Parking price not verified yet.', true, 'Connector not listed', null, null::jsonb, false, 'unknown'),
  ('EV charging · Sector 13', 28.571195, 77.181076, 'public', 'EV charging', 20, 'Charging price set by the operator. Parking price not verified yet.', true, 'Connector not listed', null, null::jsonb, false, 'unknown'),
  ('Ather 4', 28.572757, 77.173862, 'public', 'EV charging', 20, 'Charging price set by the operator. Parking price not verified yet.', true, 'Connector not listed', null, null::jsonb, false, 'unknown'),
  ('DSUI Parking', 28.594773, 77.162108, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('car parking metro', 28.695449, 77.215701, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Goyla Khurd', 28.594771, 77.021562, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Durga palace', 28.692121, 77.177642, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Surface lot · Harkesh Nagar', 28.547185, 77.271265, 'public', 'Surface lot', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Ber Sarai', 28.549903, 77.184993, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Jia Sarai 2', 28.544274, 77.192982, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('DCE Parking', 28.748523, 77.116524, 'public', 'Surface lot', 0, 'Free, per OpenStreetMap. Not verified yet. Customers only.', false, null, null, null::jsonb, false, 'unknown'),
  ('DCE Car Parking', 28.748318, 77.117234, 'public', 'Parking', 0, 'Free, per OpenStreetMap. Not verified yet. Customers only.', false, null, null, null::jsonb, false, 'unknown'),
  ('DCE Car Parking 2', 28.748356, 77.117945, 'public', 'Surface lot', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr. Customers only.', false, null, null, null::jsonb, false, 'unknown'),
  ('DCE Car Parking 3', 28.748696, 77.118753, 'public', 'Surface lot', 0, 'Free, per OpenStreetMap. Not verified yet. Customers only.', false, null, null, null::jsonb, false, 'unknown'),
  ('Surface lot · Patrachar 2', 28.71143, 77.216436, 'public', 'Surface lot', 20, 'Paid. Likely the MCD standard ₹20/hr, not verified yet.', false, null, null, null::jsonb, false, 'unknown'),
  ('Batra Car Parking', 28.711779, 77.21532, 'public', 'Surface lot', 20, 'Paid. Likely the MCD standard ₹20/hr, not verified yet.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Godavari Apartments', 28.525148, 77.256094, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Alaknanda', 28.528399, 77.24964, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Greater Kailash II', 28.532881, 77.241699, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Greater Kailash II 2', 28.532414, 77.242378, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Greater Kailash II 3', 28.532812, 77.243139, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Street parking · Greater Kailash II', 28.532547, 77.242767, 'public', 'Street parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Greater Kailash II 4', 28.533268, 77.242851, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Greater Kailash II 5', 28.534827, 77.241625, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Greater Kailash II 6', 28.533542, 77.242305, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Chirag Delhi', 28.539887, 77.234358, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Gangotri Apartments', 28.524177, 77.253234, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Kishangarh', 28.510039, 77.167468, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Kishangarh 2', 28.507912, 77.166489, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Vasant Kunj', 28.538967, 77.152919, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Sant Nagar', 28.555308, 77.254358, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Vidyut Vihar', 28.581627, 77.260124, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Kilokri', 28.580185, 77.25764, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Connaught Place', 28.631291, 77.221454, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('EV charging · Sadiq Nagar', 28.555381, 77.228418, 'public', 'EV charging', 20, 'Charging price set by the operator. Parking price not verified yet.', true, 'Connector not listed', null, null::jsonb, false, 'unknown'),
  ('Parking · Razapur', 28.709207, 77.122673, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Kashmere Gate', 28.666973, 77.226714, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Energy Efficiency Services Limited (EESL) 2', 28.633683, 77.221995, 'public', 'EV charging', 20, 'Charging price set by the operator. Parking price not verified yet.', true, 'Connector not listed', null, null::jsonb, false, 'unknown'),
  ('Energy Efficiency Services Limited (EESL) 3', 28.633615, 77.221824, 'public', 'EV charging', 20, 'Charging price set by the operator. Parking price not verified yet.', true, 'Connector not listed', null, null::jsonb, false, 'unknown'),
  ('EV charging · Connaught Place 3', 28.634109, 77.22028, 'public', 'EV charging', 20, 'Charging price set by the operator. Parking price not verified yet.', true, 'Connector not listed', null, null::jsonb, false, 'unknown'),
  ('Energy Efficiency Services Limited (EESL) 4', 28.633798, 77.220834, 'public', 'EV charging', 20, 'Charging price set by the operator. Parking price not verified yet.', true, 'Connector not listed', null, null::jsonb, false, 'unknown'),
  ('EV charging · Lodhi Art District 3', 28.585435, 77.220389, 'public', 'EV charging', 20, 'Charging price set by the operator. Parking price not verified yet.', true, 'Connector not listed', null, null::jsonb, false, 'unknown'),
  ('EV charging · Jor Bagh 5', 28.587056, 77.212048, 'public', 'EV charging', 20, 'Charging price set by the operator. Parking price not verified yet.', true, 'Connector not listed', null, null::jsonb, false, 'unknown'),
  ('EV charging · Chanakyapuri', 28.586559, 77.193426, 'public', 'EV charging', 20, 'Charging price set by the operator. Parking price not verified yet.', true, 'Connector not listed', null, null::jsonb, false, 'unknown'),
  ('EV charging · Chanakyapuri 2', 28.586611, 77.193406, 'public', 'EV charging', 20, 'Charging price set by the operator. Parking price not verified yet.', true, 'Connector not listed', null, null::jsonb, false, 'unknown'),
  ('EV charging · Kashmiri Market 3', 28.634261, 77.220642, 'public', 'EV charging', 20, 'Charging price set by the operator. Parking price not verified yet.', true, 'Connector not listed', null, null::jsonb, false, 'unknown'),
  ('EV charging · Kashmiri Market 4', 28.634276, 77.220961, 'public', 'EV charging', 20, 'Charging price set by the operator. Parking price not verified yet.', true, 'Connector not listed', null, null::jsonb, false, 'unknown'),
  ('EV charging · Connaught Place 4', 28.635012, 77.219733, 'public', 'EV charging', 20, 'Charging price set by the operator. Parking price not verified yet.', true, 'Connector not listed', null, null::jsonb, false, 'unknown'),
  ('EESL 4', 28.634115, 77.217651, 'public', 'EV charging', 20, 'Charging price set by the operator. Parking price not verified yet.', true, 'Connector not listed', null, null::jsonb, false, 'unknown'),
  ('EV charging · Kashmiri Market 5', 28.632768, 77.222854, 'public', 'EV charging', 20, 'Charging price set by the operator. Parking price not verified yet.', true, 'Connector not listed', null, null::jsonb, false, 'unknown'),
  ('Parking · Press Enclave', 28.524233, 77.207838, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Pushpanjali Enclave', 28.698125, 77.109536, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Pushpanjali Enclave 2', 28.699162, 77.114478, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Pushpanjali Enclave 3', 28.698995, 77.114376, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Pushpanjali Enclave 4', 28.699144, 77.114863, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Pushpanjali Enclave 5', 28.695359, 77.118128, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Pushpanjali Enclave 6', 28.695473, 77.1183, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Amberhai', 28.573348, 77.064789, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Plug N Go', 28.621471, 77.293633, 'public', 'EV charging', 20, 'Charging price set by the operator. Parking price not verified yet.', true, 'Connector not listed', null, null::jsonb, false, 'unknown'),
  ('EV charging · Hauz Rani', 28.528884, 77.213773, 'public', 'EV charging', 20, 'Charging price set by the operator. Parking price not verified yet.', true, 'Connector not listed', null, null::jsonb, false, 'unknown'),
  ('Underground parking · Bharti Artist Colony', 28.637486, 77.287305, 'public', 'Underground parking', 20, 'Paid. Likely the MCD standard ₹20/hr, not verified yet.', false, null, null, null::jsonb, false, 'unknown'),
  ('EV charging · Kashmiri Market 6', 28.630944, 77.223358, 'public', 'EV charging', 20, 'Charging price set by the operator. Parking price not verified yet.', true, 'Connector not listed', null, null::jsonb, false, 'unknown'),
  ('EV charging · Kashmiri Market 7', 28.631056, 77.223095, 'public', 'EV charging', 20, 'Charging price set by the operator. Parking price not verified yet.', true, 'Connector not listed', null, null::jsonb, false, 'unknown'),
  ('Surface lot · Connaught Place', 28.632443, 77.221215, 'public', 'Surface lot', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Surface lot · Connaught Place 2', 28.631815, 77.220799, 'public', 'Surface lot', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Surface lot · Connaught Place 3', 28.631596, 77.220415, 'public', 'Surface lot', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parliament Visitor Parking', 28.616201, 77.210017, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('EV charging · Willingdon Crescent', 28.604048, 77.197796, 'public', 'EV charging', 20, 'Charging price set by the operator. Parking price not verified yet.', true, 'Connector not listed', null, null::jsonb, false, 'unknown'),
  ('EV charging · Willingdon Crescent 2', 28.604039, 77.197781, 'public', 'EV charging', 20, 'Charging price set by the operator. Parking price not verified yet.', true, 'Connector not listed', null, null::jsonb, false, 'unknown'),
  ('EV charging · Willingdon Crescent 3', 28.604032, 77.197766, 'public', 'EV charging', 20, 'Charging price set by the operator. Parking price not verified yet.', true, 'Connector not listed', null, null::jsonb, false, 'unknown'),
  ('EV charging · Kalkaji 8', 28.548369, 77.254722, 'public', 'EV charging', 20, 'Charging price set by the operator. Parking price not verified yet.', true, 'Connector not listed', null, null::jsonb, false, 'unknown'),
  ('EV charging · Kalkaji 9', 28.548267, 77.25457, 'public', 'EV charging', 20, 'Charging price set by the operator. Parking price not verified yet.', true, 'Connector not listed', null, null::jsonb, false, 'unknown'),
  ('EV charging · Kalkaji 10', 28.548397, 77.25471, 'public', 'EV charging', 20, 'Charging price set by the operator. Parking price not verified yet.', true, 'Connector not listed', null, null::jsonb, false, 'unknown'),
  ('ElectriVa 6', 28.56927, 77.188458, 'public', 'EV charging', 20, 'Charging price set by the operator. Parking price not verified yet.', true, 'Connector not listed', null, null::jsonb, false, 'unknown'),
  ('ElectriVa 7', 28.56928, 77.188365, 'public', 'EV charging', 20, 'Charging price set by the operator. Parking price not verified yet.', true, 'Connector not listed', null, null::jsonb, false, 'unknown'),
  ('MCD Parking', 28.566786, 77.245188, 'public', 'Multilevel parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Dwarka 2', 28.607362, 77.036571, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Patparganj', 28.614649, 77.290857, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Indraprastha Estate', 28.624219, 77.231557, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Chhota Hasanpur 2', 28.635372, 77.305033, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Katwaria Sarai', 28.544955, 77.186142, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Jia Sarai 3', 28.545595, 77.192621, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Surface lot · Begampur', 28.720966, 77.078773, 'public', 'Surface lot', 0, 'Free, per OpenStreetMap. Not verified yet.', false, null, null, null::jsonb, false, 'unknown'),
  ('Surface lot · Begampur 2', 28.721476, 77.079209, 'public', 'Surface lot', 0, 'Free, per OpenStreetMap. Not verified yet.', false, null, null, null::jsonb, false, 'unknown'),
  ('Surface lot · Begampur 3', 28.721561, 77.079293, 'public', 'Surface lot', 0, 'Free, per OpenStreetMap. Not verified yet.', false, null, null, null::jsonb, false, 'unknown'),
  ('Surface lot · Begampur 4', 28.722088, 77.07975, 'public', 'Surface lot', 0, 'Free, per OpenStreetMap. Not verified yet.', false, null, null, null::jsonb, false, 'unknown'),
  ('Surface lot · Begampur 5', 28.721613, 77.080402, 'public', 'Surface lot', 0, 'Free, per OpenStreetMap. Not verified yet.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Katwaria Sarai 2', 28.542732, 77.184664, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Nizamuddin East', 28.589587, 77.248789, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Surface lot · Defence Colony', 28.573022, 77.230673, 'public', 'Surface lot', 20, 'Paid. Likely the MCD standard ₹20/hr, not verified yet.', false, null, null, null::jsonb, false, 'unknown'),
  ('Surface lot · Begampur 6', 28.719034, 77.06617, 'public', 'Surface lot', 0, 'Free, per OpenStreetMap. Not verified yet. Customers only.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Nizamuddin East 2', 28.594847, 77.252866, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Nizamuddin East 3', 28.595289, 77.247724, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Surface lot · Nizamuddin West', 28.588508, 77.247159, 'public', 'Surface lot', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr. Customers only.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Cornwallis Colony', 28.608161, 77.240831, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Indraprastha Estate 2', 28.626136, 77.237513, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Indraprastha Estate 3', 28.626089, 77.237471, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Indraprastha Estate 4', 28.626118, 77.238045, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Indraprastha Estate 5', 28.626172, 77.237878, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Indraprastha Estate 6', 28.626235, 77.236843, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Indraprastha Estate 7', 28.626262, 77.236051, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Indraprastha Estate 8', 28.627419, 77.235279, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Surface lot · Bharti Artist Colony', 28.639881, 77.286264, 'public', 'Surface lot', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Jahangir Puri', 28.72607, 77.163063, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Surface lot · Andrews Ganj Extension', 28.560323, 77.233285, 'public', 'Surface lot', 0, 'Free, per OpenStreetMap. Not verified yet. Customers only.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Jahangir Puri 2', 28.728327, 77.177663, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Pandav Nagar', 28.619345, 77.286473, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Pandav Nagar 2', 28.621534, 77.285396, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Greater Kailash I', 28.550235, 77.233589, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Nand Nagari', 28.692572, 77.311075, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Vasant Vihar', 28.557685, 77.162026, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Asola', 28.438776, 77.201653, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Vishwakarma Colony', 28.493505, 77.267235, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Sanjay Colony', 28.448535, 77.247046, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Shahbad Muhammadpur', 28.556733, 77.08375, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Shahbad Muhammadpur 2', 28.556635, 77.08379, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Shahbad Muhammadpur 3', 28.556579, 77.083913, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Shahbad Muhammadpur 4', 28.55646, 77.083964, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Surface lot · Defence Colony 2', 28.571378, 77.236926, 'public', 'Surface lot', 20, 'Paid. Likely the MCD standard ₹20/hr, not verified yet.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Basant Dada Patil Nagar', 28.735919, 77.159215, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Jahangir Puri 3', 28.734498, 77.166583, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · East Vinod Nagar 2', 28.624544, 77.305527, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · West Vinod Nagar', 28.62323, 77.301879, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Jaipur Estate', 28.591248, 77.255388, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('EV charging · Jaipur Estate 2', 28.588876, 77.253064, 'public', 'EV charging', 20, 'Charging price set by the operator. Parking price not verified yet.', true, 'Connector not listed', null, null::jsonb, false, 'unknown'),
  ('Surface lot · Saket', 28.524873, 77.21181, 'public', 'Surface lot', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr. Customers only.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Saket', 28.524358, 77.210883, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · State Bank Nagar', 28.660622, 77.093165, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Badarpur', 28.492441, 77.324477, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Street parking · Badarpur', 28.492569, 77.325638, 'public', 'Street parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Surface lot · West Vinod Nagar', 28.621721, 77.295731, 'public', 'Surface lot', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Indraprastha Estate 9', 28.625247, 77.232901, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('TerraCharge', 28.625081, 77.30551, 'public', 'EV charging', 20, 'Charging price set by the operator. Parking price not verified yet.', true, 'Connector not listed', null, null::jsonb, false, 'unknown'),
  ('Surface lot · Valmiki Colony', 28.667914, 77.251111, 'public', 'Surface lot', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Valmiki Colony', 28.667401, 77.253283, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Street parking · Connaught Place', 28.632343, 77.216341, 'public', 'Street parking', 20, 'Paid. Likely the MCD standard ₹20/hr, not verified yet.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Shakarpur', 28.628475, 77.274988, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Street parking · Kashmiri Market', 28.634126, 77.22076, 'public', 'Street parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Surface lot · Connaught Place 4', 28.632712, 77.221112, 'public', 'Surface lot', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Multilevel parking · Nizamuddin', 28.591878, 77.240293, 'public', 'Multilevel parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Surface lot · Jeevan Sarita', 28.675801, 77.314251, 'public', 'Surface lot', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Block C5', 28.693722, 77.153915, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Pocket - 4, Mayur Vihar Phase 1', 28.592794, 77.295104, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Street parking · Bihari Colony', 28.669965, 77.28248, 'public', 'Street parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Nizamuddin', 28.594457, 77.243783, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Metro Station Parking', 28.550784, 77.250783, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Vishwakarma Colony 2', 28.497125, 77.290447, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Dwarka 3', 28.601076, 77.04863, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Dwarka 4', 28.600689, 77.048673, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Dwarka 5', 28.600062, 77.048294, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Dwarka 6', 28.601284, 77.048207, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Surface lot · Karol Bagh', 28.646723, 77.192214, 'public', 'Surface lot', 0, 'Free, per OpenStreetMap. Not verified yet.', false, null, null, null::jsonb, false, 'unknown'),
  ('Surface lot · Sant Nagar', 28.54925, 77.250231, 'public', 'Surface lot', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Underground parking · Kalkaji', 28.54792, 77.251266, 'public', 'Underground parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Surface lot · Sant Nagar 2', 28.54764, 77.250302, 'public', 'Surface lot', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Lajpat Nagar III', 28.567057, 77.239927, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Chanakyapuri', 28.592054, 77.192179, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Surface lot · Sadar Bazar', 28.596426, 77.123144, 'public', 'Surface lot', 0, 'Free, per OpenStreetMap. Not verified yet.', false, null, null, null::jsonb, false, 'unknown'),
  ('Underground parking · Bali Nagar', 28.657677, 77.127114, 'public', 'Underground parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Surface lot · Mahipalpur', 28.54836, 77.12245, 'public', 'Surface lot', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Covered parking · Sadar Bazar', 28.590639, 77.11825, 'public', 'Covered parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Surface lot · Sadar Bazar 2', 28.591128, 77.11911, 'public', 'Surface lot', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Covered parking · Sadar Bazar 2', 28.590742, 77.118378, 'public', 'Covered parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Covered parking · Sadar Bazar 3', 28.590702, 77.118453, 'public', 'Covered parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Surface lot · Sadar Bazar 3', 28.595272, 77.121736, 'public', 'Surface lot', 0, 'Free, per OpenStreetMap. Not verified yet.', false, null, null, null::jsonb, false, 'unknown'),
  ('Surface lot · Sadar Bazar 4', 28.595551, 77.121879, 'public', 'Surface lot', 0, 'Free, per OpenStreetMap. Not verified yet.', false, null, null, null::jsonb, false, 'unknown'),
  ('Surface lot · Sadar Bazar 5', 28.594367, 77.12211, 'public', 'Surface lot', 0, 'Free, per OpenStreetMap. Not verified yet.', false, null, null, null::jsonb, false, 'unknown'),
  ('Surface lot · Dhaula Kuan', 28.591266, 77.16425, 'public', 'Surface lot', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Surface lot · Sadar Bazar 6', 28.595436, 77.122637, 'public', 'Surface lot', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Surface lot · Anuj Nayyar Vihar', 28.599132, 77.125072, 'public', 'Surface lot', 0, 'Free, per OpenStreetMap. Not verified yet. Customers only.', false, null, null, null::jsonb, false, 'unknown'),
  ('Surface lot · Anuj Nayyar Vihar 2', 28.599016, 77.12539, 'public', 'Surface lot', 0, 'Free, per OpenStreetMap. Not verified yet. Customers only.', false, null, null, null::jsonb, false, 'unknown'),
  ('Surface lot · Sadar Bazar 7', 28.591807, 77.120747, 'public', 'Surface lot', 0, 'Free, per OpenStreetMap. Not verified yet.', false, null, null, null::jsonb, false, 'unknown'),
  ('Surface lot · Sadar Bazar 8', 28.592367, 77.121329, 'public', 'Surface lot', 0, 'Free, per OpenStreetMap. Not verified yet.', false, null, null, null::jsonb, false, 'unknown'),
  ('Surface lot · Kashmiri Market', 28.630811, 77.222781, 'public', 'Surface lot', 0, 'Free, per OpenStreetMap. Not verified yet.', false, null, null, null::jsonb, false, 'unknown'),
  ('Surface lot · Kashmiri Market 2', 28.629013, 77.225922, 'public', 'Surface lot', 0, 'Free, per OpenStreetMap. Not verified yet.', false, null, null, null::jsonb, false, 'unknown'),
  ('Surface lot · Gopinath Bazar', 28.596717, 77.140183, 'public', 'Surface lot', 0, 'Free, per OpenStreetMap. Not verified yet.', false, null, null, null::jsonb, false, 'unknown'),
  ('Surface lot · Gopinath Bazar 2', 28.596715, 77.141053, 'public', 'Surface lot', 0, 'Free, per OpenStreetMap. Not verified yet.', false, null, null, null::jsonb, false, 'unknown'),
  ('Surface lot · Sadar Bazar 9', 28.595083, 77.122662, 'public', 'Surface lot', 0, 'Free, per OpenStreetMap. Not verified yet.', false, null, null, null::jsonb, false, 'unknown'),
  ('Surface lot · Rakab Ganj', 28.622143, 77.195337, 'public', 'Surface lot', 0, 'Free, per OpenStreetMap. Not verified yet.', false, null, null, null::jsonb, false, 'unknown'),
  ('Surface lot · Rakab Ganj 2', 28.621886, 77.194818, 'public', 'Surface lot', 0, 'Free, per OpenStreetMap. Not verified yet.', false, null, null, null::jsonb, false, 'unknown'),
  ('Surface lot · Sadar Bazar 10', 28.595637, 77.122941, 'public', 'Surface lot', 0, 'Free, per OpenStreetMap. Not verified yet.', false, null, null, null::jsonb, false, 'unknown'),
  ('Surface lot · Shumran Lines', 28.583059, 77.118173, 'public', 'Surface lot', 0, 'Free, per OpenStreetMap. Not verified yet.', false, null, null, null::jsonb, false, 'unknown'),
  ('Surface lot · Sadar Bazar 11', 28.593851, 77.122088, 'public', 'Surface lot', 0, 'Free, per OpenStreetMap. Not verified yet.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Greater Kailash I 2', 28.547687, 77.233875, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Surface lot · Sadar Bazar 12', 28.593601, 77.121728, 'public', 'Surface lot', 0, 'Free, per OpenStreetMap. Not verified yet.', false, null, null, null::jsonb, false, 'unknown'),
  ('Surface lot · Sadar Bazar 13', 28.592938, 77.121347, 'public', 'Surface lot', 0, 'Free, per OpenStreetMap. Not verified yet.', false, null, null, null::jsonb, false, 'unknown'),
  ('Surface lot · Sadar Bazar 14', 28.592525, 77.121139, 'public', 'Surface lot', 0, 'Free, per OpenStreetMap. Not verified yet.', false, null, null, null::jsonb, false, 'unknown'),
  ('Surface lot · Gopinath Bazar 3', 28.596497, 77.13328, 'public', 'Surface lot', 0, 'Free, per OpenStreetMap. Not verified yet.', false, null, null, null::jsonb, false, 'unknown'),
  ('Surface lot · Gopinath Bazar 4', 28.596492, 77.134228, 'public', 'Surface lot', 0, 'Free, per OpenStreetMap. Not verified yet.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Central Vista', 28.612532, 77.212879, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Surface lot · Anuj Nayyar Vihar 3', 28.600333, 77.133563, 'public', 'Surface lot', 0, 'Free, per OpenStreetMap. Not verified yet.', false, null, null, null::jsonb, false, 'unknown'),
  ('MCD Parking 2', 28.630543, 77.27681, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Surface lot · Sadar Bazar 15', 28.598714, 77.124554, 'public', 'Surface lot', 0, 'Free, per OpenStreetMap. Not verified yet.', false, null, null, null::jsonb, false, 'unknown'),
  ('Surface lot · Sadar Bazar 16', 28.596524, 77.123404, 'public', 'Surface lot', 0, 'Free, per OpenStreetMap. Not verified yet.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Jeevan Sarita', 28.676024, 77.320466, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Old Delhi', 28.660547, 77.227698, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Surface lot · Sadar Bazar 17', 28.592182, 77.120948, 'public', 'Surface lot', 0, 'Free, per OpenStreetMap. Not verified yet.', false, null, null, null::jsonb, false, 'unknown'),
  ('Surface lot · Sadar Bazar 18', 28.593361, 77.121609, 'public', 'Surface lot', 0, 'Free, per OpenStreetMap. Not verified yet.', false, null, null, null::jsonb, false, 'unknown'),
  ('Surface lot · Sadar Bazar 19', 28.593824, 77.121847, 'public', 'Surface lot', 0, 'Free, per OpenStreetMap. Not verified yet.', false, null, null, null::jsonb, false, 'unknown'),
  ('Surface lot · Shahpura', 28.651504, 77.089845, 'public', 'Surface lot', 0, 'Free, per OpenStreetMap. Not verified yet.', false, null, null, null::jsonb, false, 'unknown'),
  ('Surface lot · Multani Dhanda', 28.645911, 77.201659, 'public', 'Surface lot', 0, 'Free, per OpenStreetMap. Not verified yet.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Shaheen Bagh', 28.547507, 77.303065, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Jhilmil Colony', 28.670878, 77.309366, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Surface lot · Gopinath Bazar 5', 28.596744, 77.132936, 'public', 'Surface lot', 0, 'Free, per OpenStreetMap. Not verified yet.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Malcha', 28.601415, 77.187273, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Surface lot · Gopinath Bazar 6', 28.595827, 77.133266, 'public', 'Surface lot', 0, 'Free, per OpenStreetMap. Not verified yet.', false, null, null, null::jsonb, false, 'unknown'),
  ('Surface lot · Gopinath Bazar 7', 28.596734, 77.134237, 'public', 'Surface lot', 0, 'Free, per OpenStreetMap. Not verified yet.', false, null, null, null::jsonb, false, 'unknown'),
  ('Surface lot · Gopinath Bazar 8', 28.59674, 77.133823, 'public', 'Surface lot', 0, 'Free, per OpenStreetMap. Not verified yet.', false, null, null, null::jsonb, false, 'unknown'),
  ('Surface lot · Gopinath Bazar 9', 28.596741, 77.133413, 'public', 'Surface lot', 0, 'Free, per OpenStreetMap. Not verified yet.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Chanan Singh Park', 28.608132, 77.136498, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Central Vista 2', 28.611966, 77.215248, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Jaipur Estate 2', 28.590691, 77.260304, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Surface lot · Ashok Place', 28.62298, 77.214597, 'public', 'Surface lot', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Surface lot · Razapur', 28.711893, 77.128163, 'public', 'Surface lot', 0, 'Free, per OpenStreetMap. Not verified yet. Customers only.', false, null, null, null::jsonb, false, 'unknown'),
  ('Street parking · Sarojini Nagar', 28.57563, 77.196324, 'public', 'Street parking', 20, 'Paid. Likely the MCD standard ₹20/hr, not verified yet.', false, null, null, null::jsonb, false, 'unknown'),
  ('Multilevel parking · Kalkaji', 28.547711, 77.252795, 'public', 'Multilevel parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Street parking · Sarojini Nagar 2', 28.57562, 77.194878, 'public', 'Street parking', 0, 'Free, per OpenStreetMap. Not verified yet.', false, null, null, null::jsonb, false, 'unknown'),
  ('Surface lot · Rajendra Nagar', 28.6425, 77.188362, 'public', 'Surface lot', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Azadpur', 28.708737, 77.170675, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Pacific Mall Sector 21 parking', 28.551807, 77.057226, 'public', 'Surface lot', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Surface lot · Mahipalpur 2', 28.548282, 77.123307, 'public', 'Surface lot', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Surface lot · West Vinod Nagar 2', 28.617862, 77.293591, 'public', 'Surface lot', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Surface lot · West Vinod Nagar 3', 28.617914, 77.293776, 'public', 'Surface lot', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Surface lot · Rakab Ganj 3', 28.620646, 77.192919, 'public', 'Surface lot', 0, 'Free, per OpenStreetMap. Not verified yet.', false, null, null, null::jsonb, false, 'unknown'),
  ('Surface lot · Kashmiri Market 3', 28.633469, 77.221403, 'public', 'Surface lot', 0, 'Free, per OpenStreetMap. Not verified yet.', false, null, null, null::jsonb, false, 'unknown'),
  ('Surface lot · Connaught Place 5', 28.631544, 77.222067, 'public', 'Surface lot', 0, 'Free, per OpenStreetMap. Not verified yet.', false, null, null, null::jsonb, false, 'unknown'),
  ('Surface lot · Connaught Place 6', 28.631762, 77.221307, 'public', 'Surface lot', 0, 'Free, per OpenStreetMap. Not verified yet.', false, null, null, null::jsonb, false, 'unknown'),
  ('Surface lot · Connaught Place 7', 28.631979, 77.221279, 'public', 'Surface lot', 0, 'Free, per OpenStreetMap. Not verified yet.', false, null, null, null::jsonb, false, 'unknown'),
  ('Surface lot · Mayur Vihar Phase 1 Pocket 5', 28.617418, 77.294674, 'public', 'Surface lot', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Surface lot · West Vinod Nagar 4', 28.618085, 77.294504, 'public', 'Surface lot', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Surface lot · West Vinod Nagar 5', 28.618033, 77.294319, 'public', 'Surface lot', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Surface lot · Mayur Vihar Phase 1 Pocket 5 2', 28.617313, 77.294389, 'public', 'Surface lot', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Surface lot · West Vinod Nagar 6', 28.618227, 77.295041, 'public', 'Surface lot', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Surface lot · West Vinod Nagar 7', 28.618298, 77.29519, 'public', 'Surface lot', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Surface lot · Connaught Place 8', 28.628497, 77.21689, 'public', 'Surface lot', 20, 'Paid. Likely the MCD standard ₹20/hr, not verified yet.', false, null, null, null::jsonb, false, 'unknown'),
  ('Surface lot · Anuj Nayyar Vihar 4', 28.601637, 77.125714, 'public', 'Surface lot', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Surface lot · Mayur Vihar Phase 1 Pocket 5 3', 28.61742, 77.295202, 'public', 'Surface lot', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Surface lot · Mayur Vihar Phase 1 Pocket 5 4', 28.61733, 77.295421, 'public', 'Surface lot', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('EV charging · Vinobapuri', 28.565895, 77.248894, 'public', 'EV charging', 20, 'Charging price set by the operator. Parking price not verified yet.', true, 'Connector not listed', null, null::jsonb, false, 'unknown'),
  ('Surface lot · Shumran Lines 2', 28.588216, 77.119628, 'public', 'Surface lot', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr. Customers only.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Malcha 2', 28.620148, 77.177943, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Nabi Karim', 28.65228, 77.210944, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Surface lot · Hakikat Nagar', 28.69957, 77.204058, 'public', 'Surface lot', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · INA Market', 28.576437, 77.212949, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Lado Sarai', 28.525127, 77.188122, 'public', 'Parking', 20, 'Paid. Likely the MCD standard ₹20/hr, not verified yet.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Kashmere Gate 2', 28.668614, 77.228099, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Samalkha', 28.552489, 77.097781, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Samalkha 2', 28.531841, 77.104402, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Samalkha 3', 28.532008, 77.104682, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Surface lot · Victoria Gardens', 28.70649, 77.181754, 'public', 'Surface lot', 20, 'Paid. Likely the MCD standard ₹20/hr, not verified yet.', false, null, null, null::jsonb, false, 'unknown'),
  ('Surface lot · Sadar Bazar 20', 28.595608, 77.122665, 'public', 'Surface lot', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Surface lot · Asalatpur Gaon', 28.629302, 77.078799, 'public', 'Surface lot', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr. Customers only.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Tughlakabad 2', 28.511149, 77.261856, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Multilevel parking · Old Delhi', 28.658943, 77.224295, 'public', 'Multilevel parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Multilevel parking · Old Delhi 2', 28.658974, 77.224123, 'public', 'Multilevel parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Multilevel parking · Old Delhi 3', 28.659042, 77.224528, 'public', 'Multilevel parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Rajendra Nagar', 28.637855, 77.183274, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Gemini Park 3', 28.606197, 77.020966, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Gemini Park 4', 28.606689, 77.022788, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Surface lot · INA Market', 28.57635, 77.213779, 'public', 'Surface lot', 0, 'Free, per OpenStreetMap. Not verified yet.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · West Vinod Nagar 2', 28.622083, 77.291893, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Jwala Nagar Extn', 28.679269, 77.301646, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Street parking · Kailash Colony', 28.553527, 77.242363, 'public', 'Street parking', 20, 'Paid. Likely the MCD standard ₹20/hr, not verified yet.', false, null, null, null::jsonb, false, 'unknown'),
  ('Surface lot · Shahbad Muhammadpur', 28.557525, 77.091742, 'public', 'Surface lot', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Samalkha 4', 28.549655, 77.097926, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Samalkha 5', 28.549844, 77.098731, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Samalkha 6', 28.550018, 77.098164, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Surface lot · Block C5', 28.699198, 77.150062, 'public', 'Surface lot', 20, 'Paid. Likely the MCD standard ₹20/hr, not verified yet. Customers only.', false, null, null, null::jsonb, false, 'unknown'),
  ('Surface lot · Saket 2', 28.525285, 77.212773, 'public', 'Surface lot', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr. Customers only.', false, null, null, null::jsonb, false, 'unknown'),
  ('Surface lot · Pocket 5', 28.590086, 77.056072, 'public', 'Surface lot', 0, 'Free, per OpenStreetMap. Not verified yet. Customers only.', false, null, null, null::jsonb, false, 'unknown'),
  ('Surface lot · Hari Nagar', 28.631221, 77.114609, 'public', 'Surface lot', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr. Customers only.', false, null, null, null::jsonb, false, 'unknown'),
  ('Surface lot · Vinobapuri', 28.566151, 77.251302, 'public', 'Surface lot', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Surface lot · Sangam Vihar', 28.495172, 77.237603, 'public', 'Surface lot', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr. Customers only.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Shumran Lines', 28.577132, 77.111161, 'public', 'Parking', 0, 'Free, per OpenStreetMap. Not verified yet.', false, null, null, null::jsonb, false, 'unknown'),
  ('Surface lot · Khirki', 28.529131, 77.21644, 'public', 'Surface lot', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('DLF South Court Parking', 28.52787, 77.221047, 'public', 'Surface lot', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr. Customers only.', false, null, null, null::jsonb, false, 'unknown'),
  ('MGF Metropolitan Parking', 28.52967, 77.220497, 'public', 'Surface lot', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr. Customers only.', false, null, null, null::jsonb, false, 'unknown'),
  ('Salcon Rasvilas Parking', 28.527507, 77.219636, 'public', 'Surface lot', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr. Customers only.', false, null, null, null::jsonb, false, 'unknown'),
  ('Religare Parking', 28.526932, 77.217169, 'public', 'Surface lot', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr. Customers only.', false, null, null, null::jsonb, false, 'unknown'),
  ('Surface lot · Saket 3', 28.527182, 77.218332, 'public', 'Surface lot', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr. Customers only.', false, null, null, null::jsonb, false, 'unknown'),
  ('Surface lot · Saket 4', 28.526817, 77.21575, 'public', 'Surface lot', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr. Customers only.', false, null, null, null::jsonb, false, 'unknown'),
  ('Surface lot · Saket 5', 28.526862, 77.218934, 'public', 'Surface lot', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr. Customers only.', false, null, null, null::jsonb, false, 'unknown'),
  ('Surface lot · Saket 6', 28.527618, 77.216286, 'public', 'Surface lot', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr. Customers only.', false, null, null, null::jsonb, false, 'unknown'),
  ('Surface lot · Palika Niketan', 28.638893, 77.208056, 'public', 'Surface lot', 20, 'Paid. Likely the MCD standard ₹20/hr, not verified yet.', false, null, null, null::jsonb, false, 'unknown'),
  ('Metro Parking', 28.557248, 77.20691, 'public', 'Multilevel parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Chanakyapuri 2', 28.591714, 77.196161, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Surface lot · Jhilmil Colony', 28.66582, 77.30963, 'public', 'Surface lot', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr. Customers only.', false, null, null, null::jsonb, false, 'unknown'),
  ('Surface lot · Vivek Vihar', 28.662999, 77.314213, 'public', 'Surface lot', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr. Customers only.', false, null, null, null::jsonb, false, 'unknown'),
  ('Surface lot · Vivek Vihar 2', 28.661943, 77.312562, 'public', 'Surface lot', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr. Customers only.', false, null, null, null::jsonb, false, 'unknown'),
  ('Surface lot · Jhilmil Colony 2', 28.660806, 77.311217, 'public', 'Surface lot', 0, 'Free, per OpenStreetMap. Not verified yet. Customers only.', false, null, null, null::jsonb, false, 'unknown'),
  ('Surface lot · Palika Niketan 2', 28.639923, 77.204239, 'public', 'Surface lot', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr. Customers only.', false, null, null, null::jsonb, false, 'unknown'),
  ('Surface lot · Palika Niketan 3', 28.640232, 77.204473, 'public', 'Surface lot', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr. Customers only.', false, null, null, null::jsonb, false, 'unknown'),
  ('Surface lot · Palika Niketan 4', 28.639514, 77.203941, 'public', 'Surface lot', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr. Customers only.', false, null, null, null::jsonb, false, 'unknown'),
  ('Surface lot · Jhilmil Colony 3', 28.664169, 77.310398, 'public', 'Surface lot', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr. Customers only.', false, null, null, null::jsonb, false, 'unknown'),
  ('Surface lot · Jhilmil Colony 4', 28.662442, 77.309273, 'public', 'Surface lot', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr. Customers only.', false, null, null, null::jsonb, false, 'unknown'),
  ('Surface lot · Jhilmil Colony 5', 28.662496, 77.309997, 'public', 'Surface lot', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr. Customers only.', false, null, null, null::jsonb, false, 'unknown'),
  ('Underground parking · Jhilmil Colony', 28.665158, 77.310716, 'public', 'Underground parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr. Customers only.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Badli', 28.739155, 77.139247, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Surface lot · Pandav Nagar', 28.614998, 77.275566, 'public', 'Surface lot', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr. Customers only.', false, null, null, null::jsonb, false, 'unknown'),
  ('Surface lot · Pandav Nagar 2', 28.614635, 77.271986, 'public', 'Surface lot', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr. Customers only.', false, null, null, null::jsonb, false, 'unknown'),
  ('Surface lot · Pandav Nagar 3', 28.617085, 77.278149, 'public', 'Surface lot', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr. Customers only.', false, null, null, null::jsonb, false, 'unknown'),
  ('Surface lot · Kanhaiya Nagar', 28.683843, 77.168233, 'public', 'Surface lot', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr. Customers only.', false, null, null, null::jsonb, false, 'unknown'),
  ('Surface lot · Jwala Nagar Extn', 28.680701, 77.304452, 'public', 'Surface lot', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr. Customers only.', false, null, null, null::jsonb, false, 'unknown'),
  ('Surface lot · Jwala Nagar Extn 2', 28.680017, 77.305069, 'public', 'Surface lot', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr. Customers only.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Rabindra Nagar', 28.600406, 77.226566, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Rabindra Nagar 2', 28.600188, 77.225574, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Sunder Nagar', 28.6109, 77.246568, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Sultanpur', 28.495378, 77.149297, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr. Customers only.', false, null, null, null::jsonb, false, 'unknown'),
  ('Palika Parking', 28.631302, 77.217887, 'public', 'Underground parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Anand Lok', 28.553195, 77.218182, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Anand Lok 2', 28.553406, 77.216932, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Shahpur Jat', 28.551734, 77.21221, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Sunder Nagar 2', 28.600961, 77.237694, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Sunder Nagar 3', 28.598761, 77.239177, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Surface lot · Delhi', 28.618487, 76.930425, 'public', 'Surface lot', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Central Vista 3', 28.611172, 77.212411, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Central Vista 4', 28.611758, 77.212836, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Central Vista 5', 28.61173, 77.213517, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Central Vista 6', 28.611386, 77.213488, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Central Vista 7', 28.611423, 77.212814, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Central Vista 8', 28.61102, 77.212791, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Central Vista 9', 28.610996, 77.213454, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Rabindra Nagar 3', 28.600438, 77.223162, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Rajendra Nagar 2', 28.64251, 77.191768, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Shumran Lines 2', 28.574844, 77.117136, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Chhattarpur', 28.502018, 77.180593, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Surface lot · Mayur Vihar II', 28.619302, 77.304768, 'public', 'Surface lot', 0, 'Free, per OpenStreetMap. Not verified yet.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Mayur Vihar II', 28.61791, 77.30031, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Mayur Vihar II 2', 28.618652, 77.300156, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Chhota Hasanpur 3', 28.63308, 77.308179, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Mayur Vihar II 3', 28.619689, 77.299056, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · West Vinod Nagar 3', 28.61921, 77.297232, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Mayur Vihar II 4', 28.619877, 77.305231, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Mayur Vihar II 5', 28.619375, 77.302404, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Mayur Vihar II 6', 28.619427, 77.302605, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Mayur Vihar II 7', 28.619744, 77.301195, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Sultanpur 2', 28.482052, 77.137305, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Surface lot · IFS Apartments', 28.605856, 77.28867, 'public', 'Surface lot', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Kalkaji', 28.549313, 77.258036, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Surface lot · Sarvapriya Vihar', 28.543899, 77.209508, 'public', 'Surface lot', 0, 'Free, per OpenStreetMap. Not verified yet. Customers only.', false, null, null, null::jsonb, false, 'unknown'),
  ('Surface lot · Okhla Phase III', 28.555388, 77.264903, 'public', 'Surface lot', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Surface lot · Barwala', 28.769397, 77.060879, 'public', 'Surface lot', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Surface lot · West Vinod Nagar 8', 28.620557, 77.290448, 'public', 'Surface lot', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Satya Niketan', 28.590328, 77.175155, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Central Vista 10', 28.617687, 77.213199, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Defence Colony', 28.577639, 77.238803, 'public', 'Parking', 20, 'Paid. Likely the MCD standard ₹20/hr, not verified yet.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Shahpur Jat 2', 28.551546, 77.213625, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Surface lot · Netaji Subhash Place', 28.690459, 77.152532, 'public', 'Surface lot', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Shivaji Place 2', 28.650539, 77.121911, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Surface lot · Pocket 5 2', 28.593024, 77.046102, 'public', 'Surface lot', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Anand Niketan', 28.58394, 77.158849, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Chanakyapuri 3', 28.588307, 77.190245, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · New Ashok Nagar', 28.590408, 77.300613, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Surface lot · DLF Midtown', 28.664521, 77.156168, 'public', 'Surface lot', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Surface lot · Multani Dhanda 2', 28.647281, 77.206562, 'public', 'Surface lot', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr. Customers only.', false, null, null, null::jsonb, false, 'unknown'),
  ('Surface lot · Karkarduma', 28.659176, 77.309599, 'public', 'Surface lot', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Street parking · Kashmiri Market 2', 28.633612, 77.223474, 'public', 'Street parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Surface lot · Kashmiri Market 4', 28.63355, 77.223857, 'public', 'Surface lot', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Surface lot · Model Town', 28.706344, 77.190826, 'public', 'Surface lot', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Metro Parking 2', 28.689272, 77.161761, 'public', 'Surface lot', 20, 'Paid. Likely the MCD standard ₹20/hr, not verified yet.', false, null, null, null::jsonb, false, 'unknown'),
  ('Shamshan Ghat Parking', 28.663668, 77.131966, 'public', 'Multilevel parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Surface lot · Maya Enclave', 28.614282, 77.107899, 'public', 'Surface lot', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Begampur', 28.727045, 77.085967, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Begampur 2', 28.726719, 77.08598, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Surface lot · Pandav Nagar 4', 28.619086, 77.287632, 'public', 'Surface lot', 0, 'Free, per OpenStreetMap. Not verified yet.', false, null, null, null::jsonb, false, 'unknown'),
  ('Surface lot · Pandav Nagar 5', 28.619578, 77.288861, 'public', 'Surface lot', 0, 'Free, per OpenStreetMap. Not verified yet.', false, null, null, null::jsonb, false, 'unknown'),
  ('Surface lot · Pandav Nagar 6', 28.61889, 77.287126, 'public', 'Surface lot', 0, 'Free, per OpenStreetMap. Not verified yet.', false, null, null, null::jsonb, false, 'unknown'),
  ('Surface lot · Pandav Nagar 7', 28.619497, 77.28865, 'public', 'Surface lot', 0, 'Free, per OpenStreetMap. Not verified yet.', false, null, null, null::jsonb, false, 'unknown'),
  ('Charj Karo 4', 28.633515, 77.216504, 'public', 'EV charging', 20, 'Charging price set by the operator. Parking price not verified yet.', true, 'Connector not listed', null, null::jsonb, false, 'unknown'),
  ('Surface lot · Andrews Ganj Extension 2', 28.556603, 77.232496, 'public', 'Surface lot', 20, 'Paid. Likely the MCD standard ₹20/hr, not verified yet.', false, null, null, null::jsonb, false, 'unknown'),
  ('Surface lot · Jahangir Puri', 28.721903, 77.175801, 'public', 'Surface lot', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr. Customers only.', false, null, null, null::jsonb, false, 'unknown'),
  ('Surface lot · Malka Ganj', 28.6742, 77.216056, 'public', 'Surface lot', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Surface lot · Malka Ganj 2', 28.674448, 77.216068, 'public', 'Surface lot', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Surface lot · Malka Ganj 3', 28.674292, 77.216528, 'public', 'Surface lot', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Sector 3', 28.551935, 77.179548, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Multilevel parking · Sarojini Nagar', 28.575386, 77.198204, 'public', 'Multilevel parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Lodhi Estate', 28.591388, 77.22215, 'public', 'Parking', 0, 'Free, per OpenStreetMap. Not verified yet.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Willingdon Crescent', 28.602676, 77.197968, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr. Customers only.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Willingdon Crescent 2', 28.603892, 77.199605, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr. Customers only.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Connaught Place 2', 28.626651, 77.222957, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Satbari', 28.489231, 77.184936, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr. Customers only.', false, null, null, null::jsonb, false, 'unknown'),
  ('Surface lot · Sector 10', 28.718379, 77.111504, 'public', 'Surface lot', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Sector 10', 28.718097, 77.113492, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Hauz Rani', 28.528044, 77.211519, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Surface lot · Nand Nagari', 28.698286, 77.318506, 'public', 'Surface lot', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Sector 10 2', 28.720083, 77.110943, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Sector 10 3', 28.717998, 77.114469, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · South Extension I', 28.570316, 77.218194, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Surface lot · Hauz Khas', 28.554022, 77.195419, 'public', 'Surface lot', 20, 'Paid. Likely the MCD standard ₹20/hr, not verified yet.', false, null, null, null::jsonb, false, 'unknown'),
  ('Surface lot · Connaught Place 9', 28.633929, 77.219086, 'public', 'Surface lot', 20, 'Paid. Likely the MCD standard ₹20/hr, not verified yet.', false, null, null, null::jsonb, false, 'unknown'),
  ('Street parking · D Block', 28.640111, 77.298604, 'public', 'Street parking', 0, 'Free, per OpenStreetMap. Not verified yet. Customers only.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Qutub Vihar', 28.569576, 77.039397, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · East School Block', 28.628337, 77.298572, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Navmart Parking', 28.572327, 77.140161, 'public', 'Surface lot', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Surface lot · Chanan Singh Park', 28.606843, 77.139205, 'public', 'Surface lot', 0, 'Free, per OpenStreetMap. Not verified yet. Customers only.', false, null, null, null::jsonb, false, 'unknown'),
  ('Surface lot · Pocket 5 3', 28.589649, 77.03797, 'public', 'Surface lot', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Surface lot · Badli Industrial Area Phase 2', 28.745988, 77.116473, 'public', 'Surface lot', 0, 'Free, per OpenStreetMap. Not verified yet.', false, null, null, null::jsonb, false, 'unknown'),
  ('Surface lot · South Extension II', 28.568162, 77.220148, 'public', 'Surface lot', 20, 'Paid. Likely the MCD standard ₹20/hr, not verified yet.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Kashmere Gate 3', 28.664731, 77.232116, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Surface lot · Hiran Kudna', 28.676126, 77.000909, 'public', 'Surface lot', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · DDA SFS Flats', 28.670438, 77.182155, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Surface lot · East Patel Nagar', 28.645377, 77.177626, 'public', 'Surface lot', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · East Patel Nagar', 28.645651, 77.178223, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Surface lot · East Patel Nagar 2', 28.645634, 77.17763, 'public', 'Surface lot', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Surface lot · East Patel Nagar 3', 28.645149, 77.178612, 'public', 'Surface lot', 20, 'Paid. Likely the MCD standard ₹20/hr, not verified yet.', false, null, null, null::jsonb, false, 'unknown'),
  ('Surface lot · East Patel Nagar 4', 28.645386, 77.177371, 'public', 'Surface lot', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Surface lot · East Patel Nagar 5', 28.645656, 77.177387, 'public', 'Surface lot', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Surface lot · Sector 10 2', 28.73046, 77.12265, 'public', 'Surface lot', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Rooftop parking · East Patel Nagar', 28.64377, 77.178089, 'public', 'Rooftop parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Surface lot · East Patel Nagar 6', 28.64395, 77.177992, 'public', 'Surface lot', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Surface lot · Rajendra Nagar 2', 28.643391, 77.178486, 'public', 'Surface lot', 20, 'Paid. Likely the MCD standard ₹20/hr, not verified yet.', false, null, null, null::jsonb, false, 'unknown'),
  ('Surface lot · Netaji Subhash Place 2', 28.692242, 77.151824, 'public', 'Surface lot', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Surface lot · Netaji Subhash Place 3', 28.692693, 77.151989, 'public', 'Surface lot', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Surface lot · Netaji Subhash Place 4', 28.69357, 77.149207, 'public', 'Surface lot', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Surface lot · Netaji Subhash Place 5', 28.693128, 77.150622, 'public', 'Surface lot', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Hauz Khas Enclave', 28.55162, 77.203322, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Shahbad Muhammadpur 5', 28.553453, 77.087245, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Long and Short Term Parking', 28.55467, 77.088193, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Kapil Vihar', 28.696435, 77.14215, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Rohit Kunj', 28.681295, 77.128441, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Pacific Mall Parking', 28.645804, 77.31997, 'public', 'Surface lot', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Pacific Mall Parking 2', 28.646454, 77.319984, 'public', 'Surface lot', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('EDM Parking', 28.641303, 77.316925, 'public', 'Surface lot', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('EDM Parking 2', 28.640884, 77.317331, 'public', 'Surface lot', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('EDM Parking 3', 28.641651, 77.316601, 'public', 'Surface lot', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Adchini', 28.539069, 77.200908, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Jaipur Estate 3', 28.588553, 77.256193, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Surface lot · Dwarka', 28.602171, 77.026763, 'public', 'Surface lot', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Municipal Corporation Department Parking', 28.591691, 77.042268, 'public', 'Surface lot', 20, 'Paid. Likely the MCD standard ₹20/hr, not verified yet.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Amberhai 2', 28.581255, 77.038758, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Prem Nagar', 28.632986, 77.087761, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Shahbad Muhammadpur 6', 28.559209, 77.084256, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Mohan Estate Metro Parking', 28.519316, 77.294012, 'public', 'Surface lot', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Press Enclave 2', 28.523037, 77.207361, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Press Enclave 3', 28.523898, 77.207995, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Press Enclave 4', 28.522899, 77.208379, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Middle Shankar Vihar', 28.562516, 77.121249, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Central Vista 11', 28.617315, 77.21419, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Okhla', 28.56025, 77.278443, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Surface lot · Goyla Khurd', 28.596343, 77.020379, 'public', 'Surface lot', 0, 'Free, per OpenStreetMap. Not verified yet.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Delhi', 28.571505, 76.93439, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Delhi 2', 28.572585, 76.93445, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Jasola Vihar', 28.539691, 77.287004, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Jasola Vihar 2', 28.539916, 77.290302, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('South Extension 1', 28.569215, 77.220298, 'public', 'Surface lot', 20, 'Paid. Likely the MCD standard ₹20/hr, not verified yet.', false, null, null, null::jsonb, false, 'unknown'),
  ('Surface lot · Rabindra Nagar', 28.596874, 77.222984, 'public', 'Surface lot', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Surface lot · Safdarjung', 28.592283, 77.216539, 'public', 'Surface lot', 0, 'Free, per OpenStreetMap. Not verified yet.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Gharoli', 28.619755, 77.324868, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Sanjay Basti', 28.707106, 77.224944, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Sanjay Basti 2', 28.710989, 77.228493, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Institutional Area', 28.597283, 77.101595, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · JJ Colony', 28.626034, 77.065992, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Cornwallis Colony 2', 28.610214, 77.23725, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Surface lot · Pocket - 4, Mayur Vihar Phase 1', 28.597772, 77.294908, 'public', 'Surface lot', 0, 'Free, per OpenStreetMap. Not verified yet.', false, null, null, null::jsonb, false, 'unknown'),
  ('Surface lot · Pocket - 4, Mayur Vihar Phase 1 2', 28.598067, 77.295187, 'public', 'Surface lot', 0, 'Free, per OpenStreetMap. Not verified yet.', false, null, null, null::jsonb, false, 'unknown'),
  ('Balaji Mandir Parking', 28.731303, 77.108095, 'public', 'Surface lot', 0, 'Free, per OpenStreetMap. Not verified yet.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Bhavishya Nidhi Enclave', 28.538469, 77.208516, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Shivalik', 28.537115, 77.208462, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Surface lot · Old Delhi', 28.659505, 77.226627, 'public', 'Surface lot', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Surface lot · Old Delhi 2', 28.659024, 77.224282, 'public', 'Surface lot', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Mori Gate', 28.661121, 77.223745, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Lotus Temple Parking', 28.552112, 77.260688, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Ber Sarai 2', 28.549049, 77.167796, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Vasant Vihar 2', 28.54922, 77.167704, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Ber Sarai 3', 28.548362, 77.167321, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Ber Sarai 4', 28.548087, 77.167084, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · East Patel Nagar 2', 28.6446, 77.177734, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Surface lot · Jeevan Sarita 2', 28.682215, 77.309971, 'public', 'Surface lot', 0, 'Free, per OpenStreetMap. Not verified yet.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Vishwas Nagar', 28.661223, 77.297243, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Vishwas Nagar 2', 28.661252, 77.297407, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Vishwas Nagar 3', 28.661266, 77.297572, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Vishwas Nagar 4', 28.661296, 77.297727, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Vishwas Nagar 5', 28.661196, 77.297068, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Vishwas Nagar 6', 28.661318, 77.297881, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Raisina Hill', 28.614917, 77.210392, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Raisina Hill 2', 28.612775, 77.210281, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Raisina Hill 3', 28.613253, 77.210312, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Raisina Hill 4', 28.614432, 77.210388, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Central Vista 12', 28.615073, 77.21138, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Raisina Hill 5', 28.613569, 77.200719, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Raisina Hill 6', 28.615021, 77.200765, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Raisina Hill 7', 28.613458, 77.204262, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Raisina Hill 8', 28.61478, 77.204412, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Kashmere Gate 4', 28.668499, 77.229557, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Moti Bagh (East)', 28.662235, 77.186243, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Surface lot · Arjun Vihar 2', 28.587584, 77.148063, 'public', 'Surface lot', 0, 'Free, per OpenStreetMap. Not verified yet. Customers only.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Raisina Hill 9', 28.612022, 77.207299, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Raisina Hill 10', 28.611681, 77.206744, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Naya Bazaar', 28.65511, 77.216399, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Surface lot · Cavalry Line', 28.695022, 77.212955, 'public', 'Surface lot', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('School Parking Lot', 28.581986, 77.194568, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Chanakyapuri 4', 28.585417, 77.191187, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Eros', 28.549573, 77.251974, 'public', 'Multilevel parking', 20, 'Paid. Likely the MCD standard ₹20/hr, not verified yet.', false, null, null, null::jsonb, false, 'unknown'),
  ('Surface lot · East Block', 28.565352, 77.18544, 'public', 'Surface lot', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Malviya Nagar', 28.535859, 77.213629, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Visitors'' parking', 28.540127, 77.184891, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Dwarka 7', 28.599768, 77.032403, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Kalkaji 2', 28.551545, 77.25604, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Kalkaji 3', 28.547734, 77.253097, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Surface lot · Hazrat Khwaja Mir Dard Colony', 28.641912, 77.223204, 'public', 'Surface lot', 20, 'Paid. Likely the MCD standard ₹20/hr, not verified yet.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Hazrat Khwaja Mir Dard Colony', 28.641043, 77.222752, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Sita Ram Bazaar', 28.643614, 77.222337, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Samaspur', 28.608898, 77.275676, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Surface lot · Pandav Nagar 8', 28.614208, 77.270928, 'public', 'Surface lot', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr. Customers only.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Shakarpur 2', 28.623378, 77.269429, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Shakarpur 3', 28.623171, 77.268761, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Surface lot · Shalimar Bagh', 28.708506, 77.166274, 'public', 'Surface lot', 20, 'Paid. Likely the MCD standard ₹20/hr, not verified yet.', false, null, null, null::jsonb, false, 'unknown'),
  ('IIT Hospital', 28.545493, 77.188603, 'public', 'Surface lot', 0, 'Free, per OpenStreetMap. Not verified yet.', false, null, null, null::jsonb, false, 'unknown'),
  ('Visitors Parking', 28.545603, 77.186629, 'public', 'Surface lot', 0, 'Free, per OpenStreetMap. Not verified yet.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Raj Nagar II', 28.574179, 77.094278, 'public', 'Parking', 0, 'Free, per OpenStreetMap. Not verified yet.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Greater Kailash I 3', 28.553866, 77.231603, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Greater Kailash I 4', 28.553701, 77.230614, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Razapur 2', 28.70895, 77.122851, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Navjeevan Vihar', 28.530323, 77.197466, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Said-ul-Ajaib', 28.520495, 77.200898, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Press Enclave 5', 28.52843, 77.20487, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Surface lot · Haiderpur', 28.721583, 77.141786, 'public', 'Surface lot', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Surface lot · Tis Hazari', 28.666042, 77.215101, 'public', 'Surface lot', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Surface lot · Tis Hazari 2', 28.667123, 77.21315, 'public', 'Surface lot', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Anand Vihar', 28.648034, 77.315738, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Tughlakabad Metro Parking', 28.503325, 77.298954, 'public', 'Surface lot', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Street parking · Freedom Fighters Enclave', 28.514508, 77.197032, 'public', 'Street parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Mundka', 28.684658, 77.012416, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Shahdara', 28.674182, 77.288685, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Shahdara 2', 28.674301, 77.289105, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Jwala Nagar', 28.674179, 77.29395, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Shahdara 3', 28.673999, 77.289192, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Shahdara 4', 28.673906, 77.288717, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Surface lot · Pandav Nagar 9', 28.617553, 77.278896, 'public', 'Surface lot', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Multilevel parking · Cornwallis Colony', 28.609848, 77.235817, 'public', 'Multilevel parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Kanti Nagar Extension', 28.672348, 77.278514, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Indraprastha Estate 10', 28.623793, 77.241491, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Dilshad Garden', 28.688747, 77.324788, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Jeevan Sarita 2', 28.679352, 77.308068, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Seelampur', 28.669884, 77.264699, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Badarpur 2', 28.493167, 77.302721, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Karkarduma', 28.656213, 77.297877, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Surface lot · Beri Wala Bagh', 28.666345, 77.207481, 'public', 'Surface lot', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Kanhaiya Nagar', 28.682205, 77.165156, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Kanhaiya Nagar 2', 28.683091, 77.164696, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Kanhaiya Nagar 3', 28.682082, 77.164161, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Dena Ram Park', 28.672966, 77.170577, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Tis Hazari', 28.665144, 77.216589, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Sarai Rohilla', 28.666671, 77.198158, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Central Vista 13', 28.611844, 77.212417, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Rakab Ganj', 28.619132, 77.212001, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Central Vista 14', 28.616522, 77.212733, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Central Vista 15', 28.61608, 77.21275, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Central Vista 16', 28.615639, 77.212663, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · DTC Colony', 28.651109, 77.158068, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Seelampur 2', 28.675907, 77.264223, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Connaught Place 3', 28.628707, 77.218157, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Raisina Hill 11', 28.616299, 77.206122, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Surface lot · Hudco Place', 28.563401, 77.224185, 'public', 'Surface lot', 20, 'Paid. Likely the MCD standard ₹20/hr, not verified yet.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Gandhi Vihar', 28.730571, 77.201283, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Gorakh Park', 28.684999, 77.282006, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Nizamuddin 2', 28.591066, 77.236294, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Surface lot · Sector 10 3', 28.722419, 77.113042, 'public', 'Surface lot', 20, 'Paid. Likely the MCD standard ₹20/hr, not verified yet. Customers only.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Sector 10 4', 28.723224, 77.111559, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Surface lot · Razapur 2', 28.708072, 77.125913, 'public', 'Surface lot', 20, 'Paid. Likely the MCD standard ₹20/hr, not verified yet.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Paharganj', 28.643627, 77.21859, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Paharganj 2', 28.642693, 77.218764, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Hazrat Khwaja Mir Dard Colony 2', 28.642223, 77.222625, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Valmiki Colony 2', 28.668388, 77.248995, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Sunder Nagar 4', 28.607025, 77.241165, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Indraprastha Estate 11', 28.621527, 77.239955, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Samaspur 2', 28.615481, 77.279822, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Surface lot · North Moti Bagh', 28.585317, 77.182092, 'public', 'Surface lot', 0, 'Free, per OpenStreetMap. Not verified yet.', false, null, null, null::jsonb, false, 'unknown'),
  ('Surface lot · Nand Nagari 2', 28.686741, 77.308737, 'public', 'Surface lot', 0, 'Free, per OpenStreetMap. Not verified yet. Customers only.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Hauz Rani 2', 28.528504, 77.213414, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Madangir', 28.521637, 77.232163, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Chirag Delhi 2', 28.539456, 77.231591, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Madangir 2', 28.526993, 77.232111, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · D Block', 28.638824, 77.294865, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Surface lot · D Block', 28.639899, 77.294612, 'public', 'Surface lot', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · D Block 2', 28.640145, 77.29413, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Kishangarh 3', 28.509782, 77.164966, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Babarpur', 28.687728, 77.282031, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Vishwas Nagar 7', 28.659589, 77.287154, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Kapashera', 28.520453, 77.060968, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Surface lot · Godavari Apartments', 28.525009, 77.25456, 'public', 'Surface lot', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Pushpanjali Enclave 7', 28.698091, 77.109542, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Pushpanjali Enclave 8', 28.69907, 77.114895, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Pushpanjali Enclave 9', 28.695475, 77.11827, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Hauz Khas Deer Park Parking', 28.557346, 77.188559, 'public', 'Surface lot', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking for Faculty & Students', 28.610519, 77.035983, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking for Staff & Students', 28.609095, 77.036359, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Dwarka 8', 28.610457, 77.039569, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Surface lot · New Ashok Nagar', 28.592672, 77.295904, 'public', 'Surface lot', 0, 'Free, per OpenStreetMap. Not verified yet.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Kishangarh 4', 28.513708, 77.168471, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Karkarduma 2', 28.64584, 77.294797, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Gemini Park 5', 28.613862, 76.992527, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Yusuf Sarai Market', 28.558874, 77.207531, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown'),
  ('Parking · Yusuf Sarai Market 2', 28.559267, 77.208144, 'public', 'Parking', 20, 'Price not verified yet. MCD on-street parking is usually ₹20/hr.', false, null, null, null::jsonb, false, 'unknown')
) as seed(name, lat, lng, ownership, type, price_per_hour, price_note, charging, connector_type, charging_speed_kw, availability, verified, status)
where not exists (select 1 from spots where spots.name = seed.name);
