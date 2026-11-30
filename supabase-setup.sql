-- Joint Alkansya: run once in Supabase > SQL Editor
create extension if not exists pgcrypto;

create table public.groups(
  id uuid primary key default gen_random_uuid(),
  invite_code text not null unique default upper(substr(encode(gen_random_bytes(6),'hex'),1,8)),
  goal_cents bigint not null default 5000000 check (goal_cents > 0),
  created_at timestamptz not null default now());

create table public.profiles(
  id uuid primary key references auth.users on delete cascade,
  display_name text not null default 'Me' check (char_length(display_name) between 1 and 20),
  group_id uuid references public.groups on delete set null,
  created_at timestamptz not null default now());

create table public.transactions(
  id uuid primary key default gen_random_uuid(),   -- client-generated => retries can't duplicate
  group_id uuid not null references public.groups on delete cascade,
  user_id uuid not null references public.profiles on delete restrict,
  type text not null check (type in ('deposit','withdrawal')),
  amount_cents bigint not null check (amount_cents > 0 and amount_cents <= 100000000000),
  reason text check (char_length(reason) <= 80),
  created_at timestamptz not null default now(),
  check (type = 'deposit' or char_length(btrim(coalesce(reason,''))) > 0));
create index on public.transactions (group_id, created_at desc);

-- profile row on sign-up
create function public.handle_new_user() returns trigger language plpgsql security definer set search_path=public as $$
begin
  insert into profiles(id, display_name)
  values (new.id, left(coalesce(nullif(btrim(new.raw_user_meta_data->>'display_name'),''),'Me'),20));
  return new;
end $$;
create trigger on_auth_user_created after insert on auth.users for each row execute function public.handle_new_user();

create function public.my_group() returns uuid language sql stable security definer set search_path=public as $$
  select group_id from profiles where id = auth.uid() $$;

-- create / join (max two members)
create function public.create_group() returns uuid language plpgsql security definer set search_path=public as $$
declare g uuid;
begin
  if auth.uid() is null then raise exception 'Not signed in'; end if;
  if (select group_id from profiles where id = auth.uid()) is not null then raise exception 'You already belong to an alkansya'; end if;
  insert into groups default values returning id into g;
  update profiles set group_id = g where id = auth.uid();
  return g;
end $$;

create function public.join_group(code text) returns uuid language plpgsql security definer set search_path=public as $$
declare g uuid;
begin
  if auth.uid() is null then raise exception 'Not signed in'; end if;
  if (select group_id from profiles where id = auth.uid()) is not null then raise exception 'You already belong to an alkansya'; end if;
  select id into g from groups where invite_code = upper(btrim(code)) for update;
  if g is null then raise exception 'Invalid invite code'; end if;
  if (select count(*) from profiles where group_id = g) >= 2 then raise exception 'This alkansya already has two members'; end if;
  update profiles set group_id = g where id = auth.uid();
  return g;
end $$;
revoke execute on function public.create_group(), public.join_group(text) from anon, public;
grant execute on function public.create_group(), public.join_group(text) to authenticated;

-- total can never go below zero (checked at commit, so bulk imports work)
create function public.check_balance() returns trigger language plpgsql security definer set search_path=public as $$
declare gid uuid := coalesce(new.group_id, old.group_id); bal bigint;
begin
  select coalesce(sum(case when type='deposit' then amount_cents else -amount_cents end),0) into bal from transactions where group_id = gid;
  if bal < 0 then raise exception 'Total savings cannot go below ₱0'; end if;
  return null;
end $$;
create constraint trigger tx_balance after insert or update or delete on public.transactions
  deferrable initially deferred for each row execute function public.check_balance();

-- Row Level Security
alter table public.groups enable row level security;
alter table public.profiles enable row level security;
alter table public.transactions enable row level security;
revoke all on all tables in schema public from anon;

create policy g_sel on public.groups for select to authenticated using (id = my_group());
create policy g_upd on public.groups for update to authenticated using (id = my_group()) with check (id = my_group());
revoke update on public.groups from authenticated; grant update (goal_cents) on public.groups to authenticated;

create policy p_sel on public.profiles for select to authenticated using (id = auth.uid() or group_id = my_group());
create policy p_upd on public.profiles for update to authenticated using (id = auth.uid()) with check (id = auth.uid());
revoke update on public.profiles from authenticated; grant update (display_name) on public.profiles to authenticated;

create policy t_sel on public.transactions for select to authenticated using (group_id = my_group());
create policy t_ins on public.transactions for insert to authenticated
  with check (group_id = my_group() and user_id in (select id from profiles where group_id = my_group()));
create policy t_upd on public.transactions for update to authenticated
  using (group_id = my_group())
  with check (group_id = my_group() and user_id in (select id from profiles where group_id = my_group()));
create policy t_del on public.transactions for delete to authenticated using (group_id = my_group());

-- Realtime
alter table public.transactions replica identity full;
alter publication supabase_realtime add table public.transactions, public.groups, public.profiles;
