-- 0021: pay to play.
-- * Brand pages are public only once a brand has paid or holds a tournament entry (`is_public`).
--   Unpaid signups sit on a waitlist and stay private (owner and admin can still read them).
-- * No free qualifying votes for seats any more: when the bracket is seeded, paid brands come
--   first, then badge, then the waitlist in signup order fills any seats left.
-- * Entries are written by the server only (paid / badge / admin), not by owners directly.
-- Safe to run more than once.

-- ---------------------------------------------------------------------------
-- Visibility
-- ---------------------------------------------------------------------------

alter table products add column if not exists is_public boolean not null default false;

-- Everything that exists today is already public: keep live links and indexed pages working.
update products set is_public = true where not is_public and created_at < now();

drop policy if exists "public read" on products;
create policy "public read" on products for select
  using (is_public or owner_id = auth.uid() or is_admin());

-- Paying makes the brand page public right away.
create or replace function products_public_on_pass() returns trigger
language plpgsql as $$
begin
  if new.pass_paid and not coalesce(old.pass_paid, false) then
    new.is_public := true;
  end if;
  return new;
end $$;

drop trigger if exists products_public_on_pass on products;
create trigger products_public_on_pass
  before insert or update of pass_paid on products
  for each row execute function products_public_on_pass();

-- Any brand that is entered into a tournament (paid, badge, admin, or pulled from the waitlist) goes public.
create or replace function entries_make_product_public() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  update products set is_public = true where id = new.product_id and not is_public;
  return new;
end $$;

drop trigger if exists entries_make_product_public on entries;
create trigger entries_make_product_public
  after insert on entries
  for each row execute function entries_make_product_public();

-- Owners no longer insert entries themselves: the server enters paid / badge brands.
drop policy if exists "owner insert free entry" on entries;
drop policy if exists "admin insert" on entries;
create policy "admin insert" on entries for insert to authenticated
  with check (is_admin());

-- ---------------------------------------------------------------------------
-- Seeding: pass (who paid first), badge (earliest entry), then waitlist by signup.
-- Before giving up on a short field, the waitlist tops it up.
-- ---------------------------------------------------------------------------

create or replace function seed_bracket(p_tournament_id uuid) returns boolean
language plpgsql security definer set search_path = public as $$
declare
  t tournaments;
  n_total int;
  size int;
  seats uuid[];
  ranked uuid[];
  pid uuid;
  i int;
  j int := 1;
begin
  select * into t from tournaments where id = p_tournament_id;
  if t.status <> 'qualifying' then
    return false;
  end if;

  size := t.bracket_size;
  select count(*) into n_total from entries
  where tournament_id = p_tournament_id and disqualified_at is null;

  -- Seats paid brands left open go to the waitlist: signed-up brands with no entry, oldest first.
  if n_total < size then
    insert into entries (tournament_id, product_id, entry_path)
    select p_tournament_id, p.id, 'free'
    from products p
    where not exists (
      select 1 from entries e where e.tournament_id = p_tournament_id and e.product_id = p.id
    )
    order by p.created_at
    limit size - n_total
    on conflict (tournament_id, product_id) do nothing;

    select count(*) into n_total from entries
    where tournament_id = p_tournament_id and disqualified_at is null;
  end if;

  if n_total < size then
    return false;
  end if;

  -- Seats placed by the admin.
  seats := array_fill(null::uuid, array[size]);
  for pid, i in
    select product_id, seat from entries
    where tournament_id = p_tournament_id and disqualified_at is null and seat between 1 and size
  loop
    seats[i] := pid;
  end loop;

  -- Everyone else: pass (who paid first), badge (earliest entry), then waitlist (earliest signup).
  select array_agg(product_id order by grp, k2) into ranked from (
    select e.product_id,
      case e.entry_path when 'pass' then 0 when 'badge' then 1 else 2 end as grp,
      case e.entry_path
        when 'pass' then coalesce(p.pass_paid_at, e.created_at)
        when 'badge' then e.created_at
        else p.created_at
      end as k2
    from entries e
    join products p on p.id = e.product_id
    where e.tournament_id = p_tournament_id and e.disqualified_at is null
      and (e.seat is null or e.seat > size)
  ) r;

  -- Fill empty seats in seat order.
  for i in 1 .. size loop
    if seats[i] is null then
      seats[i] := ranked[j];
      j := j + 1;
    end if;
  end loop;

  update entries set qualified = (product_id = any(seats)),
                     eliminated_round = case when product_id = any(seats) then null else 0 end,
                     seat = case when product_id = any(seats) then array_position(seats, product_id) else null end
  where tournament_id = p_tournament_id;

  -- A Contender Pass is good for one tournament: used up once the brand gets a bracket spot.
  update products set pass_paid = false
  where id in (
    select product_id from entries
    where tournament_id = p_tournament_id and entry_path = 'pass' and qualified
  );

  for i in 1 .. size / 2 loop
    insert into matches (tournament_id, round, position, product_a, product_b, starts_at, ends_at)
    values (p_tournament_id, 1, i, seats[2*i - 1], seats[2*i], now(),
            now() + make_interval(mins => t.match_minutes))
    on conflict do nothing;
  end loop;

  update tournaments set status = 'bracket', qualifying_overtime = false where id = p_tournament_id;
  return true;
end $$;

notify pgrst, 'reload schema';
