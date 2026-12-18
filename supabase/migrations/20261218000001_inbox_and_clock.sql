-- Server inbox for entries logged on the iPhone, and a clock clamp for
-- last-write-wins.
--
-- The iPhone's App Intents (Back Tap, Shortcuts, Siri) run without the app
-- and can't use its Supabase session: refreshing it from Swift would rotate
-- the refresh token and sign the app out. Instead each signed-in phone
-- registers a per-device upload secret (only its SHA-256 is stored here), and
-- the `inbox` edge function accepts entries carrying that secret, writing
-- them to juno_inbox with the service role. Any signed-in device drains the
-- inbox on sync and turns the entries into transactions.

-- ── Devices ────────────────────────────────────────────────────────────────

create table if not exists public.juno_devices (
  token_hash text primary key,
  user_id uuid not null default auth.uid() references auth.users on delete cascade,
  label text not null default '',
  created_at timestamptz not null default now(),
  last_used_at timestamptz,
  -- Daily upload quota, counted by the edge function (juno_device_take).
  used_on date,
  used_today integer not null default 0
);

create index if not exists juno_devices_user on public.juno_devices (user_id);

alter table public.juno_devices enable row level security;

-- Owners may see and remove their devices; rows are only written by the
-- functions below.
drop policy if exists devices_select_own on public.juno_devices;
create policy devices_select_own on public.juno_devices
  for select to authenticated using (user_id = auth.uid());
drop policy if exists devices_delete_own on public.juno_devices;
create policy devices_delete_own on public.juno_devices
  for delete to authenticated using (user_id = auth.uid());

revoke all on public.juno_devices from anon;
revoke insert, update on public.juno_devices from authenticated;

-- Registers (or relabels) this device's secret hash for the signed-in user.
-- A hash already held by another user is refused.
create or replace function public.juno_register_device(p_hash text, p_label text)
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  v_user uuid := auth.uid();
begin
  if v_user is null then
    raise exception 'not signed in' using errcode = '42501';
  end if;
  if p_hash is null or p_hash !~ '^[0-9a-f]{64}$' then
    raise exception 'device hash must be 64 lowercase hex characters' using errcode = '22023';
  end if;
  insert into public.juno_devices as d (token_hash, user_id, label)
  values (p_hash, v_user, left(coalesce(p_label, ''), 80))
  on conflict (token_hash) do update
    set label = excluded.label
    where d.user_id = v_user;
  if not found then
    raise exception 'device is registered to another account' using errcode = '42501';
  end if;
end $$;

revoke all on function public.juno_register_device(text, text) from public, anon;
grant execute on function public.juno_register_device(text, text) to authenticated;

-- Takes p_n uploads from the device's daily quota (UTC days), atomically.
-- Returns false (and changes nothing) when the device is unknown or the
-- quota would be exceeded. Service role only.
create or replace function public.juno_device_take(p_hash text, p_n integer, p_limit integer)
returns boolean
language plpgsql
security definer
set search_path = public
as $$
declare
  v_today date := (now() at time zone 'utc')::date;
begin
  update public.juno_devices d
     set used_today = (case when d.used_on = v_today then d.used_today else 0 end) + p_n,
         used_on = v_today,
         last_used_at = now()
   where d.token_hash = p_hash
     and p_n > 0
     and (case when d.used_on = v_today then d.used_today else 0 end) + p_n <= p_limit;
  return found;
end $$;

revoke all on function public.juno_device_take(text, integer, integer) from public, anon, authenticated;
grant execute on function public.juno_device_take(text, integer, integer) to service_role;

-- ── Inbox ──────────────────────────────────────────────────────────────────

create table if not exists public.juno_inbox (
  user_id uuid not null references auth.users on delete cascade,
  id uuid not null,
  item jsonb not null,
  created_at timestamptz not null default now(),
  primary key (user_id, id)
);

create index if not exists juno_inbox_created on public.juno_inbox (user_id, created_at);

alter table public.juno_inbox enable row level security;

-- Owners read and delete (drain) their entries; only the edge function,
-- with the service role, inserts.
drop policy if exists inbox_select_own on public.juno_inbox;
create policy inbox_select_own on public.juno_inbox
  for select to authenticated using (user_id = auth.uid());
drop policy if exists inbox_delete_own on public.juno_inbox;
create policy inbox_delete_own on public.juno_inbox
  for delete to authenticated using (user_id = auth.uid());

revoke all on public.juno_inbox from anon;
revoke insert, update on public.juno_inbox from authenticated;

-- ── Clock clamp ────────────────────────────────────────────────────────────
--
-- A device whose clock runs ahead stamps its edits in the future, and they
-- would then beat every later edit from the other devices. An incoming
-- updated_at more than five minutes ahead of the server is clamped to that.
-- The rest is unchanged from 20261001000003_server_lww.sql.
create or replace function public.juno_touch() returns trigger
language plpgsql as $$
begin
  if new.updated_at > now() + interval '5 minutes' then
    new.updated_at := now() + interval '5 minutes';
  end if;
  if tg_op = 'UPDATE' and new.updated_at < old.updated_at then
    new := old;
  end if;
  new.server_updated_at := now();
  return new;
end $$;

-- The table-setup helper is for migrations only.
revoke execute on function public.juno_table(text) from public, anon, authenticated;
