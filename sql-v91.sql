-- My Daily v91 - shared shopping lists.
-- Each shopping list (categories kind='shop') can be shared with an
-- invite code: anyone signed in who enters the code joins that ONE
-- list as an editor (can view / add / edit / tick / delete its
-- items). The list itself stays owned by its creator; members
-- cannot rename or delete the list, and never see the owner's
-- other lists, day lists or anything else.
-- Idempotent: safe to run more than once.

-- 1) One invite code per shared list (owner-managed).
create table if not exists public.list_shares (
  list_id uuid primary key references public.categories(id) on delete cascade,
  owner_id uuid not null default auth.uid() references auth.users(id) on delete cascade,
  code text not null unique,
  created_at timestamptz not null default now()
);
alter table public.list_shares enable row level security;

-- 2) Who belongs to a shared list. The owner gets an 'owner' row
--    when sharing starts; code joiners get 'editor' rows.
create table if not exists public.list_members (
  list_id uuid not null references public.categories(id) on delete cascade,
  user_id uuid not null references auth.users(id) on delete cascade,
  role text not null default 'editor' check (role in ('owner','editor')),
  display_name text,
  created_at timestamptz not null default now(),
  primary key (list_id, user_id)
);
alter table public.list_members enable row level security;
create index if not exists list_members_user_idx on public.list_members(user_id);

-- 3) Membership helpers (security definer so policies on
--    categories / list_items / list_members can consult membership
--    without RLS recursion).
create or replace function public.list_member(p_list uuid)
returns boolean language sql stable security definer set search_path = public as $$
  select exists (
    select 1 from public.list_members
    where list_id = p_list and user_id = auth.uid()
  ) or exists (
    select 1 from public.categories
    where id = p_list and user_id = auth.uid()
  )
$$;
create or replace function public.list_owner(p_list uuid)
returns boolean language sql stable security definer set search_path = public as $$
  select exists (
    select 1 from public.categories
    where id = p_list and user_id = auth.uid()
  )
$$;
grant execute on function public.list_member(uuid) to authenticated;
grant execute on function public.list_owner(uuid) to authenticated;

-- 4) Policies: the code is visible/manageable by the list owner
--    only; membership rows are visible to fellow members, removable
--    by the owner or by the member themselves (leave).
do $$ begin
  create policy "list_shares owner" on public.list_shares
    for all to authenticated
    using (owner_id = auth.uid() and public.list_owner(list_id))
    with check (owner_id = auth.uid() and public.list_owner(list_id));
exception when duplicate_object then null; end $$;
do $$ begin
  create policy "list_members read" on public.list_members
    for select to authenticated using (public.list_member(list_id));
exception when duplicate_object then null; end $$;
do $$ begin
  create policy "list_members owner insert" on public.list_members
    for insert to authenticated with check (public.list_owner(list_id));
exception when duplicate_object then null; end $$;
do $$ begin
  create policy "list_members owner update" on public.list_members
    for update to authenticated
    using (public.list_owner(list_id)) with check (public.list_owner(list_id));
exception when duplicate_object then null; end $$;
do $$ begin
  create policy "list_members leave or remove" on public.list_members
    for delete to authenticated
    using (user_id = auth.uid() or public.list_owner(list_id));
exception when duplicate_object then null; end $$;

-- 5) Members can READ the shared list row (name/icon/colour) and
--    fully work its items. These sit alongside the existing
--    own-rows policies (permissive policies OR together), so
--    unshared lists behave exactly as before.
do $$ begin
  create policy "categories shared list read" on public.categories
    for select to authenticated
    using (kind = 'shop' and public.list_member(id));
exception when duplicate_object then null; end $$;
do $$ begin
  create policy "list_items member read" on public.list_items
    for select to authenticated using (public.list_member(list_id));
exception when duplicate_object then null; end $$;
do $$ begin
  create policy "list_items member insert" on public.list_items
    for insert to authenticated
    with check (user_id = auth.uid() and public.list_member(list_id));
exception when duplicate_object then null; end $$;
do $$ begin
  create policy "list_items member update" on public.list_items
    for update to authenticated
    using (public.list_member(list_id))
    with check (public.list_member(list_id));
exception when duplicate_object then null; end $$;
do $$ begin
  create policy "list_items member delete" on public.list_items
    for delete to authenticated using (public.list_member(list_id));
exception when duplicate_object then null; end $$;

grant select, insert, update, delete on public.list_shares to authenticated;
grant select, insert, update, delete on public.list_members to authenticated;

