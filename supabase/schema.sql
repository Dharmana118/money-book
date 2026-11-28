-- Money Book · shared splits
-- Run once in Supabase → SQL Editor.

create extension if not exists pgcrypto;

-- ---------- tables ----------
create table if not exists public.groups (
  id uuid primary key default gen_random_uuid(),
  name text not null check (char_length(name) between 1 and 60),
  code text not null unique,
  created_at timestamptz not null default now()
);

create table if not exists public.members (
  id uuid primary key default gen_random_uuid(),
  group_id uuid not null references public.groups(id) on delete cascade,
  user_id uuid references auth.users(id) on delete set null,
  name text not null check (char_length(name) between 1 and 40),
  created_at timestamptz not null default now(),
  unique (group_id, user_id)
);

create table if not exists public.splits (
  id uuid primary key default gen_random_uuid(),
  group_id uuid not null references public.groups(id) on delete cascade,
  created_by uuid not null references public.members(id),
  paid_by uuid not null references public.members(id),
  title text not null check (char_length(title) between 1 and 80),
  amount numeric(12,2) not null check (amount > 0 and amount < 100000000),
  shares jsonb not null,
  spent_on date not null default current_date,
  note text check (note is null or char_length(note) <= 200),
  deleted boolean not null default false,
  notified_at timestamptz,
  created_at timestamptz not null default now()
);

create table if not exists public.settlements (
  id uuid primary key default gen_random_uuid(),
  group_id uuid not null references public.groups(id) on delete cascade,
  created_by uuid not null references public.members(id),
  from_member uuid not null references public.members(id),
  to_member uuid not null references public.members(id),
  amount numeric(12,2) not null check (amount > 0 and amount < 100000000),
  paid_on date not null default current_date,
  deleted boolean not null default false,
  notified_at timestamptz,
  created_at timestamptz not null default now(),
  check (from_member <> to_member)
);

create table if not exists public.push_subs (
  endpoint text primary key,
  member_id uuid not null references public.members(id) on delete cascade,
  user_id uuid not null default auth.uid(),
  p256dh text not null,
  auth text not null,
  created_at timestamptz not null default now()
);

create index if not exists members_group_idx on public.members(group_id);
create index if not exists members_user_idx on public.members(user_id);
create index if not exists splits_group_idx on public.splits(group_id, created_at desc);
create index if not exists settlements_group_idx on public.settlements(group_id, created_at desc);
create index if not exists push_member_idx on public.push_subs(member_id);

-- ---------- helpers ----------
create or replace function public.is_member(g uuid) returns boolean
language sql stable security definer set search_path = public as $$
  select exists(select 1 from members where group_id = g and user_id = auth.uid());
$$;

create or replace function public.my_member_in(g uuid, m uuid) returns boolean
language sql stable security definer set search_path = public as $$
  select exists(select 1 from members where id = m and group_id = g and user_id = auth.uid());
$$;

create or replace function public.member_in(g uuid, m uuid) returns boolean
language sql stable security definer set search_path = public as $$
  select exists(select 1 from members where id = m and group_id = g);
$$;

-- ---------- row level security ----------
alter table public.groups enable row level security;
alter table public.members enable row level security;
alter table public.splits enable row level security;
alter table public.settlements enable row level security;
alter table public.push_subs enable row level security;

drop policy if exists groups_read on public.groups;
create policy groups_read on public.groups for select to authenticated using (public.is_member(id));

drop policy if exists members_read on public.members;
create policy members_read on public.members for select to authenticated using (public.is_member(group_id));
drop policy if exists members_rename_self on public.members;
create policy members_rename_self on public.members for update to authenticated
  using (user_id = auth.uid()) with check (user_id = auth.uid());

drop policy if exists splits_read on public.splits;
create policy splits_read on public.splits for select to authenticated using (public.is_member(group_id));
drop policy if exists splits_add on public.splits;
create policy splits_add on public.splits for insert to authenticated
  with check (public.my_member_in(group_id, created_by) and public.member_in(group_id, paid_by) and jsonb_typeof(shares) = 'object');
