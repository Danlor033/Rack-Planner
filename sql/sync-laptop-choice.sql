-- The laptop an admin chose to do the syncing. While it is on and its last
-- round worked it syncs, and the others wait; when it is off, paused, signed
-- out of JSTERP or has not synced for 45 seconds, any ready laptop takes over
-- as before. None chosen: automatic, as before.
alter table public.rack_sync_devices add column preferred boolean not null default false;
grant select (preferred) on public.rack_sync_devices to anon, authenticated;

create or replace function public.rack_prefer_device(p_id uuid) returns void
language plpgsql security definer set search_path = '' as $$
begin
  if not (public.rack_open() or public.rack_role() = 'admin') then
    raise exception 'Only an admin can choose the syncing laptop.';
  end if;
  update public.rack_sync_devices set preferred = coalesce(id = p_id, false)
  where preferred is distinct from coalesce(id = p_id, false);
end $$;
revoke execute on function public.rack_prefer_device(uuid) from public, anon;
grant execute on function public.rack_prefer_device(uuid) to authenticated;

create or replace function public.jst_checkin(p_secret text, p_version text default null,
  p_platform text default null, p_jst_user text default null, p_ok boolean default null,
  p_message text default null) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  h text := public.rack_device_hash(p_secret);
  d public.rack_sync_devices;
  pref public.rack_sync_devices;
  chosen boolean;
  note public.rack_sync;
  age interval;
  m text;
begin
  if length(coalesce(p_secret, '')) < 20 then raise exception 'bad laptop secret'; end if;
  select * into d from public.rack_sync_devices where secret_hash = h;
  if not found then
    insert into public.rack_sync_devices (secret_hash, name)
    values (h, 'Laptop ' || ((select count(*) from public.rack_sync_devices) + 1))
    returning * into d;
  end if;

  select * into pref from public.rack_sync_devices where preferred limit 1;
  chosen := found and not pref.paused and (pref.approved or public.rack_open());

  select * into note from public.rack_sync where name = 'jsterp-4kb';
  age := now() - note.synced_at;
  if d.paused then m := 'paused';
  elsif not (d.approved or public.rack_open()) then m := 'pending';
  -- The chosen laptop syncs, unless JSTERP failed it last round.
  elsif chosen and pref.id = d.id and coalesce(p_ok, true) then m := 'sync';
  -- The others wait while it keeps syncing.
  elsif chosen and pref.id <> d.id and pref.last_sync_at > now() - interval '45 seconds' then m := 'standby';
  elsif note.ok and age < interval '45 seconds' and coalesce(note.info ->> 'device', '') <> d.id::text then m := 'standby';
  else m := 'sync';
  end if;

  update public.rack_sync_devices set
    mode = m, last_seen = now(),
    version = coalesce(p_version, version), platform = coalesce(p_platform, platform),
    jst_user = coalesce(p_jst_user, jst_user), jst_ok = coalesce(p_ok, jst_ok),
    jst_message = case when p_ok is null then jst_message when p_ok then null else p_message end
  where id = d.id;

  if p_ok is false and m in ('sync', 'standby')
     and (note.name is null or not note.ok or age > interval '90 seconds') then
    insert into public.rack_sync (name, synced_at, ok, message, info)
    values ('jsterp-4kb', now(), false, d.name || ': ' || coalesce(p_message, 'unknown'),
            jsonb_build_object('device', d.id, 'deviceName', d.name))
    on conflict (name) do update
      set synced_at = excluded.synced_at, ok = false, message = excluded.message, info = excluded.info;
  end if;

  return jsonb_build_object('id', d.id, 'name', d.name, 'mode', m,
    'zones', coalesce((select s.value from public.rack_settings s where s.key = 'jst_zones'), '[]'::jsonb),
    'every', coalesce((select (s.value #>> '{}')::numeric from public.rack_settings s where s.key = 'jst_interval'), 30));
end $$;