-- 6) Join by code (same shape as join_by_invite_code): returns
--    {id, name} on success, {error:'not_found'|'own_code'} else.
--    Joining twice is a no-op success.
create or replace function public.join_shared_list(p_code text, p_name text)
returns json language plpgsql security definer set search_path = public as $$
declare sh public.list_shares; c public.categories;
begin
  select * into sh from public.list_shares where code = upper(trim(p_code));
  if not found then
    return json_build_object('error', 'not_found');
  end if;
  select * into c from public.categories where id = sh.list_id and kind = 'shop';
  if not found then
    return json_build_object('error', 'not_found');
  end if;
  if sh.owner_id = auth.uid() then
    return json_build_object('error', 'own_code');
  end if;
  insert into public.list_members(list_id, user_id, role, display_name)
  values (c.id, auth.uid(), 'editor', nullif(trim(coalesce(p_name,'')), ''))
  on conflict (list_id, user_id) do nothing;
  return json_build_object('id', c.id, 'name', c.name);
end $$;
grant execute on function public.join_shared_list(text, text) to authenticated;

-- =====================================================================
-- v91 part 2: shareable-surface audit result.
--   Shared calendar / community .... already existed (sql-v20/v56/v71)
--   Shopping list .................. part 1 above (per-list code)
--   Plan ........................... NEW: member views/edits the plan
--                                    and its task nodes. Plan FINANCE
--                                    rows are NOT shared (money stays
--                                    private to the owner).
--   To-do category ................. NEW: member views/edits tasks in
--                                    that one category only.
--   Pre-order (day) list ........... NEW: member views/edits items.
--   Habit .......................... NEW, READ-ONLY: member sees the
--                                    habit and its check-in history;
--                                    cannot check in or edit for you.
--   Diary .......................... NEVER shared: no policy is added
--                                    for diary_entries, on purpose.
-- One generic code/member pair of tables serves the four new kinds.
-- =====================================================================

create table if not exists public.share_codes (
  kind text not null check (kind in ('plan','todocat','daylist','habit')),
  target_id uuid not null,
  owner_id uuid not null default auth.uid() references auth.users(id) on delete cascade,
  code text not null unique,
  created_at timestamptz not null default now(),
  primary key (kind, target_id)
);
alter table public.share_codes enable row level security;

create table if not exists public.share_members (
  kind text not null check (kind in ('plan','todocat','daylist','habit')),
  target_id uuid not null,
  user_id uuid not null references auth.users(id) on delete cascade,
  role text not null default 'editor' check (role in ('owner','editor','viewer')),
  display_name text,
  created_at timestamptz not null default now(),
  primary key (kind, target_id, user_id)
);
alter table public.share_members enable row level security;
create index if not exists share_members_user_idx on public.share_members(user_id);

create or replace function public.share_owner(p_kind text, p_target uuid)
returns boolean language plpgsql stable security definer set search_path = public as $$
begin
  if p_kind = 'plan' then
    return exists (select 1 from public.plans where id = p_target and user_id = auth.uid());
  elsif p_kind = 'todocat' then
    return exists (select 1 from public.categories where id = p_target and user_id = auth.uid());
  elsif p_kind = 'daylist' then
    return exists (select 1 from public.day_lists where id = p_target and user_id = auth.uid());
  elsif p_kind = 'habit' then
    return exists (select 1 from public.habits where id = p_target and user_id = auth.uid());
  end if;
  return false;
end $$;
create or replace function public.share_member(p_kind text, p_target uuid)
returns boolean language sql stable security definer set search_path = public as $$
  select p_target is not null and (
    exists (select 1 from public.share_members
            where kind = p_kind and target_id = p_target and user_id = auth.uid())
    or public.share_owner(p_kind, p_target)
  )
$$;
grant execute on function public.share_owner(text, uuid) to authenticated;
grant execute on function public.share_member(text, uuid) to authenticated;

do $$ begin
  create policy "share_codes owner" on public.share_codes
    for all to authenticated
    using (owner_id = auth.uid() and public.share_owner(kind, target_id))
    with check (owner_id = auth.uid() and public.share_owner(kind, target_id));
exception when duplicate_object then null; end $$;
do $$ begin
  create policy "share_members read" on public.share_members
    for select to authenticated using (public.share_member(kind, target_id));
exception when duplicate_object then null; end $$;
do $$ begin
  create policy "share_members owner insert" on public.share_members
    for insert to authenticated with check (public.share_owner(kind, target_id));
exception when duplicate_object then null; end $$;
do $$ begin
  create policy "share_members owner update" on public.share_members
    for update to authenticated
    using (public.share_owner(kind, target_id))
    with check (public.share_owner(kind, target_id));
exception when duplicate_object then null; end $$;
do $$ begin
  create policy "share_members leave or remove" on public.share_members
    for delete to authenticated
    using (user_id = auth.uid() or public.share_owner(kind, target_id));
exception when duplicate_object then null; end $$;
grant select, insert, update, delete on public.share_codes to authenticated;
grant select, insert, update, delete on public.share_members to authenticated;

