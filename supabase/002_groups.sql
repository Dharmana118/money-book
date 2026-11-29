-- Money Book · Groups upgrade (run after schema.sql). Safe to run more than once; keeps existing data.

-- ---------- several devices per person ----------
create table if not exists public.member_devices (
  member_id uuid not null references public.members(id) on delete cascade,
  user_id uuid not null references auth.users(id) on delete cascade,
  created_at timestamptz not null default now(),
  primary key (member_id, user_id)
);
create index if not exists member_devices_user_idx on public.member_devices(user_id);
insert into public.member_devices(member_id, user_id)
  select id, user_id from public.members where user_id is not null
  on conflict do nothing;

create table if not exists public.device_links (
  code text primary key,
  user_id uuid not null references auth.users(id) on delete cascade,
  expires_at timestamptz not null
);

-- ---------- new columns ----------
alter table public.members add column if not exists muted boolean not null default false;
alter table public.splits add column if not exists reminded jsonb not null default '{}';
alter table public.settlements add column if not exists split_id uuid references public.splits(id) on delete set null;

-- one phone can get notifications for several groups
do $$ begin
  if exists (select 1 from pg_constraint where conname = 'push_subs_pkey'
             and pg_get_constraintdef(oid) = 'PRIMARY KEY (endpoint)') then
    alter table public.push_subs drop constraint push_subs_pkey;
    alter table public.push_subs add primary key (endpoint, member_id);
  end if;
end $$;

-- ---------- messages and replies ----------
create table if not exists public.messages (
  id uuid primary key default gen_random_uuid(),
  group_id uuid not null references public.groups(id) on delete cascade,
  member_id uuid not null references public.members(id),
  split_id uuid references public.splits(id) on delete cascade,
  body text not null check (char_length(body) between 1 and 1000),
  deleted boolean not null default false,
  notified_at timestamptz,
  created_at timestamptz not null default now()
);
create index if not exists messages_group_idx on public.messages(group_id, created_at desc);
create index if not exists messages_split_idx on public.messages(split_id);

-- ---------- membership helpers now look at devices ----------
create or replace function public.is_member(g uuid) returns boolean
language sql stable security definer set search_path = public as $$
  select exists(select 1 from members m join member_devices d on d.member_id = m.id
                where m.group_id = g and d.user_id = auth.uid());
$$;

create or replace function public.my_member_in(g uuid, m uuid) returns boolean
language sql stable security definer set search_path = public as $$
  select exists(select 1 from members mm join member_devices d on d.member_id = mm.id
                where mm.id = m and mm.group_id = g and d.user_id = auth.uid());
$$;

create or replace function public.split_in(g uuid, s uuid) returns boolean
language sql stable security definer set search_path = public as $$
  select s is null or exists(select 1 from splits where id = s and group_id = g);
$$;

-- ---------- access rules ----------
alter table public.member_devices enable row level security;
alter table public.device_links enable row level security;   -- no policies: only the functions below use it
alter table public.messages enable row level security;

drop policy if exists devices_own on public.member_devices;
create policy devices_own on public.member_devices for select to authenticated using (user_id = auth.uid());

drop policy if exists members_rename_self on public.members;
drop policy if exists members_update_self on public.members;
create policy members_update_self on public.members for update to authenticated
  using (public.my_member_in(group_id, id)) with check (public.my_member_in(group_id, id));

drop policy if exists msg_read on public.messages;
create policy msg_read on public.messages for select to authenticated using (public.is_member(group_id));
drop policy if exists msg_add on public.messages;
create policy msg_add on public.messages for insert to authenticated
  with check (public.my_member_in(group_id, member_id) and public.split_in(group_id, split_id));
drop policy if exists msg_edit_own on public.messages;
create policy msg_edit_own on public.messages for update to authenticated
  using (public.my_member_in(group_id, member_id)) with check (public.my_member_in(group_id, member_id));

drop policy if exists settle_add on public.settlements;
create policy settle_add on public.settlements for insert to authenticated
  with check (public.my_member_in(group_id, created_by) and public.member_in(group_id, from_member)
              and public.member_in(group_id, to_member) and public.split_in(group_id, split_id));

drop policy if exists push_own on public.push_subs;
create policy push_own on public.push_subs for all to authenticated
  using (user_id = auth.uid())
  with check (user_id = auth.uid() and exists(select 1 from public.member_devices d
              where d.member_id = push_subs.member_id and d.user_id = auth.uid()));

-- ---------- actions ----------
create or replace function public.create_group(p_name text, p_my_name text) returns json
language plpgsql security definer set search_path = public as $$
declare g uuid; m uuid; c text; alphabet text := 'ABCDEFGHJKLMNPQRSTUVWXYZ23456789'; i int;
begin
  if auth.uid() is null then raise exception 'not signed in'; end if;
  if (select count(*) from member_devices where user_id = auth.uid()) >= 20 then raise exception 'too many groups'; end if;
  loop
    c := '';
    for i in 1..6 loop c := c || substr(alphabet, 1 + floor(random() * length(alphabet))::int, 1); end loop;
    exit when not exists(select 1 from groups where code = c);
  end loop;
  insert into groups(name, code) values (left(trim(p_name), 60), c) returning id into g;
  insert into members(group_id, user_id, name) values (g, auth.uid(), left(trim(p_my_name), 40)) returning id into m;
  insert into member_devices(member_id, user_id) values (m, auth.uid());
  return json_build_object('group_id', g, 'member_id', m, 'code', c);
