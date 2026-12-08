-- =============================================================
--  ORDER DESK — Supabase database setup
--  Paste this whole file into Supabase → SQL Editor → New query → Run.
--  Safe to run once on a new, empty project.
-- =============================================================

-- ---------- 1. Team members (profiles) ----------
-- Every login gets a profile. Roles:
--   pending = signed up, waiting for the admin to approve (sees nothing)
--   worker  = can see and update orders
--   admin   = can also delete orders, change settings and approve people
-- The FIRST person to sign up becomes admin automatically (that's you).
create table if not exists public.profiles (
  id         uuid primary key references auth.users on delete cascade,
  name       text not null default '',
  role       text not null default 'pending' check (role in ('pending','worker','admin')),
  created_at timestamptz not null default now()
);

create or replace function public.handle_new_user()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  insert into public.profiles (id, name, role)
  values (
    new.id,
    coalesce(nullif(trim(new.raw_user_meta_data->>'name'), ''), split_part(new.email, '@', 1)),
    case when exists (select 1 from public.profiles) then 'pending' else 'admin' end
  );
  return new;
end $$;

drop trigger if exists on_auth_user_created on auth.users;
create trigger on_auth_user_created
  after insert on auth.users
  for each row execute function public.handle_new_user();

-- The current user's role (used by every security rule below)
create or replace function public.my_role()
returns text language sql stable security definer set search_path = public as $$
  select role from public.profiles where id = auth.uid()
$$;

alter table public.profiles enable row level security;
drop policy if exists "read profiles" on public.profiles;
create policy "read profiles" on public.profiles for select to authenticated
  using (public.my_role() in ('worker','admin') or id = auth.uid());
drop policy if exists "admin updates profiles" on public.profiles;
create policy "admin updates profiles" on public.profiles for update to authenticated
  using (public.my_role() = 'admin') with check (public.my_role() = 'admin');
drop policy if exists "admin deletes profiles" on public.profiles;
create policy "admin deletes profiles" on public.profiles for delete to authenticated
  using (public.my_role() = 'admin');

-- ---------- 2. Settings (stages and brands) ----------
create table if not exists public.settings (
  id         int primary key default 1 check (id = 1),
  stages     jsonb not null,
  brands     jsonb not null,
  updated_at timestamptz not null default now()
);

insert into public.settings (id, stages, brands) values (1,
  '[{"id":"new","name":"New order"},{"id":"design","name":"Design & approval"},{"id":"material","name":"Materials"},{"id":"cutting","name":"Cutting"},{"id":"stitching","name":"Stitching"},{"id":"emb","name":"Embroidery / print"},{"id":"qc","name":"Quality check"},{"id":"packed","name":"Packed"},{"id":"shipped","name":"Shipped"},{"id":"delivered","name":"Delivered"}]',
  '["Emporio Vogue","Lupine","Bolt Padel","Repster","Syndicate","Squarfit"]'
) on conflict (id) do nothing;

alter table public.settings enable row level security;
drop policy if exists "members read settings" on public.settings;
create policy "members read settings" on public.settings for select to authenticated
  using (public.my_role() in ('worker','admin'));
drop policy if exists "admin updates settings" on public.settings;
create policy "admin updates settings" on public.settings for update to authenticated
  using (public.my_role() = 'admin') with check (public.my_role() = 'admin');

-- ---------- 3. Orders ----------
create table if not exists public.orders (
  id          uuid primary key default gen_random_uuid(),
  order_no    text not null,
  customer    text not null default '',
  brand       text not null default '',
  channel     text not null default '',
  product     text not null default '',
  qty         text not null default '',
  due_date    date,
  priority    text not null default 'Normal',
  stage       text not null default 'new',
  stage_at    timestamptz not null default now(),
  assignee    uuid references public.profiles(id) on delete set null,
  carrier     text not null default '',
  tracking    text not null default '',
  notes       text not null default '',
  photos      jsonb not null default '[]',
  files       jsonb not null default '[]',
  links       jsonb not null default '[]',
  log         jsonb not null default '[]',
  created_at  timestamptz not null default now(),
  created_by  uuid default auth.uid() references public.profiles(id) on delete set null,
  updated_at  timestamptz not null default now(),
  updated_by  uuid references public.profiles(id) on delete set null
);
create index if not exists orders_stage_idx on public.orders (stage);

alter table public.orders enable row level security;
drop policy if exists "members read orders" on public.orders;
create policy "members read orders" on public.orders for select to authenticated
  using (public.my_role() in ('worker','admin'));
drop policy if exists "members add orders" on public.orders;
create policy "members add orders" on public.orders for insert to authenticated
  with check (public.my_role() in ('worker','admin'));
drop policy if exists "members update orders" on public.orders;
create policy "members update orders" on public.orders for update to authenticated
  using (public.my_role() in ('worker','admin')) with check (public.my_role() in ('worker','admin'));
drop policy if exists "admin deletes orders" on public.orders;
create policy "admin deletes orders" on public.orders for delete to authenticated
  using (public.my_role() = 'admin');

-- Table access for logged-in users (the security rules above still decide which rows)
grant usage on schema public to authenticated;
grant select, update, delete on public.profiles to authenticated;
grant select, update on public.settings to authenticated;
grant select, insert, update, delete on public.orders to authenticated;

-- ---------- 4. Live updates ----------
-- So a change on one phone shows on every other phone within a second.
alter table public.orders replica identity full;
do $$
declare t text;
begin
  foreach t in array array['orders','settings','profiles'] loop
    if not exists (select 1 from pg_publication_tables
                   where pubname = 'supabase_realtime' and schemaname = 'public' and tablename = t) then
      execute format('alter publication supabase_realtime add table public.%I', t);
    end if;
  end loop;
end $$;

-- ---------- 5. File storage (photos and design files) ----------
-- Private bucket: files open only for approved team members. 50 MB per file.
insert into storage.buckets (id, name, public, file_size_limit)
values ('order-files', 'order-files', false, 52428800)
on conflict (id) do nothing;

drop policy if exists "members read order files" on storage.objects;
create policy "members read order files" on storage.objects for select to authenticated
  using (bucket_id = 'order-files' and public.my_role() in ('worker','admin'));
drop policy if exists "members upload order files" on storage.objects;
create policy "members upload order files" on storage.objects for insert to authenticated
  with check (bucket_id = 'order-files' and public.my_role() in ('worker','admin'));
drop policy if exists "admin deletes order files" on storage.objects;
create policy "admin deletes order files" on storage.objects for delete to authenticated
  using (bucket_id = 'order-files' and public.my_role() = 'admin');

-- Done. Now go back to the setup guide (README) for the next step.
