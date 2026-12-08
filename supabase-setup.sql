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

-- ---------- 6. Phone notifications for new orders ----------
-- Needs the "notify-new-order" Edge Function (supabase/functions/notify-new-order)
-- and three Vault secrets: order_push_hook (random text), vapid_public, vapid_private.
create extension if not exists pg_net with schema extensions;

create table if not exists public.push_subs (
  endpoint   text primary key,
  user_id    uuid not null references public.profiles(id) on delete cascade,
  sub        jsonb not null,
  created_at timestamptz not null default now()
);
create index if not exists push_subs_user_idx on public.push_subs (user_id);
alter table public.push_subs enable row level security;
revoke all on public.push_subs from anon, authenticated;

create or replace function public.register_push(p_endpoint text, p_sub jsonb)
returns void language plpgsql security definer set search_path = public as $$
begin
  if coalesce(public.my_role(), '') not in ('worker','admin') then raise exception 'not approved'; end if;
  insert into public.push_subs (endpoint, user_id, sub) values (p_endpoint, auth.uid(), p_sub)
  on conflict (endpoint) do update set user_id = excluded.user_id, sub = excluded.sub, created_at = now();
end $$;
create or replace function public.unregister_push(p_endpoint text)
returns void language sql security definer set search_path = public as $$
  delete from public.push_subs where endpoint = p_endpoint and user_id = auth.uid()
$$;
revoke execute on function public.register_push(text, jsonb) from public, anon;
revoke execute on function public.unregister_push(text) from public, anon;
grant execute on function public.register_push(text, jsonb) to authenticated;
grant execute on function public.unregister_push(text) to authenticated;

create or replace function public.push_config()
returns jsonb language sql security definer set search_path = public as $$
  select coalesce(jsonb_object_agg(name, decrypted_secret), '{}'::jsonb)
  from vault.decrypted_secrets where name in ('order_push_hook','vapid_public','vapid_private','shopify_hook')
$$;
revoke execute on function public.push_config() from public, anon, authenticated;
grant execute on function public.push_config() to service_role;

create or replace function public.notify_new_order()
returns trigger language plpgsql security definer set search_path = public as $$
declare s text;
begin
  if new.source = 'import' then return new; end if;
  select decrypted_secret into s from vault.decrypted_secrets where name = 'order_push_hook';
  if s is null then return new; end if;
  perform net.http_post(
    url := 'https://evjigbzcwytqssrtdfup.supabase.co/functions/v1/notify-new-order',
    headers := jsonb_build_object('Content-Type','application/json','x-hook-secret', s),
    body := jsonb_build_object('record', jsonb_build_object('id', new.id, 'order_no', new.order_no,
      'customer', new.customer, 'brand', new.brand, 'created_by', new.created_by)),
    timeout_milliseconds := 8000);
  return new;
exception when others then return new;
end $$;
revoke execute on function public.notify_new_order() from public, anon, authenticated;
drop trigger if exists orders_notify_new on public.orders;
create trigger orders_notify_new after insert on public.orders for each row execute function public.notify_new_order();

grant usage on schema public to service_role;
grant select on public.profiles to service_role;
grant select, delete on public.push_subs to service_role;

-- ---------- 7. Shopify orders (Emporio Vogue) ----------
-- Needs the "shopify-order" Edge Function and a Vault secret named shopify_hook.
alter table public.orders add column if not exists source text not null default '';
alter table public.orders add column if not exists shopify_id text;
do $$ begin
  if not exists (select 1 from pg_constraint where conname = 'orders_shopify_id_key') then
    alter table public.orders add constraint orders_shopify_id_key unique (shopify_id);
  end if;
end $$;
grant select, insert on public.orders to service_role;
-- push_config() also returns 'shopify_hook', and notify_new_order() skips rows with source = 'import'.

-- ---------- 8. Copy of the store's product photos (for order photos) ----------
-- Refreshed every 6 hours from emporiovogue.com/products.json by the database itself.
grant update on public.orders to service_role;
create table if not exists public.product_images (
  product_id text primary key, title text not null default '', handle text not null default '',
  images jsonb not null default '[]', variant_images jsonb not null default '{}', updated_at timestamptz not null default now()
);
alter table public.product_images enable row level security;
revoke all on public.product_images from anon, authenticated;
grant select, insert, update on public.product_images to service_role;
create table if not exists public.app_state (key text primary key, value text);
alter table public.app_state enable row level security;
revoke all on public.app_state from anon, authenticated;
-- functions load_product_images(text) and refresh_product_images(): see migration "order_desk_product_image_catalog"
-- create extension if not exists pg_cron;
-- select cron.schedule('order-desk-product-images', '17 */6 * * *', 'select public.refresh_product_images()');

