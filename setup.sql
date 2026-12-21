-- Bibs database setup. Paste all of this into Supabase > SQL Editor and press Run.
-- Safe to run once on a new project. The last result shows your one-time OWNER CODE.

create extension if not exists pgcrypto with schema extensions;
create schema if not exists bibs_private;

-- ---------- tables ----------
create table public.groups (
  id uuid primary key default gen_random_uuid(),
  slug text unique not null,
  name text not null,
  settings jsonb not null,
  open boolean not null default true,
  active boolean not null default true,
  invite_code text unique,
  current_week uuid,
  created_at timestamptz not null default now()
);
create table public.owners (user_id uuid primary key references auth.users(id) on delete cascade);
create table public.organisers (
  user_id uuid references auth.users(id) on delete cascade,
  group_id uuid references public.groups(id) on delete cascade,
  active boolean not null default true,
  created_at timestamptz not null default now(),
  primary key (user_id, group_id)
);
create table public.players (
  id uuid primary key default gen_random_uuid(),
  group_id uuid not null references public.groups(id) on delete cascade,
  name text not null,
  name_key text not null,
  device_hash text,
  blocked boolean not null default false,
  blocked_device text,
  old_claimed boolean not null default false,
  created_at timestamptz not null default now(),
  unique (group_id, name_key)
);
create table public.device_blocks (
  group_id uuid references public.groups(id) on delete cascade,
  device_hash text,
  primary key (group_id, device_hash)
);
create table public.weeks (
  id uuid primary key default gen_random_uuid(),
  group_id uuid not null references public.groups(id) on delete cascade,
  started_at timestamptz not null default now()
);
create table public.signups (
  id bigserial primary key,
  week_id uuid not null references public.weeks(id) on delete cascade,
  player_id uuid references public.players(id) on delete cascade,
  guest_name text,
  host_id uuid references public.players(id) on delete set null,
  name_key text not null,
  joined_at timestamptz not null default now(),
  left_at timestamptz,
  left_by_org boolean not null default false,
  team text check (team in ('b','n')),
  paid boolean not null default false,
  claimed boolean not null default false
);
create unique index signups_one_active on public.signups (week_id, name_key) where left_at is null;
create table public.ledger (
  id bigserial primary key,
  group_id uuid not null references public.groups(id) on delete cascade,
  player_id uuid not null references public.players(id) on delete cascade,
  amount numeric(8,2) not null,
  note text,
  created_at timestamptz not null default now()
);
create table bibs_private.config (k text primary key, v text not null);

-- Nobody touches tables directly: everything goes through the functions below.
alter table public.groups enable row level security;
alter table public.owners enable row level security;
alter table public.organisers enable row level security;
alter table public.players enable row level security;
alter table public.device_blocks enable row level security;
alter table public.weeks enable row level security;
alter table public.signups enable row level security;
alter table public.ledger enable row level security;
alter table bibs_private.config enable row level security;
revoke all on all tables in schema public from anon, authenticated, public;
revoke all on all sequences in schema public from anon, authenticated, public;
revoke all on schema bibs_private from anon, authenticated, public;

-- ---------- private helpers ----------
create function bibs_private.dev(p text) returns text language plpgsql immutable as $$
begin
  if p is null or length(p) < 20 or length(p) > 100 then raise exception 'Refresh the page and try again.'; end if;
  return encode(extensions.digest(p, 'sha256'), 'hex');
end $$;

create function bibs_private.grp(p_slug text) returns public.groups language plpgsql stable as $$
declare g public.groups;
begin
  select * into g from public.groups where slug = p_slug;
  if not found then raise exception 'This game link doesn''t exist.'; end if;
  if not g.active then raise exception 'This game isn''t running at the moment.'; end if;
  return g;
end $$;

create function bibs_private.is_org(gid uuid) returns boolean language sql stable as $$
  select exists(select 1 from public.organisers where user_id = auth.uid() and group_id = gid and active)
