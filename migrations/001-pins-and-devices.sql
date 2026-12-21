-- Bibs update 001: optional 4-digit PINs, one name usable from several apps or phones,
-- and organisers can mark a "says paid" as not received.
-- Paste into Supabase > SQL Editor and press Run. Safe to run once. Keeps all existing data.

-- ---------- data ----------
create table public.player_devices (
  player_id uuid not null references public.players(id) on delete cascade,
  device_hash text not null,
  created_at timestamptz not null default now(),
  primary key (player_id, device_hash)
);
create index player_devices_by_device on public.player_devices (device_hash);
alter table public.player_devices enable row level security;
revoke all on public.player_devices from anon, authenticated, public;

insert into public.player_devices (player_id, device_hash)
  select id, device_hash from public.players where device_hash is not null;

alter table public.device_blocks add column player_id uuid references public.players(id) on delete cascade;
update public.device_blocks b set player_id = p.id from public.players p
  where p.blocked_device = b.device_hash and p.group_id = b.group_id;

alter table public.players
  add column pin_hash text,
  add column pin_fails int not null default 0,
  add column pin_locked_until timestamptz;
alter table public.players drop column device_hash, drop column blocked_device;
alter table public.players add column old_declined boolean not null default false;
alter table public.signups add column declined boolean not null default false;

-- ---------- helpers ----------
create or replace function bibs_private.me(gid uuid, dh text) returns public.players language sql stable as $$
  select p.* from public.players p join public.player_devices d on d.player_id = p.id
  where p.group_id = gid and d.device_hash = dh and not p.blocked limit 1
$$;

create function bibs_private.attach(gid uuid, pid uuid, dh text) returns void language sql as $$
  delete from public.player_devices d using public.players p
    where d.player_id = p.id and p.group_id = gid and d.device_hash = dh and p.id <> pid;
  insert into public.player_devices (player_id, device_hash) values (pid, dh) on conflict do nothing;
$$;

-- ---------- player functions ----------
create or replace function public.get_state(p_slug text, p_device text) returns jsonb
language plpgsql security definer set search_path = public, extensions, pg_temp as $$
declare g public.groups; dh text; m public.players; cap int; r jsonb; org boolean;
begin
  g := bibs_private.grp(p_slug); dh := bibs_private.dev(p_device); cap := bibs_private.cap(g);
  m := bibs_private.me(g.id, dh); org := bibs_private.is_org(g.id);
  select jsonb_build_object(
    'name', g.name, 'open', g.open, 's', g.settings, 'now', now(), 'isOrg', org,
    'me', m.name, 'hasPin', m.pin_hash is not null,
    'phoneBlocked', exists(select 1 from device_blocks b where b.group_id = g.id and b.device_hash = dh),
    'squad', coalesce((select jsonb_agg(name order by created_at) from players where group_id = g.id and not blocked), '[]'),
    'ins', coalesce((select jsonb_agg(nm order by id) from bibs_private.active(g.current_week)), '[]'),
    'guests', coalesce((select jsonb_object_agg(nm, host) from bibs_private.active(g.current_week) where player_id is null), '{}'),
    'teams', coalesce((select jsonb_object_agg(nm, team) from bibs_private.active(g.current_week) where team is not null and pos <= cap), '{}'),
    'paid', coalesce((select jsonb_object_agg(nm, true) from bibs_private.active(g.current_week) where paid), '{}'),
    'claimed', coalesce((select jsonb_object_agg(nm, true) from bibs_private.active(g.current_week) where claimed and not paid), '{}'),
    'myBal', case when m.id is null then 0 else bibs_private.balance(m.id) end,
    'myOldClaimed', coalesce(m.old_claimed, false),
    'declined', m.id is not null and (
      exists(select 1 from signups s where s.week_id = g.current_week and s.left_at is null and s.declined and not s.paid and (s.player_id = m.id or s.host_id = m.id))
      or (m.old_declined and bibs_private.balance(m.id) > 0)),
    'undo', coalesce((
      select jsonb_agg(jsonb_build_object('name', coalesce(p.name, s.guest_name),
               'i', (select count(*) from signups x where x.week_id = s.week_id and x.left_at is null and x.id < s.id),
               'until', s.left_at + interval '30 seconds'))
      from signups s left join players p on p.id = s.player_id
      where m.id is not null and s.week_id = g.current_week and s.left_at > now() - interval '30 seconds'
        and not s.left_by_org and (s.player_id = m.id or s.host_id = m.id)
        and not exists (select 1 from signups y where y.week_id = s.week_id and y.name_key = s.name_key and y.left_at is null)), '[]')
  ) into r;
  if org then
    r := r || jsonb_build_object(
      'bal', coalesce((select jsonb_object_agg(p.name, b.v) from players p
                        cross join lateral (select bibs_private.balance(p.id) v) b where p.group_id = g.id and b.v > 0), '{}'),
      'oldClaimed', coalesce((select jsonb_object_agg(name, true) from players where group_id = g.id and old_claimed), '{}'),
      'blocked', coalesce((select jsonb_agg(name order by name) from players where group_id = g.id and blocked), '[]'),
      'onPhone', coalesce((select jsonb_object_agg(p.name, true) from players p
                           where p.group_id = g.id and exists(select 1 from player_devices d where d.player_id = p.id)), '{}'),
      'pins', coalesce((select jsonb_object_agg(name, true) from players where group_id = g.id and pin_hash is not null), '{}'));
  end if;
  return r;