-- Plan: read + edit the plan row and its task nodes (not finance).
do $$ begin
  create policy "plans member read" on public.plans
    for select to authenticated using (public.share_member('plan', id));
exception when duplicate_object then null; end $$;
do $$ begin
  create policy "plans member update" on public.plans
    for update to authenticated
    using (public.share_member('plan', id))
    with check (public.share_member('plan', id));
exception when duplicate_object then null; end $$;
-- Tasks: shared through their plan OR their to-do category.
do $$ begin
  create policy "tasks member read" on public.tasks
    for select to authenticated
    using (public.share_member('plan', plan_id)
           or public.share_member('todocat', category_id));
exception when duplicate_object then null; end $$;
do $$ begin
  create policy "tasks member insert" on public.tasks
    for insert to authenticated
    with check (user_id = auth.uid()
                and (public.share_member('plan', plan_id)
                     or public.share_member('todocat', category_id)));
exception when duplicate_object then null; end $$;
do $$ begin
  create policy "tasks member update" on public.tasks
    for update to authenticated
    using (public.share_member('plan', plan_id)
           or public.share_member('todocat', category_id))
    with check (public.share_member('plan', plan_id)
                or public.share_member('todocat', category_id));
exception when duplicate_object then null; end $$;
do $$ begin
  create policy "tasks member delete" on public.tasks
    for delete to authenticated
    using (public.share_member('plan', plan_id)
           or public.share_member('todocat', category_id));
exception when duplicate_object then null; end $$;
do $$ begin
  create policy "categories todocat read" on public.categories
    for select to authenticated
    using (kind = 'task' and public.share_member('todocat', id));
exception when duplicate_object then null; end $$;
-- Pre-order (day) list: read + edit list and items.
do $$ begin
  create policy "day_lists member read" on public.day_lists
    for select to authenticated using (public.share_member('daylist', id));
exception when duplicate_object then null; end $$;
do $$ begin
  create policy "day_lists member update" on public.day_lists
    for update to authenticated
    using (public.share_member('daylist', id))
    with check (public.share_member('daylist', id));
exception when duplicate_object then null; end $$;
do $$ begin
  create policy "day_list_items member read" on public.day_list_items
    for select to authenticated using (public.share_member('daylist', day_list_id));
exception when duplicate_object then null; end $$;
do $$ begin
  create policy "day_list_items member insert" on public.day_list_items
    for insert to authenticated
    with check (user_id = auth.uid() and public.share_member('daylist', day_list_id));
exception when duplicate_object then null; end $$;
do $$ begin
  create policy "day_list_items member update" on public.day_list_items
    for update to authenticated
    using (public.share_member('daylist', day_list_id))
    with check (public.share_member('daylist', day_list_id));
exception when duplicate_object then null; end $$;
do $$ begin
  create policy "day_list_items member delete" on public.day_list_items
    for delete to authenticated
    using (public.share_member('daylist', day_list_id));
exception when duplicate_object then null; end $$;
-- Habit: READ-ONLY for members (habit row + check-in history).
do $$ begin
  create policy "habits member read" on public.habits
    for select to authenticated using (public.share_member('habit', id));
exception when duplicate_object then null; end $$;
do $$ begin
  create policy "habit_logs member read" on public.habit_logs
    for select to authenticated using (public.share_member('habit', habit_id));
exception when duplicate_object then null; end $$;

-- Join any of the four kinds by code. Habit joiners are viewers,
-- the rest editors. Returns {kind, id, name} or {error}.
create or replace function public.join_share_code(p_code text, p_name text)
returns json language plpgsql security definer set search_path = public as $$
declare sc public.share_codes; nm text;
begin
  select * into sc from public.share_codes where code = upper(trim(p_code));
  if not found then
    return json_build_object('error', 'not_found');
  end if;
  if sc.owner_id = auth.uid() then
    return json_build_object('error', 'own_code');
  end if;
  if sc.kind = 'plan' then
    select title into nm from public.plans where id = sc.target_id;
  elsif sc.kind = 'todocat' then
    select name into nm from public.categories where id = sc.target_id;
  elsif sc.kind = 'daylist' then
    select coalesce(name, list_date::text) into nm from public.day_lists where id = sc.target_id;
  elsif sc.kind = 'habit' then
    select name into nm from public.habits where id = sc.target_id;
  end if;
  if nm is null then
    return json_build_object('error', 'not_found');
  end if;
  insert into public.share_members(kind, target_id, user_id, role, display_name)
  values (sc.kind, sc.target_id, auth.uid(),
          case when sc.kind = 'habit' then 'viewer' else 'editor' end,
          nullif(trim(coalesce(p_name,'')), ''))
  on conflict (kind, target_id, user_id) do nothing;
  return json_build_object('kind', sc.kind, 'id', sc.target_id, 'name', nm);
end $$;
grant execute on function public.join_share_code(text, text) to authenticated;