$$;
create function bibs_private.is_owner() returns boolean language sql stable as $$
  select exists(select 1 from public.owners where user_id = auth.uid())
$$;
create function bibs_private.need_org(gid uuid) returns void language plpgsql stable as $$
begin if not bibs_private.is_org(gid) then raise exception 'You''re not signed in as this game''s organiser.'; end if; end $$;
create function bibs_private.need_owner() returns void language plpgsql stable as $$
begin if not bibs_private.is_owner() then raise exception 'Only the Bibs owner can do that.'; end if; end $$;

create function bibs_private.clean(p text) returns text language sql immutable as $$
  select left(regexp_replace(btrim(coalesce(p,'')), '\s+', ' ', 'g'), 24)
$$;
create function bibs_private.check_name(p text) returns text language plpgsql immutable as $$
declare n text := bibs_private.clean(p);
begin
  if n = '' then raise exception 'Type a name first.'; end if;
  if lower(n) in ('__proto__','constructor','prototype','__new','tostring','valueof','hasownproperty')
     or n !~ '^[[:alnum:]][[:alnum:] .''’-]*$' then
    raise exception 'Use letters and numbers for the name.';
  end if;
  return upper(left(n,1)) || substr(n,2);
end $$;

create function bibs_private.cap(g public.groups) returns int language sql immutable as $$
  select coalesce((g.settings->>'side')::int, 9) * 2
$$;

-- active signups in order, with display names and hosts
create function bibs_private.active(wk uuid) returns table(id bigint, nm text, nkey text, player_id uuid, host_id uuid, host text, team text, paid boolean, claimed boolean, pos int)
language sql stable as $$
  select s.id, coalesce(p.name, s.guest_name), s.name_key, s.player_id, s.host_id, h.name, s.team, s.paid, s.claimed,
         (row_number() over (order by s.id))::int
  from public.signups s
  left join public.players p on p.id = s.player_id
  left join public.players h on h.id = s.host_id
  where s.week_id = wk and s.left_at is null
  order by s.id
$$;

create function bibs_private.me(gid uuid, dh text) returns public.players language sql stable as $$
  select * from public.players where group_id = gid and device_hash = dh and not blocked limit 1
$$;

create function bibs_private.balance(pid uuid) returns numeric language sql stable as $$
  select coalesce(sum(amount),0) from public.ledger where player_id = pid
$$;

create function bibs_private.code(n int) returns text language sql volatile as $$
  select upper(substr(encode(extensions.gen_random_bytes(16),'hex'),1,n))
$$;

-- ---------- player functions (anyone with the link) ----------
create function public.get_state(p_slug text, p_device text) returns jsonb
language plpgsql security definer set search_path = public, extensions, pg_temp as $$
declare g public.groups; dh text; m public.players; cap int; r jsonb; org boolean;
begin
  g := bibs_private.grp(p_slug); dh := bibs_private.dev(p_device); cap := bibs_private.cap(g);
  m := bibs_private.me(g.id, dh); org := bibs_private.is_org(g.id);
  select jsonb_build_object(
    'name', g.name, 'open', g.open, 's', g.settings, 'now', now(), 'isOrg', org,
    'me', m.name,
    'phoneBlocked', exists(select 1 from device_blocks b where b.group_id = g.id and b.device_hash = dh),
    'squad', coalesce((select jsonb_agg(name order by created_at) from players where group_id = g.id and not blocked), '[]'),
    'ins', coalesce((select jsonb_agg(nm order by id) from bibs_private.active(g.current_week)), '[]'),
    'guests', coalesce((select jsonb_object_agg(nm, host) from bibs_private.active(g.current_week) where player_id is null), '{}'),
    'teams', coalesce((select jsonb_object_agg(nm, team) from bibs_private.active(g.current_week) where team is not null and pos <= cap), '{}'),
    'paid', coalesce((select jsonb_object_agg(nm, true) from bibs_private.active(g.current_week) where paid), '{}'),
    'claimed', coalesce((select jsonb_object_agg(nm, true) from bibs_private.active(g.current_week) where claimed and not paid), '{}'),
    'myBal', case when m.id is null then 0 else bibs_private.balance(m.id) end,
    'myOldClaimed', coalesce(m.old_claimed, false),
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
      'onPhone', coalesce((select jsonb_object_agg(name, true) from players where group_id = g.id and device_hash is not null), '{}'));
  end if;
  return r;