-- =============================================================
-- 9. Team access settings + vendors, bills and payments
-- (same as supabase/migrations/access_and_money.sql)
-- =============================================================
-- =============================================================
--  ORDER DESK — team access settings + Money (vendors, bills, payments)
-- =============================================================

-- ---------- Access settings per team member ----------
-- Admins can do everything. For team members, the admin switches these on or off:
--   orders_add     add new orders
--   orders_edit    change orders, move stages, upload photos and files
--   orders_delete  delete orders
--   money_view     see dues, bills, vendors and payments
--   money_edit     add vendors and bills, record payments
alter table public.profiles add column if not exists perms jsonb not null
  default '{"orders_add":true,"orders_edit":true,"orders_delete":false,"money_view":false,"money_edit":false}'::jsonb;

create or replace function public.has_perm(p text)
returns boolean language sql stable security definer set search_path = public as $$
  select coalesce((
    select role = 'admin' or (role = 'worker' and coalesce((perms ->> p)::boolean, false))
    from public.profiles where id = auth.uid()), false)
$$;
revoke execute on function public.has_perm(text) from public, anon;
grant execute on function public.has_perm(text) to authenticated;

-- Orders: everyone approved can see them; adding, changing and deleting follow the switches
drop policy if exists "members add orders" on public.orders;
create policy "members add orders" on public.orders for insert to authenticated
  with check (public.has_perm('orders_add'));
drop policy if exists "members update orders" on public.orders;
create policy "members update orders" on public.orders for update to authenticated
  using (public.has_perm('orders_edit')) with check (public.has_perm('orders_edit'));
drop policy if exists "admin deletes orders" on public.orders;
create policy "admin deletes orders" on public.orders for delete to authenticated
  using (public.has_perm('orders_delete'));

-- ---------- Money ----------
create table if not exists public.vendors (
  id         uuid primary key default gen_random_uuid(),
  name       text not null,
  category   text not null default '',
  phone      text not null default '',
  city       text not null default '',
  terms      text not null default '',
  notes      text not null default '',
  created_at timestamptz not null default now(),
  created_by uuid default auth.uid() references public.profiles(id) on delete set null,
  updated_at timestamptz not null default now()
);

create table if not exists public.bills (
  id         uuid primary key default gen_random_uuid(),
  vendor_id  uuid not null references public.vendors(id) on delete cascade,
  bill_no    text not null default '',
  bill_date  date not null default current_date,
  due_date   date,
  amount     numeric(14,2) not null check (amount >= 0),
  paid       numeric(14,2) not null default 0,
  orders     text not null default '',
  note       text not null default '',
  photos     jsonb not null default '[]',
  created_at timestamptz not null default now(),
  created_by uuid default auth.uid() references public.profiles(id) on delete set null,
  updated_at timestamptz not null default now()
);
create index if not exists bills_vendor_idx on public.bills (vendor_id);

create table if not exists public.payments (
  id         uuid primary key default gen_random_uuid(),
  vendor_id  uuid not null references public.vendors(id) on delete cascade,
  paid_on    date not null default current_date,
  amount     numeric(14,2) not null check (amount > 0),
  method     text not null default '',
  ref        text not null default '',
  note       text not null default '',
  photos     jsonb not null default '[]',
  alloc      jsonb not null default '[]',   -- [{bill, amount}] how this payment was applied to bills
  created_at timestamptz not null default now(),
  created_by uuid default auth.uid() references public.profiles(id) on delete set null
);
create index if not exists payments_vendor_idx on public.payments (vendor_id);

alter table public.vendors  enable row level security;
alter table public.bills    enable row level security;
alter table public.payments enable row level security;
grant select, insert, update, delete on public.vendors, public.bills, public.payments to authenticated;