drop policy if exists splits_edit_own on public.splits;
create policy splits_edit_own on public.splits for update to authenticated
  using (public.my_member_in(group_id, created_by))
  with check (public.my_member_in(group_id, created_by) and public.member_in(group_id, paid_by));

drop policy if exists settle_read on public.settlements;
create policy settle_read on public.settlements for select to authenticated using (public.is_member(group_id));
drop policy if exists settle_add on public.settlements;
create policy settle_add on public.settlements for insert to authenticated
  with check (public.my_member_in(group_id, created_by) and public.member_in(group_id, from_member) and public.member_in(group_id, to_member));
drop policy if exists settle_edit_own on public.settlements;
create policy settle_edit_own on public.settlements for update to authenticated
  using (public.my_member_in(group_id, created_by)) with check (public.my_member_in(group_id, created_by));

drop policy if exists push_own on public.push_subs;
create policy push_own on public.push_subs for all to authenticated
  using (user_id = auth.uid())
  with check (user_id = auth.uid() and exists(select 1 from public.members m where m.id = member_id and m.user_id = auth.uid()));

-- ---------- actions ----------
create or replace function public.create_group(p_name text, p_my_name text) returns json
language plpgsql security definer set search_path = public as $$
declare g uuid; m uuid; c text; alphabet text := 'ABCDEFGHJKLMNPQRSTUVWXYZ23456789'; i int;
begin
  if auth.uid() is null then raise exception 'not signed in'; end if;
  if (select count(*) from members where user_id = auth.uid()) >= 10 then raise exception 'too many groups'; end if;
  loop
    c := '';
    for i in 1..6 loop c := c || substr(alphabet, 1 + floor(random() * length(alphabet))::int, 1); end loop;
    exit when not exists(select 1 from groups where code = c);
  end loop;
  insert into groups(name, code) values (left(trim(p_name), 60), c) returning id into g;
  insert into members(group_id, user_id, name) values (g, auth.uid(), left(trim(p_my_name), 40)) returning id into m;
  return json_build_object('group_id', g, 'member_id', m, 'code', c);
end $$;

create or replace function public.join_group(p_code text, p_my_name text, p_claim uuid default null) returns json
language plpgsql security definer set search_path = public as $$
declare g uuid; m uuid; taken json;
begin
  if auth.uid() is null then raise exception 'not signed in'; end if;
  select id into g from groups where code = upper(trim(p_code));
  if g is null then raise exception 'wrong code'; end if;
  select id into m from members where group_id = g and user_id = auth.uid();
  if m is not null then return json_build_object('group_id', g, 'member_id', m); end if;
  if p_claim is not null then
    update members set user_id = auth.uid() where id = p_claim and group_id = g returning id into m;
    if m is null then raise exception 'member not found'; end if;
    return json_build_object('group_id', g, 'member_id', m);
  end if;
  select json_agg(json_build_object('id', id, 'name', name)) into taken
    from members where group_id = g and lower(name) = lower(trim(p_my_name));
  if taken is not null then return json_build_object('group_id', g, 'name_taken', taken); end if;
  if (select count(*) from members where group_id = g) >= 30 then raise exception 'group is full'; end if;
  insert into members(group_id, user_id, name) values (g, auth.uid(), left(trim(p_my_name), 40)) returning id into m;
  return json_build_object('group_id', g, 'member_id', m);
end $$;

create or replace function public.leave_group(p_group uuid) returns void
language sql security definer set search_path = public as $$
  delete from push_subs where member_id in (select id from members where group_id = p_group and user_id = auth.uid());
  update members set user_id = null where group_id = p_group and user_id = auth.uid();
$$;

revoke all on function public.create_group(text, text) from public, anon;
revoke all on function public.join_group(text, text, uuid) from public, anon;
revoke all on function public.leave_group(uuid) from public, anon;
grant execute on function public.create_group(text, text) to authenticated;
grant execute on function public.join_group(text, text, uuid) to authenticated;
grant execute on function public.leave_group(uuid) to authenticated;