end $$;

create function public.claim_name(p_slug text, p_device text, p_name text, p_existing boolean default false) returns jsonb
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
    if p.device_hash is not null and p.device_hash <> dh then
      return jsonb_build_object('status','taken','name',p.name);
    end if;
    update players set device_hash = null where group_id = g.id and device_hash = dh and id <> p.id;
    update players set device_hash = dh where id = p.id;
    return jsonb_build_object('status','ok','name',p.name);
  end if;
  if p_existing then raise exception 'That name isn''t on the list.'; end if;
  if exists(select 1 from signups where week_id = g.current_week and name_key = k and left_at is null) then
    return jsonb_build_object('status','exists','name',n);
  end if;
  if (select count(*) from players where group_id = g.id) >= 300 then raise exception 'The squad list is full. Ask the organiser.'; end if;
  update players set device_hash = null where group_id = g.id and device_hash = dh;
  insert into players(group_id, name, name_key, device_hash) values (g.id, n, k, dh);
  return jsonb_build_object('status','ok','name',n);
end $$;

create function public.release_name(p_slug text, p_device text) returns void
language plpgsql security definer set search_path = public, extensions, pg_temp as $$
declare g public.groups := bibs_private.grp(p_slug);
begin update players set device_hash = null where group_id = g.id and device_hash = bibs_private.dev(p_device); end $$;

create function public.join_game(p_slug text, p_device text) returns jsonb
language plpgsql security definer set search_path = public, extensions, pg_temp as $$
declare g public.groups; m public.players; pos int;
begin
  g := bibs_private.grp(p_slug); m := bibs_private.me(g.id, bibs_private.dev(p_device));
  perform 1 from groups where id = g.id for update;
  if m.id is null then raise exception 'Pick your name first.'; end if;
  if not g.open then raise exception 'Sign-up is closed this week.'; end if;
  begin
    insert into signups(week_id, player_id, name_key) values (g.current_week, m.id, m.name_key);
  exception when unique_violation then raise exception 'You''re already down.'; end;
  select a.pos into pos from bibs_private.active(g.current_week) a where a.player_id = m.id;
  return jsonb_build_object('playing', pos <= bibs_private.cap(g));
end $$;

create function public.bring_mate(p_slug text, p_device text, p_name text) returns jsonb
language plpgsql security definer set search_path = public, extensions, pg_temp as $$
declare g public.groups; m public.players; n text; k text; pos int;
begin
  g := bibs_private.grp(p_slug); m := bibs_private.me(g.id, bibs_private.dev(p_device));
  perform 1 from groups where id = g.id for update;
  if m.id is null then raise exception 'Pick your name first.'; end if;
  if not g.open then raise exception 'Sign-up is closed this week.'; end if;
  n := bibs_private.check_name(p_name); k := lower(n);
  if exists(select 1 from players where group_id = g.id and name_key = k and blocked) then raise exception 'The organiser has blocked that name.'; end if;
  if exists(select 1 from players where group_id = g.id and name_key = k)
     or exists(select 1 from signups where week_id = g.current_week and name_key = k and left_at is null) then
    return jsonb_build_object('status','exists','name',n);
  end if;
  if (select count(*) from signups where week_id = g.current_week and host_id = m.id and left_at is null) >= 5 then
    raise exception 'That''s plenty of mates for one week.'; end if;
  insert into signups(week_id, guest_name, host_id, name_key) values (g.current_week, n, m.id, k);
  select a.pos into pos from bibs_private.active(g.current_week) a where a.nkey = k;
  return jsonb_build_object('status','ok','name',n,'playing', pos <= bibs_private.cap(g));
