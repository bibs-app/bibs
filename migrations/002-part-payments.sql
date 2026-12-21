-- Bibs update 002: record part payments against money owed from earlier weeks.
-- Paste into Supabase > SQL Editor and press Run, after update 001. Safe to run once.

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