end $$;

create or replace function public.join_group(p_code text, p_my_name text, p_claim uuid default null) returns json
language plpgsql security definer set search_path = public as $$
declare g uuid; m uuid; taken json;
begin
  if auth.uid() is null then raise exception 'not signed in'; end if;
  select id into g from groups where code = upper(trim(p_code));
  if g is null then raise exception 'wrong code'; end if;
  select mm.id into m from members mm join member_devices d on d.member_id = mm.id
    where mm.group_id = g and d.user_id = auth.uid() limit 1;
  if m is not null then return json_build_object('group_id', g, 'member_id', m); end if;
  if p_claim is not null then
    select id into m from members where id = p_claim and group_id = g;
    if m is null then raise exception 'member not found'; end if;
    insert into member_devices(member_id, user_id) values (m, auth.uid()) on conflict do nothing;
    update members set user_id = coalesce(user_id, auth.uid()) where id = m;
    return json_build_object('group_id', g, 'member_id', m);
  end if;
  select json_agg(json_build_object('id', id, 'name', name)) into taken
    from members where group_id = g and lower(name) = lower(trim(p_my_name));
  if taken is not null then return json_build_object('group_id', g, 'name_taken', taken); end if;
  if (select count(*) from members where group_id = g) >= 30 then raise exception 'group is full'; end if;
  insert into members(group_id, user_id, name) values (g, auth.uid(), left(trim(p_my_name), 40)) returning id into m;
  insert into member_devices(member_id, user_id) values (m, auth.uid());
  return json_build_object('group_id', g, 'member_id', m);
end $$;

create or replace function public.leave_group(p_group uuid) returns void
language plpgsql security definer set search_path = public as $$
begin
  delete from push_subs where user_id = auth.uid() and member_id in (select id from members where group_id = p_group);
  delete from member_devices where user_id = auth.uid() and member_id in (select id from members where group_id = p_group);
  update members set user_id = null where group_id = p_group and user_id = auth.uid();
end $$;

create or replace function public.set_mute(p_group uuid, p_muted boolean) returns void
language sql security definer set search_path = public as $$
  update members set muted = p_muted
  where group_id = p_group and id in (select member_id from member_devices where user_id = auth.uid());
$$;

create or replace function public.create_link_code() returns json
language plpgsql security definer set search_path = public as $$
declare c text; alphabet text := 'ABCDEFGHJKLMNPQRSTUVWXYZ23456789'; i int;
begin
  if auth.uid() is null then raise exception 'not signed in'; end if;
  delete from device_links where user_id = auth.uid() or expires_at < now();
  loop
    c := '';
    for i in 1..8 loop c := c || substr(alphabet, 1 + floor(random() * length(alphabet))::int, 1); end loop;
    exit when not exists(select 1 from device_links where code = c);
  end loop;
  insert into device_links(code, user_id, expires_at) values (c, auth.uid(), now() + interval '15 minutes');
  return json_build_object('code', c, 'expires_at', now() + interval '15 minutes');
end $$;

create or replace function public.use_link_code(p_code text) returns json
language plpgsql security definer set search_path = public as $$
declare src uuid; n int;
begin
  if auth.uid() is null then raise exception 'not signed in'; end if;
  select user_id into src from device_links
    where code = upper(regexp_replace(p_code, '[^A-Za-z0-9]', '', 'g')) and expires_at > now();
  if src is null then raise exception 'link code expired or wrong'; end if;
  insert into member_devices(member_id, user_id)
    select member_id, auth.uid() from member_devices where user_id = src
    on conflict do nothing;
  get diagnostics n = row_count;
  delete from device_links where user_id = src;
  return json_build_object('linked', n);
end $$;

revoke all on function public.create_group(text, text) from public, anon;
revoke all on function public.join_group(text, text, uuid) from public, anon;
revoke all on function public.leave_group(uuid) from public, anon;
revoke all on function public.set_mute(uuid, boolean) from public, anon;
revoke all on function public.create_link_code() from public, anon;
revoke all on function public.use_link_code(text) from public, anon;
grant execute on function public.create_group(text, text) to authenticated;
grant execute on function public.join_group(text, text, uuid) to authenticated;
grant execute on function public.leave_group(uuid) to authenticated;
grant execute on function public.set_mute(uuid, boolean) to authenticated;
grant execute on function public.create_link_code() to authenticated;
grant execute on function public.use_link_code(text) to authenticated;

-- ---------- live updates in the app ----------
do $$
declare t text;
begin
  if exists (select 1 from pg_publication where pubname = 'supabase_realtime') then
    foreach t in array array['messages', 'splits', 'settlements'] loop
      if not exists (select 1 from pg_publication_tables where pubname = 'supabase_realtime' and schemaname = 'public' and tablename = t) then
        execute format('alter publication supabase_realtime add table public.%I', t);
      end if;
    end loop;
  end if;
end $$;