end $$;

create function public.drop_out(p_slug text, p_device text, p_name text) returns jsonb
language plpgsql security definer set search_path = public, extensions, pg_temp as $$
declare g public.groups; m public.players; s public.signups; was int; up text; cap int;
begin
  g := bibs_private.grp(p_slug); m := bibs_private.me(g.id, bibs_private.dev(p_device)); cap := bibs_private.cap(g);
  perform 1 from groups where id = g.id for update;
  if m.id is null then raise exception 'Pick your name first.'; end if;
  select * into s from signups where week_id = g.current_week and name_key = lower(p_name) and left_at is null
    and (player_id = m.id or host_id = m.id) for update;
  if not found then raise exception 'You''re not down.'; end if;
  select a.pos into was from bibs_private.active(g.current_week) a where a.id = s.id;
  select a.nm into up from bibs_private.active(g.current_week) a where a.pos = cap + 1;
  update signups set left_at = now() where id = s.id;
  return jsonb_build_object('up', case when was <= cap then up end);
end $$;

create function public.undo_drop(p_slug text, p_device text, p_name text) returns jsonb
language plpgsql security definer set search_path = public, extensions, pg_temp as $$
declare g public.groups; m public.players; s public.signups; pos int;
begin
  g := bibs_private.grp(p_slug); m := bibs_private.me(g.id, bibs_private.dev(p_device));
  perform 1 from groups where id = g.id for update;
  if m.id is null then raise exception 'Pick your name first.'; end if;
  select * into s from signups where week_id = g.current_week and name_key = lower(p_name)
    and (player_id = m.id or host_id = m.id) and left_at is not null order by left_at desc limit 1 for update;
  if not found or s.left_by_org or s.left_at < now() - interval '30 seconds' then
    raise exception 'Too late to undo. Tap I''m in to rejoin.'; end if;
  if exists(select 1 from players where id = coalesce(s.player_id, s.host_id) and blocked) then raise exception 'Can''t undo that now.'; end if;
  begin
    update signups set left_at = null where id = s.id;
  exception when unique_violation then raise exception 'You''re already back in.'; end;
  select a.pos into pos from bibs_private.active(g.current_week) a where a.id = s.id;
  return jsonb_build_object('pos', pos);
end $$;

create function public.claim_paid(p_slug text, p_device text) returns void
language plpgsql security definer set search_path = public, extensions, pg_temp as $$
declare g public.groups; m public.players;
begin
  g := bibs_private.grp(p_slug); m := bibs_private.me(g.id, bibs_private.dev(p_device));
  if m.id is null then raise exception 'Pick your name first.'; end if;
  update signups set claimed = true where week_id = g.current_week and left_at is null and not paid and (player_id = m.id or host_id = m.id);
  if bibs_private.balance(m.id) > 0 then update players set old_claimed = true where id = m.id; end if;
end $$;

-- ---------- organiser functions ----------
create function public.org_settings(p_slug text, p_settings jsonb) returns void
language plpgsql security definer set search_path = public, extensions, pg_temp as $$
declare g public.groups; s jsonb; v jsonb := p_settings; cols text[] := array['#d4ff1f','#ff7a1a','#e0362c','#2463eb','#7cc6ff','#1f9d55','#ffffff','#121412'];
  t text; d text;