end $$;

create or replace function public.claim_name(p_slug text, p_device text, p_name text, p_existing boolean default false) returns jsonb
language plpgsql security definer set search_path = public, extensions, pg_temp as $$
declare g public.groups; dh text; n text; k text; p public.players;
begin
  g := bibs_private.grp(p_slug); dh := bibs_private.dev(p_device);
  if exists(select 1 from device_blocks where group_id = g.id and device_hash = dh) then raise exception 'You can''t sign up to this game.'; end if;
  n := bibs_private.check_name(p_name); k := lower(n);
  select * into p from players where group_id = g.id and name_key = k;
  if found then
    if p.blocked then raise exception 'The organiser has blocked that name.'; end if;
    if not p_existing then return jsonb_build_object('status','exists','name',p.name); end if;
    if exists(select 1 from player_devices where player_id = p.id and device_hash <> dh) then
      return jsonb_build_object('status', case when p.pin_hash is null then 'taken' else 'pin' end, 'name', p.name);
    end if;
    perform bibs_private.attach(g.id, p.id, dh);
    return jsonb_build_object('status','ok','name',p.name);
  end if;
  if p_existing then raise exception 'That name isn''t on the list.'; end if;
  if exists(select 1 from signups where week_id = g.current_week and name_key = k and left_at is null) then
    return jsonb_build_object('status','exists','name',n);
  end if;
  if (select count(*) from players where group_id = g.id) >= 300 then raise exception 'The squad list is full. Ask the organiser.'; end if;
  insert into players(group_id, name, name_key) values (g.id, n, k) returning * into p;
  perform bibs_private.attach(g.id, p.id, dh);
  return jsonb_build_object('status','ok','name',n);
end $$;

create function public.claim_with_pin(p_slug text, p_device text, p_name text, p_pin text) returns jsonb
language plpgsql security definer set search_path = public, extensions, pg_temp as $$
declare g public.groups; dh text; p public.players; left_tries int;
begin
  g := bibs_private.grp(p_slug); dh := bibs_private.dev(p_device);
  if exists(select 1 from device_blocks where group_id = g.id and device_hash = dh) then raise exception 'You can''t sign up to this game.'; end if;
  select * into p from players where group_id = g.id and name_key = lower(btrim(p_name)) for update;
  if not found or p.blocked then raise exception 'That name isn''t on the list.'; end if;
  if p.pin_hash is null then raise exception 'There''s no PIN for that name. Ask the organiser to free it up.'; end if;
  if p.pin_locked_until > now() then raise exception 'Too many wrong PINs. Try again in % minutes, or ask the organiser.', ceil(extract(epoch from p.pin_locked_until - now()) / 60); end if;
  if coalesce(p_pin,'') !~ '^\d{4}$' or extensions.crypt(p_pin, p.pin_hash) <> p.pin_hash then
    if p.pin_fails + 1 >= 5 then
      update players set pin_fails = 0, pin_locked_until = now() + interval '15 minutes' where id = p.id;
      return jsonb_build_object('status','locked');
    end if;
    update players set pin_fails = pin_fails + 1 where id = p.id;
    left_tries := 4 - p.pin_fails;
    return jsonb_build_object('status','wrong','left', left_tries);
  end if;
  update players set pin_fails = 0, pin_locked_until = null where id = p.id;
  perform bibs_private.attach(g.id, p.id, dh);
  return jsonb_build_object('status','ok','name',p.name);
end $$;

create function public.set_pin(p_slug text, p_device text, p_pin text) returns void
language plpgsql security definer set search_path = public, extensions, pg_temp as $$
declare g public.groups; m public.players;
begin
  g := bibs_private.grp(p_slug); m := bibs_private.me(g.id, bibs_private.dev(p_device));
  if m.id is null then raise exception 'Pick your name first.'; end if;
  if coalesce(p_pin,'') !~ '^\d{4}$' then raise exception 'A PIN is 4 numbers.'; end if;
  update players set pin_hash = extensions.crypt(p_pin, extensions.gen_salt('bf')), pin_fails = 0, pin_locked_until = null where id = m.id;
end $$;

create or replace function public.release_name(p_slug text, p_device text) returns void
language plpgsql security definer set search_path = public, extensions, pg_temp as $$
declare g public.groups := bibs_private.grp(p_slug);
begin
  delete from player_devices d using players p
    where d.player_id = p.id and p.group_id = g.id and d.device_hash = bibs_private.dev(p_device);