do $$
declare t text;
begin
  foreach t in array array['vendors','bills','payments'] loop
    execute format('drop policy if exists "money read" on public.%I', t);
    execute format('create policy "money read" on public.%I for select to authenticated using (public.has_perm(''money_view'') or public.has_perm(''money_edit''))', t);
    execute format('drop policy if exists "money add" on public.%I', t);
    execute format('create policy "money add" on public.%I for insert to authenticated with check (public.has_perm(''money_edit''))', t);
    execute format('drop policy if exists "money change" on public.%I', t);
    execute format('create policy "money change" on public.%I for update to authenticated using (public.has_perm(''money_edit'')) with check (public.has_perm(''money_edit''))', t);
    execute format('drop policy if exists "money remove" on public.%I', t);
    if t = 'bills' then
      execute 'create policy "money remove" on public.bills for delete to authenticated using (public.has_perm(''money_edit'') and paid = 0)';
    else
      execute format('create policy "money remove" on public.%I for delete to authenticated using (public.has_perm(''money_edit''))', t);
    end if;
    if not exists (select 1 from pg_publication_tables where pubname = 'supabase_realtime' and schemaname = 'public' and tablename = t) then
      execute format('alter publication supabase_realtime add table public.%I', t);
    end if;
  end loop;
end $$;

-- Record a payment: applied to the chosen bill first, then the oldest unpaid bills.
-- Anything left over stays as an advance with that vendor.
create or replace function public.record_payment(
  p_vendor uuid, p_amount numeric, p_paid_on date, p_method text, p_ref text,
  p_note text default '', p_photos jsonb default '[]', p_bill uuid default null)
returns uuid language plpgsql security definer set search_path = public as $$
declare
  remaining numeric := p_amount; take numeric; b record; al jsonb := '[]'::jsonb; pid uuid;
begin
  if not public.has_perm('money_edit') then raise exception 'not allowed'; end if;
  if p_amount is null or p_amount <= 0 then raise exception 'amount must be more than zero'; end if;
  for b in select * from public.bills
           where vendor_id = p_vendor and amount - paid > 0
           order by (id = p_bill) desc nulls last, due_date nulls last, bill_date, created_at
           for update loop
    exit when remaining <= 0;
    take := least(remaining, b.amount - b.paid);
    update public.bills set paid = paid + take, updated_at = now() where id = b.id;
    al := al || jsonb_build_array(jsonb_build_object('bill', b.id, 'amount', take));
    remaining := remaining - take;
  end loop;
  insert into public.payments (vendor_id, paid_on, amount, method, ref, note, photos, alloc)
  values (p_vendor, coalesce(p_paid_on, current_date), p_amount, coalesce(p_method,''), coalesce(p_ref,''),
          coalesce(p_note,''), coalesce(p_photos,'[]'::jsonb), al)
  returning id into pid;
  return pid;
end $$;

-- Undo a payment: takes its amounts back off the bills it paid
create or replace function public.delete_payment(p_id uuid)
returns void language plpgsql security definer set search_path = public as $$
declare a jsonb;
begin
  if not public.has_perm('money_edit') then raise exception 'not allowed'; end if;
  for a in select jsonb_array_elements(alloc) from public.payments where id = p_id loop
    update public.bills set paid = greatest(0, paid - (a ->> 'amount')::numeric), updated_at = now()
    where id = (a ->> 'bill')::uuid;
  end loop;
  delete from public.payments where id = p_id;
end $$;
revoke execute on function public.record_payment(uuid, numeric, date, text, text, text, jsonb, uuid) from public, anon;
revoke execute on function public.delete_payment(uuid) from public, anon;
grant execute on function public.record_payment(uuid, numeric, date, text, text, text, jsonb, uuid) to authenticated;
grant execute on function public.delete_payment(uuid) to authenticated;

-- ---------- File rules: bill and receipt photos live under money/ ----------
drop policy if exists "members read order files" on storage.objects;
create policy "members read order files" on storage.objects for select to authenticated
  using (bucket_id = 'order-files' and (
    case when name like 'money/%' then public.has_perm('money_view') or public.has_perm('money_edit')
         else coalesce(public.my_role(), '') in ('worker','admin') end));
drop policy if exists "members upload order files" on storage.objects;
create policy "members upload order files" on storage.objects for insert to authenticated
  with check (bucket_id = 'order-files' and (
    case when name like 'money/%' then public.has_perm('money_edit')
         else public.has_perm('orders_edit') or public.has_perm('orders_add') end));
drop policy if exists "admin deletes order files" on storage.objects;
create policy "admin deletes order files" on storage.objects for delete to authenticated
  using (bucket_id = 'order-files' and (
    coalesce(public.my_role(), '') = 'admin'
    or (name like 'money/%' and public.has_perm('money_edit'))
    or (name not like 'money/%' and public.has_perm('orders_delete'))));

-- Done. Now go back to the setup guide (README) for the next step.