begin
  g := bibs_private.grp(p_slug); perform bibs_private.need_org(g.id); s := g.settings;
  if v ? 'side' then s := jsonb_set(s,'{side}', to_jsonb(greatest(3, least(11, round((v->>'side')::numeric)::int)))); end if;
  if v ? 'sub' then s := jsonb_set(s,'{sub}', to_jsonb(greatest(0, least(500, round((v->>'sub')::numeric, 2))))); end if;
  foreach t in array array['time','venue','bankName'] loop
    if v ? t then s := jsonb_set(s, array[t], to_jsonb(left(btrim(v->>t), 40))); end if;
  end loop;
  if v ? 'monzo' then s := jsonb_set(s,'{monzo}', to_jsonb(left(regexp_replace(split_part(regexp_replace(btrim(coalesce(v->>'monzo','')), '^(https?://)?(www\.)?monzo\.me/', '', 'i'), '/', 1), '[^A-Za-z0-9._-]', '', 'g'), 40))); end if;
  if v ? 'sort' then d := regexp_replace(coalesce(v->>'sort',''), '\D', '', 'g');
    s := jsonb_set(s,'{sort}', to_jsonb(case when length(d) = 6 then substr(d,1,2)||'-'||substr(d,3,2)||'-'||substr(d,5,2) else '' end)); end if;
  if v ? 'acct' then d := regexp_replace(coalesce(v->>'acct',''), '\D', '', 'g');
    s := jsonb_set(s,'{acct}', to_jsonb(case when length(d) = 8 then d else '' end)); end if;
  foreach t in array array['b','n'] loop
    if v->'t'->t ? 'name' then s := jsonb_set(s, array['t',t,'name'], to_jsonb(coalesce(nullif(left(btrim(v->'t'->t->>'name'),16),''), case t when 'b' then 'Bibs' else 'Non-bibs' end))); end if;
    if v->'t'->t ? 'col' and (v->'t'->t->>'col') = any(cols) then s := jsonb_set(s, array['t',t,'col'], v->'t'->t->'col'); end if;
  end loop;
  update groups set settings = s where id = g.id;
  -- people pushed onto the bench lose their team and payment tick
  update signups set team = null, paid = false where id in (
    select a.id from bibs_private.active(g.current_week) a where a.pos > bibs_private.cap((select x from groups x where x.id = g.id)));
end $$;

create function public.org_set_open(p_slug text, p_open boolean) returns void
language plpgsql security definer set search_path = public, extensions, pg_temp as $$
declare g public.groups := bibs_private.grp(p_slug);
begin perform bibs_private.need_org(g.id); update groups set open = p_open where id = g.id; end $$;

create function public.org_new_week(p_slug text) returns void
language plpgsql security definer set search_path = public, extensions, pg_temp as $$
declare g public.groups; wk uuid;
begin
  g := bibs_private.grp(p_slug); perform bibs_private.need_org(g.id);
  perform 1 from groups where id = g.id for update;
  insert into ledger(group_id, player_id, amount, note)
    select g.id, coalesce(a.player_id, a.host_id), (g.settings->>'sub')::numeric,
           'Unpaid sub' || case when a.player_id is null then ' for ' || a.nm else '' end
    from bibs_private.active(g.current_week) a
    where a.pos <= bibs_private.cap(g) and not a.paid and coalesce(a.player_id, a.host_id) is not null;
  insert into weeks(group_id) values (g.id) returning id into wk;
  update groups set current_week = wk, open = true where id = g.id;
end $$;

create function public.org_remove(p_slug text, p_name text) returns jsonb
language plpgsql security definer set search_path = public, extensions, pg_temp as $$
declare g public.groups; s public.signups; was int; up text; cap int;
begin
  g := bibs_private.grp(p_slug); perform bibs_private.need_org(g.id); cap := bibs_private.cap(g);
  select * into s from signups where week_id = g.current_week and name_key = lower(p_name) and left_at is null for update;
  if not found then raise exception 'They''re not on the sheet.'; end if;
  select a.pos into was from bibs_private.active(g.current_week) a where a.id = s.id;
  select a.nm into up from bibs_private.active(g.current_week) a where a.pos = cap + 1;
  update signups set left_at = now(), left_by_org = true where id = s.id;
  return jsonb_build_object('up', case when was <= cap then up end);