end $$;

create or replace function public.claim_paid(p_slug text, p_device text) returns void
language plpgsql security definer set search_path = public, extensions, pg_temp as $$
declare g public.groups; m public.players;
begin
  g := bibs_private.grp(p_slug); m := bibs_private.me(g.id, bibs_private.dev(p_device));
  if m.id is null then raise exception 'Pick your name first.'; end if;
  update signups set claimed = true, declined = false where not paid and id in (
    select a.id from bibs_private.active(g.current_week) a where a.pos <= bibs_private.cap(g) and (a.player_id = m.id or a.host_id = m.id));
  if bibs_private.balance(m.id) > 0 then update players set old_claimed = true, old_declined = false where id = m.id; end if;
end $$;

-- ---------- organiser functions ----------
create or replace function public.org_paid(p_slug text, p_name text, p_paid boolean) returns void
language plpgsql security definer set search_path = public, extensions, pg_temp as $$
declare g public.groups := bibs_private.grp(p_slug);
begin
  perform bibs_private.need_org(g.id);
  update signups set paid = p_paid, claimed = case when p_paid then false else claimed end, declined = case when p_paid then false else declined end
    where week_id = g.current_week and name_key = lower(p_name) and left_at is null;
end $$;

create or replace function public.org_settle(p_slug text, p_name text) returns void
language plpgsql security definer set search_path = public, extensions, pg_temp as $$
declare g public.groups; p public.players; b numeric;
begin
  g := bibs_private.grp(p_slug); perform bibs_private.need_org(g.id);
  select * into p from players where group_id = g.id and name_key = lower(p_name);
  if not found then raise exception 'No player by that name.'; end if;
  b := bibs_private.balance(p.id);
  if b > 0 then insert into ledger(group_id, player_id, amount, note) values (g.id, p.id, -b, 'Paid'); end if;
  update players set old_claimed = false, old_declined = false where id = p.id;
end $$;

-- "Says paid" but the money hasn't arrived: clear the claim and tell the player.
create function public.org_not_received(p_slug text, p_name text) returns void
language plpgsql security definer set search_path = public, extensions, pg_temp as $$
declare g public.groups := bibs_private.grp(p_slug);
begin
  perform bibs_private.need_org(g.id);
  update signups set claimed = false, declined = true
    where week_id = g.current_week and name_key = lower(p_name) and left_at is null and claimed and not paid;
  update players set old_claimed = false, old_declined = true
    where group_id = g.id and name_key = lower(p_name) and old_claimed;
end $$;

create or replace function public.org_block(p_slug text, p_name text) returns void
language plpgsql security definer set search_path = public, extensions, pg_temp as $$
declare g public.groups; p public.players;
begin
  g := bibs_private.grp(p_slug); perform bibs_private.need_org(g.id);
  select * into p from players where group_id = g.id and name_key = lower(p_name) for update;
  if not found then raise exception 'No player by that name.'; end if;
  insert into device_blocks(group_id, device_hash, player_id)
    select g.id, device_hash, p.id from player_devices where player_id = p.id
    on conflict (group_id, device_hash) do update set player_id = excluded.player_id;
  delete from player_devices where player_id = p.id;
  update players set blocked = true where id = p.id;
  update signups set left_at = now(), left_by_org = true
    where week_id = g.current_week and left_at is null and (player_id = p.id or host_id = p.id);
end $$;

create or replace function public.org_unblock(p_slug text, p_name text) returns void
language plpgsql security definer set search_path = public, extensions, pg_temp as $$
declare g public.groups; p public.players;
begin
  g := bibs_private.grp(p_slug); perform bibs_private.need_org(g.id);
  select * into p from players where group_id = g.id and name_key = lower(p_name) for update;
  if not found then raise exception 'No player by that name.'; end if;
  delete from device_blocks where group_id = g.id and player_id = p.id;
  update players set blocked = false where id = p.id;
end $$;

-- Free up: for a lost phone or a forgotten PIN. Signs the name out everywhere and clears its PIN.
create or replace function public.org_free_name(p_slug text, p_name text) returns void
language plpgsql security definer set search_path = public, extensions, pg_temp as $$
declare g public.groups := bibs_private.grp(p_slug); pid uuid;
begin
  perform bibs_private.need_org(g.id);
  select id into pid from players where group_id = g.id and name_key = lower(p_name);
  delete from player_devices where player_id = pid;
  update players set pin_hash = null, pin_fails = 0, pin_locked_until = null where id = pid;
end $$;

-- ---------- permissions ----------
revoke all on function bibs_private.attach(uuid,uuid,text) from public, anon, authenticated;
revoke all on function public.claim_with_pin(text,text,text,text), public.set_pin(text,text,text), public.org_not_received(text,text) from public;
grant execute on function public.org_not_received(text,text) to authenticated;
grant execute on function public.claim_with_pin(text,text,text,text), public.set_pin(text,text,text) to anon, authenticated;