end $$;

create function public.org_block(p_slug text, p_name text) returns void
language plpgsql security definer set search_path = public, extensions, pg_temp as $$
declare g public.groups; p public.players;
begin
  g := bibs_private.grp(p_slug); perform bibs_private.need_org(g.id);
  select * into p from players where group_id = g.id and name_key = lower(p_name) for update;
  if not found then raise exception 'No player by that name.'; end if;
  if p.device_hash is not null then
    insert into device_blocks values (g.id, p.device_hash) on conflict do nothing;
  end if;
  update players set blocked = true, blocked_device = p.device_hash, device_hash = null where id = p.id;
  update signups set left_at = now(), left_by_org = true
    where week_id = g.current_week and left_at is null and (player_id = p.id or host_id = p.id);
end $$;

create function public.org_unblock(p_slug text, p_name text) returns void
language plpgsql security definer set search_path = public, extensions, pg_temp as $$
declare g public.groups; p public.players;
begin
  g := bibs_private.grp(p_slug); perform bibs_private.need_org(g.id);
  select * into p from players where group_id = g.id and name_key = lower(p_name) for update;
  if not found then raise exception 'No player by that name.'; end if;
  if p.blocked_device is not null then delete from device_blocks where group_id = g.id and device_hash = p.blocked_device; end if;
  update players set blocked = false, blocked_device = null where id = p.id;
end $$;

create function public.org_free_name(p_slug text, p_name text) returns void
language plpgsql security definer set search_path = public, extensions, pg_temp as $$
declare g public.groups := bibs_private.grp(p_slug);
begin perform bibs_private.need_org(g.id); update players set device_hash = null where group_id = g.id and name_key = lower(p_name); end $$;

create function public.org_team(p_slug text, p_name text, p_team text) returns void
language plpgsql security definer set search_path = public, extensions, pg_temp as $$
declare g public.groups := bibs_private.grp(p_slug);
begin
  perform bibs_private.need_org(g.id);
  if p_team is not null and p_team not in ('b','n') then raise exception 'Unknown team.'; end if;
  update signups set team = p_team where id = (select a.id from bibs_private.active(g.current_week) a
    where a.nkey = lower(p_name) and a.pos <= bibs_private.cap(g));
end $$;

create function public.org_paid(p_slug text, p_name text, p_paid boolean) returns void
language plpgsql security definer set search_path = public, extensions, pg_temp as $$
declare g public.groups := bibs_private.grp(p_slug);
begin
  perform bibs_private.need_org(g.id);
  update signups set paid = p_paid, claimed = case when p_paid then false else claimed end
    where week_id = g.current_week and name_key = lower(p_name) and left_at is null;
end $$;

create function public.org_settle(p_slug text, p_name text) returns void
language plpgsql security definer set search_path = public, extensions, pg_temp as $$
declare g public.groups; p public.players; b numeric;
begin
  g := bibs_private.grp(p_slug); perform bibs_private.need_org(g.id);
  select * into p from players where group_id = g.id and name_key = lower(p_name);
  if not found then raise exception 'No player by that name.'; end if;
  b := bibs_private.balance(p.id);
  if b > 0 then insert into ledger(group_id, player_id, amount, note) values (g.id, p.id, -b, 'Paid'); end if;
  update players set old_claimed = false where id = p.id;
end $$;

create function public.org_export(p_slug text) returns jsonb
language plpgsql security definer set search_path = public, extensions, pg_temp as $$
declare g public.groups := bibs_private.grp(p_slug);
begin
  perform bibs_private.need_org(g.id);
  return jsonb_build_object('exported_at', now(), 'group', g.name, 'settings', g.settings,
    'players', (select jsonb_agg(jsonb_build_object('name', name, 'blocked', blocked, 'balance', bibs_private.balance(id))) from players where group_id = g.id),
    'ledger', (select jsonb_agg(jsonb_build_object('when', l.created_at, 'name', p.name, 'amount', l.amount, 'note', l.note) order by l.id)
               from ledger l join players p on p.id = l.player_id where l.group_id = g.id),
    'signups', (select jsonb_agg(jsonb_build_object('week', w.started_at, 'name', coalesce(p.name, s.guest_name), 'joined', s.joined_at, 'left', s.left_at, 'paid', s.paid) order by s.id)
               from signups s join weeks w on w.id = s.week_id left join players p on p.id = s.player_id where w.group_id = g.id));
end $$;

create function public.org_redeem(p_code text) returns jsonb
language plpgsql security definer set search_path = public, extensions, pg_temp as $$
declare g public.groups;
begin
  if auth.uid() is null then raise exception 'Sign in first.'; end if;
  select * into g from groups where invite_code = upper(btrim(p_code)) and active for update;
  if not found then raise exception 'That code isn''t valid. Ask the Bibs owner for a new one.'; end if;
  insert into organisers(user_id, group_id) values (auth.uid(), g.id)
    on conflict (user_id, group_id) do update set active = organisers.active;
  update groups set invite_code = bibs_private.code(8) where id = g.id;
  return jsonb_build_object('slug', g.slug, 'name', g.name);
end $$;

create function public.my_groups() returns jsonb
language sql security definer set search_path = public, extensions, pg_temp as $$
  select jsonb_build_object('owner', bibs_private.is_owner(),
    'groups', coalesce((select jsonb_agg(jsonb_build_object('slug', g.slug, 'name', g.name, 'active', g.active and o.active) order by g.name)
      from organisers o join groups g on g.id = o.group_id where o.user_id = auth.uid()), '[]'))
$$;

-- ---------- owner functions ----------
create function public.owner_claim(p_code text) returns void
language plpgsql security definer set search_path = public, extensions, pg_temp as $$
begin
  if auth.uid() is null then raise exception 'Sign in first.'; end if;
  if exists(select 1 from owners) then raise exception 'Bibs already has an owner.'; end if;
  if not exists(select 1 from bibs_private.config where k = 'owner_code' and v = upper(btrim(p_code))) then
    raise exception 'That owner code isn''t right.'; end if;
  insert into owners values (auth.uid());
  delete from bibs_private.config where k = 'owner_code';
end $$;

create function public.owner_state() returns jsonb
language plpgsql security definer set search_path = public, extensions, pg_temp as $$
begin
  perform bibs_private.need_owner();
  return coalesce((select jsonb_agg(jsonb_build_object(
    'id', g.id, 'slug', g.slug, 'name', g.name, 'active', g.active, 'invite', g.invite_code,
    'players', (select count(*) from players where group_id = g.id),
    'organisers', coalesce((select jsonb_agg(jsonb_build_object('id', u.id, 'email', u.email, 'active', o.active) order by u.email)
                            from organisers o join auth.users u on u.id = o.user_id where o.group_id = g.id), '[]')
  ) order by g.created_at) from groups g), '[]');
end $$;

create function public.owner_create_group(p_name text) returns jsonb
language plpgsql security definer set search_path = public, extensions, pg_temp as $$
declare n text := left(btrim(coalesce(p_name,'')), 40); sl text; gid uuid; wk uuid;
begin
  perform bibs_private.need_owner();
  if n = '' then raise exception 'Give the game a name.'; end if;
  sl := trim(both '-' from left(regexp_replace(lower(n), '[^a-z0-9]+', '-', 'g'), 24)) || '-' || lower(bibs_private.code(4));
  insert into groups(slug, name, invite_code, settings) values (sl, n, bibs_private.code(8),
    '{"side":9,"sub":9,"time":"Friday 8pm","venue":"","monzo":"","bankName":"","sort":"","acct":"","t":{"b":{"name":"Bibs","col":"#d4ff1f"},"n":{"name":"Non-bibs","col":"#121412"}}}')
    returning id into gid;
  insert into weeks(group_id) values (gid) returning id into wk;
  update groups set current_week = wk where id = gid;
  return jsonb_build_object('slug', sl);
end $$;

create function public.owner_group_active(p_group uuid, p_active boolean) returns void
language plpgsql security definer set search_path = public, extensions, pg_temp as $$
begin perform bibs_private.need_owner(); update groups set active = p_active where id = p_group; end $$;

create function public.owner_organiser_active(p_group uuid, p_user uuid, p_active boolean) returns void
language plpgsql security definer set search_path = public, extensions, pg_temp as $$
begin perform bibs_private.need_owner(); update organisers set active = p_active where group_id = p_group and user_id = p_user; end $$;

create function public.owner_new_invite(p_group uuid) returns text
language plpgsql security definer set search_path = public, extensions, pg_temp as $$
declare c text := bibs_private.code(8);
begin perform bibs_private.need_owner(); update groups set invite_code = c where id = p_group; return c; end $$;

-- ---------- who may call what ----------
revoke all on all functions in schema public from public, anon, authenticated;
revoke all on all functions in schema bibs_private from public, anon, authenticated;
grant usage on schema public to anon, authenticated;
grant execute on function public.get_state(text,text), public.claim_name(text,text,text,boolean), public.release_name(text,text),
  public.join_game(text,text), public.bring_mate(text,text,text), public.drop_out(text,text,text), public.undo_drop(text,text,text),
  public.claim_paid(text,text) to anon, authenticated;
grant execute on function public.org_settings(text,jsonb), public.org_set_open(text,boolean), public.org_new_week(text),
  public.org_remove(text,text), public.org_block(text,text), public.org_unblock(text,text), public.org_free_name(text,text),
  public.org_team(text,text,text), public.org_paid(text,text,boolean), public.org_settle(text,text), public.org_export(text),
  public.org_redeem(text), public.my_groups(), public.owner_claim(text), public.owner_state(), public.owner_create_group(text),
  public.owner_group_active(uuid,boolean), public.owner_organiser_active(uuid,uuid,boolean), public.owner_new_invite(uuid) to authenticated;
alter default privileges in schema public revoke execute on functions from public, anon, authenticated;

-- ---------- update 001: PINs, several apps per name, 'not received' ----------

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

-- ---------- update 002: part payments ----------

create function public.org_settle_amount(p_slug text, p_name text, p_amount numeric) returns jsonb
language plpgsql security definer set search_path = public, extensions, pg_temp as $$
declare g public.groups; p public.players; b numeric; a numeric;
begin
  g := bibs_private.grp(p_slug); perform bibs_private.need_org(g.id);
  select * into p from players where group_id = g.id and name_key = lower(p_name) for update;
  if not found then raise exception 'No player by that name.'; end if;
  b := bibs_private.balance(p.id);
  if b <= 0 then raise exception '% doesn''t owe anything from earlier weeks.', p.name; end if;
  a := round(coalesce(p_amount, 0), 2);
  if a <= 0 then raise exception 'Enter an amount above £0.'; end if;
  if a > b then raise exception '% only owes £%.', p.name, b; end if;
  insert into ledger(group_id, player_id, amount, note) values (g.id, p.id, -a, case when a = b then 'Paid' else 'Part payment' end);
  update players set old_claimed = false, old_declined = false where id = p.id;
  return jsonb_build_object('left', b - a);
end $$;

revoke all on function public.org_settle_amount(text,text,numeric) from public;
grant execute on function public.org_settle_amount(text,text,numeric) to authenticated;

-- ---------- your one-time owner code ----------
insert into bibs_private.config values ('owner_code', bibs_private.code(10));
select v as "Your one-time OWNER CODE (copy it now)" from bibs_private.config where k = 'owner_code';
