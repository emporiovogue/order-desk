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


-- =============================================================
-- 10. Tasks & follow-ups, workflows, notifications, money rules v2
-- (same as supabase/migrations/tasks_print_money2.sql)
-- =============================================================
-- =============================================================
--  ORDER DESK — Tasks & follow-ups, workflows, in-app notifications,
--  and better money rules (advance, edit/delete paid bills, remove vendors)
-- =============================================================

-- ---------- Access: new switch "Assign tasks to others" ----------
alter table public.profiles alter column perms set default
  '{"orders_add":true,"orders_edit":true,"orders_delete":false,"money_view":false,"money_edit":false,"tasks_assign":false}'::jsonb;

create or replace function public.is_member()
returns boolean language sql stable security definer set search_path = public as $$
  select coalesce((select role in ('worker','admin') from public.profiles where id = auth.uid()), false)
$$;
revoke execute on function public.is_member() from public, anon;
grant execute on function public.is_member() to authenticated;

-- =============================================================
--  MONEY
-- =============================================================
alter table public.vendors add column if not exists archived boolean not null default false;

-- The one rule: spare payment money pays the oldest unpaid bills (a chosen bill first).
-- Whatever is still spare stays as an advance and pays the next bill automatically.
create or replace function public.settle_vendor(p_vendor uuid, p_first uuid default null)
returns void language plpgsql security definer set search_path = public as $$
declare p record; b record; spare numeric; take numeric; al jsonb;
begin
  for p in select id, amount, alloc from public.payments where vendor_id = p_vendor
           order by paid_on, created_at for update loop
    al := coalesce(p.alloc, '[]'::jsonb);
    spare := p.amount - coalesce((select sum((x->>'amount')::numeric) from jsonb_array_elements(al) x), 0);
    continue when spare <= 0;
    for b in select id, amount, paid from public.bills
             where vendor_id = p_vendor and amount - paid > 0
             order by (id = p_first) desc nulls last, due_date nulls last, bill_date, created_at
             for update loop
      exit when spare <= 0;
      take := least(spare, b.amount - b.paid);
      update public.bills set paid = paid + take, updated_at = now() where id = b.id;
      if exists (select 1 from jsonb_array_elements(al) x where x->>'bill' = b.id::text) then
        al := (select jsonb_agg(case when x->>'bill' = b.id::text
                 then jsonb_build_object('bill', b.id, 'amount', (x->>'amount')::numeric + take) else x end)
               from jsonb_array_elements(al) x);
      else
        al := al || jsonb_build_array(jsonb_build_object('bill', b.id, 'amount', take));
      end if;
      spare := spare - take;
    end loop;
    update public.payments set alloc = al where id = p.id;
  end loop;
end $$;
revoke execute on function public.settle_vendor(uuid, uuid) from public, anon, authenticated;

-- Take money back off one bill (newest payments first), so it becomes spare again
create or replace function public.unpay_bill(p_bill uuid, p_amount numeric)
returns void language plpgsql security definer set search_path = public as $$
declare p record; a numeric; t numeric; over numeric := p_amount;
begin
  for p in select id, alloc from public.payments
           where alloc @> jsonb_build_array(jsonb_build_object('bill', p_bill))
           order by paid_on desc, created_at desc for update loop
    exit when over <= 0;
    a := (select sum((x->>'amount')::numeric) from jsonb_array_elements(p.alloc) x where x->>'bill' = p_bill::text);
    t := least(a, over);
    update public.payments set alloc = coalesce((
      select jsonb_agg(case when x->>'bill' = p_bill::text then jsonb_build_object('bill', p_bill, 'amount', a - t) else x end)
      from jsonb_array_elements(p.alloc) x where not (x->>'bill' = p_bill::text and a - t <= 0)), '[]'::jsonb)
    where id = p.id;
    over := over - t;
  end loop;
  update public.bills set paid = greatest(0, paid - (p_amount - greatest(over, 0))), updated_at = now() where id = p_bill;
end $$;
revoke execute on function public.unpay_bill(uuid, numeric) from public, anon, authenticated;

-- Add or edit a bill. Any advance pays it straight away; lowering a paid bill frees the extra.
create or replace function public.save_bill(
  p_id uuid, p_vendor uuid, p_bill_no text, p_bill_date date, p_due_date date, p_amount numeric,
  p_orders text default '', p_note text default '', p_photos jsonb default null)
returns uuid language plpgsql security definer set search_path = public as $$
declare b record; bid uuid;
begin
  if not public.has_perm('money_edit') then raise exception 'not allowed'; end if;
  if p_amount is null or p_amount < 0 then raise exception 'amount must be zero or more'; end if;
  if p_id is null then
    insert into public.bills (vendor_id, bill_no, bill_date, due_date, amount, orders, note, photos)
    values (p_vendor, coalesce(p_bill_no,''), coalesce(p_bill_date, current_date), p_due_date, p_amount,
            coalesce(p_orders,''), coalesce(p_note,''), coalesce(p_photos,'[]'::jsonb))
    returning id into bid;
    perform public.settle_vendor(p_vendor, bid);
    return bid;
  end if;
  select * into b from public.bills where id = p_id for update;
  if not found then raise exception 'bill not found'; end if;
  if p_vendor is not null and p_vendor <> b.vendor_id and b.paid > 0 then
    raise exception 'This bill already has payments, so its vendor can''t be changed';
  end if;
  if b.paid > p_amount then perform public.unpay_bill(p_id, b.paid - p_amount); end if;
  update public.bills set vendor_id = coalesce(p_vendor, vendor_id), bill_no = coalesce(p_bill_no,''),
    bill_date = coalesce(p_bill_date, bill_date), due_date = p_due_date, amount = p_amount,
    orders = coalesce(p_orders,''), note = coalesce(p_note,''), photos = coalesce(p_photos, photos), updated_at = now()
  where id = p_id;
  perform public.settle_vendor(coalesce(p_vendor, b.vendor_id), p_id);
  return p_id;
end $$;

-- Delete a bill, even a paid one: its payments go back to the vendor's other bills, then advance
create or replace function public.delete_bill(p_id uuid)
returns void language plpgsql security definer set search_path = public as $$
declare v uuid;
begin
  if not public.has_perm('money_edit') then raise exception 'not allowed'; end if;
  select vendor_id into v from public.bills where id = p_id;
  if v is null then return; end if;
  update public.payments set alloc = coalesce((select jsonb_agg(x) from jsonb_array_elements(alloc) x where x->>'bill' <> p_id::text), '[]'::jsonb)
  where alloc @> jsonb_build_array(jsonb_build_object('bill', p_id));
  delete from public.bills where id = p_id;
  perform public.settle_vendor(v);
end $$;

-- Payments: applied to the chosen bill first, then the oldest bills; the rest is advance
create or replace function public.record_payment(
  p_vendor uuid, p_amount numeric, p_paid_on date, p_method text, p_ref text,
  p_note text default '', p_photos jsonb default '[]', p_bill uuid default null)
returns uuid language plpgsql security definer set search_path = public as $$
declare pid uuid;
begin
  if not public.has_perm('money_edit') then raise exception 'not allowed'; end if;
  if p_amount is null or p_amount <= 0 then raise exception 'amount must be more than zero'; end if;
  insert into public.payments (vendor_id, paid_on, amount, method, ref, note, photos, alloc)
  values (p_vendor, coalesce(p_paid_on, current_date), p_amount, coalesce(p_method,''), coalesce(p_ref,''),
          coalesce(p_note,''), coalesce(p_photos,'[]'::jsonb), '[]'::jsonb)
  returning id into pid;
  perform public.settle_vendor(p_vendor, p_bill);
  return pid;
end $$;

-- Undo a payment: the bills it paid become unpaid again, other spare money (advance) re-applies
create or replace function public.delete_payment(p_id uuid)
returns void language plpgsql security definer set search_path = public as $$
declare a jsonb; v uuid;
begin
  if not public.has_perm('money_edit') then raise exception 'not allowed'; end if;
  select vendor_id into v from public.payments where id = p_id;
  if v is null then return; end if;
  for a in select jsonb_array_elements(alloc) from public.payments where id = p_id loop
    update public.bills set paid = greatest(0, paid - (a ->> 'amount')::numeric), updated_at = now()
    where id = (a ->> 'bill')::uuid;
  end loop;
  delete from public.payments where id = p_id;
  perform public.settle_vendor(v);
end $$;

revoke execute on function public.save_bill(uuid, uuid, text, date, date, numeric, text, text, jsonb) from public, anon;
revoke execute on function public.delete_bill(uuid) from public, anon;
revoke execute on function public.record_payment(uuid, numeric, date, text, text, text, jsonb, uuid) from public, anon;
revoke execute on function public.delete_payment(uuid) from public, anon;
grant execute on function public.save_bill(uuid, uuid, text, date, date, numeric, text, text, jsonb) to authenticated;
grant execute on function public.delete_bill(uuid) to authenticated;
grant execute on function public.record_payment(uuid, numeric, date, text, text, text, jsonb, uuid) to authenticated;
grant execute on function public.delete_payment(uuid) to authenticated;

-- Bring every vendor's existing advance in line with the rule
do $$ declare v record; begin for v in select id from public.vendors loop perform public.settle_vendor(v.id); end loop; end $$;

-- =============================================================
--  TASKS, MESSAGES, WORKFLOWS, NOTIFICATIONS
-- =============================================================
create table if not exists public.tasks (
  id          uuid primary key default gen_random_uuid(),
  order_id    uuid references public.orders(id) on delete cascade,
  title       text not null,
  assignee    uuid references public.profiles(id) on delete set null,
  created_by  uuid default auth.uid() references public.profiles(id) on delete set null,
  due_date    date,
  due_time    text not null default '',
  priority    text not null default 'Normal',
  status      text not null default 'todo' check (status in ('todo','doing','done','wait')),
  flow_id     uuid,
  flow_name   text not null default '',
  step        int,
  steps       int,
  done_at     timestamptz,
  done_by     uuid references public.profiles(id) on delete set null,
  created_at  timestamptz not null default now(),
  updated_at  timestamptz not null default now()
);
create index if not exists tasks_order_idx on public.tasks (order_id);
create index if not exists tasks_assignee_idx on public.tasks (assignee);
create index if not exists tasks_flow_idx on public.tasks (flow_id);

create table if not exists public.messages (
  id          uuid primary key default gen_random_uuid(),
  order_id    uuid references public.orders(id) on delete cascade,
  task_id     uuid references public.tasks(id) on delete cascade,
  sender      uuid default auth.uid() references public.profiles(id) on delete set null,
  recipient   uuid references public.profiles(id) on delete set null,   -- null = everyone on the order
  body        text not null default '',
  photos      jsonb not null default '[]',
  kind        text not null default 'msg' check (kind in ('msg','followup','system')),
  remind_at   timestamptz,
  reminded    boolean not null default false,
  created_at  timestamptz not null default now()
);
create index if not exists messages_order_idx on public.messages (order_id);
create index if not exists messages_task_idx on public.messages (task_id);

create table if not exists public.workflows (
  id           uuid primary key default gen_random_uuid(),
  name         text not null,
  steps        jsonb not null default '[]',   -- [{title, assignee, days}]
  auto_shopify boolean not null default false,
  created_at   timestamptz not null default now(),
  updated_at   timestamptz not null default now()
);

create table if not exists public.notifications (
  id         uuid primary key default gen_random_uuid(),
  user_id    uuid not null references public.profiles(id) on delete cascade,
  title      text not null,
  body       text not null default '',
  task_id    uuid references public.tasks(id) on delete cascade,
  order_id   uuid references public.orders(id) on delete cascade,
  actor      uuid references public.profiles(id) on delete set null,
  read       boolean not null default false,
  created_at timestamptz not null default now()
);
create index if not exists notifications_user_idx on public.notifications (user_id, created_at desc);

alter table public.tasks enable row level security;
alter table public.messages enable row level security;
alter table public.workflows enable row level security;
alter table public.notifications enable row level security;
grant select, insert, update, delete on public.tasks, public.messages, public.workflows to authenticated;
grant select, update on public.notifications to authenticated;
grant select on public.notifications to service_role;

drop policy if exists "team reads tasks" on public.tasks;
create policy "team reads tasks" on public.tasks for select to authenticated using (public.is_member());
drop policy if exists "assign tasks" on public.tasks;
create policy "assign tasks" on public.tasks for insert to authenticated
  with check (public.has_perm('tasks_assign') or (assignee = auth.uid() and public.is_member()));
drop policy if exists "change tasks" on public.tasks;
create policy "change tasks" on public.tasks for update to authenticated
  using (public.has_perm('tasks_assign') or (created_by = auth.uid() and assignee = auth.uid()))
  with check (public.has_perm('tasks_assign') or (created_by = auth.uid() and assignee = auth.uid()));
drop policy if exists "remove tasks" on public.tasks;
create policy "remove tasks" on public.tasks for delete to authenticated
  using (public.has_perm('tasks_assign') or (created_by = auth.uid() and assignee = auth.uid()));

drop policy if exists "team reads messages" on public.messages;
create policy "team reads messages" on public.messages for select to authenticated using (public.is_member());
drop policy if exists "team sends messages" on public.messages;
create policy "team sends messages" on public.messages for insert to authenticated
  with check (public.is_member() and sender = auth.uid() and kind in ('msg','followup'));

drop policy if exists "team reads workflows" on public.workflows;
create policy "team reads workflows" on public.workflows for select to authenticated using (public.is_member());
drop policy if exists "assigners manage workflows" on public.workflows;
create policy "assigners manage workflows" on public.workflows for all to authenticated
  using (public.has_perm('tasks_assign')) with check (public.has_perm('tasks_assign'));

drop policy if exists "own notifications" on public.notifications;
create policy "own notifications" on public.notifications for select to authenticated using (user_id = auth.uid());
drop policy if exists "mark own read" on public.notifications;
create policy "mark own read" on public.notifications for update to authenticated
  using (user_id = auth.uid()) with check (user_id = auth.uid());

do $$
declare t text;
begin
  foreach t in array array['tasks','messages','workflows','notifications'] loop
    if not exists (select 1 from pg_publication_tables where pubname = 'supabase_realtime' and schemaname = 'public' and tablename = t) then
      execute format('alter publication supabase_realtime add table public.%I', t);
    end if;
  end loop;
end $$;

-- ---------- helpers ----------
create or replace function public.pname(p uuid)
returns text language sql stable security definer set search_path = public as $$
  select coalesce(nullif(split_part(trim(name), ' ', 1), ''), 'Someone') from public.profiles where id = p
$$;
revoke execute on function public.pname(uuid) from public, anon, authenticated;

create or replace function public.notify(p_user uuid, p_title text, p_body text, p_task uuid, p_order uuid, p_actor uuid)
returns void language plpgsql security definer set search_path = public as $$
begin
  if p_user is null or p_user is not distinct from p_actor then return; end if;
  if not exists (select 1 from public.profiles where id = p_user and role in ('worker','admin')) then return; end if;
  insert into public.notifications (user_id, title, body, task_id, order_id, actor)
  values (p_user, left(p_title, 200), left(coalesce(p_body,''), 300), p_task, p_order, p_actor);
end $$;
revoke execute on function public.notify(uuid, text, text, uuid, uuid, uuid) from public, anon, authenticated;

create or replace function public.order_label(p uuid)
returns text language sql stable security definer set search_path = public as $$
  select coalesce(nullif(order_no,''), 'an order') from public.orders where id = p
$$;
revoke execute on function public.order_label(uuid) from public, anon, authenticated;

create or replace function public.due_words(d date, tm text)
returns text language sql immutable as $$
  select case when d is null then '' when d < current_date then 'overdue' when d = current_date then 'due today'
              when d = current_date + 1 then 'due tomorrow' else 'due ' || to_char(d, 'FMDD Mon') end
         || case when d is not null and coalesce(tm,'') <> '' then ' ' || tm else '' end
$$;

-- ---------- new task / reassigned task -> tell the person ----------
create or replace function public.task_notify()
returns trigger language plpgsql security definer set search_path = public as $$
declare who uuid := coalesce(auth.uid(), new.created_by); lbl text := public.order_label(new.order_id);
begin
  if tg_op = 'INSERT' then
    if new.status = 'todo' then
      perform public.notify(new.assignee,
        case when new.flow_id is not null then 'Your turn: ' || new.title
             else coalesce(public.pname(who), 'Shopify') || ' gave you a task: ' || new.title end,
        concat_ws(' · ', lbl, nullif(public.due_words(new.due_date, new.due_time), ''), nullif(new.flow_name, '')),
        new.id, new.order_id, who);
    end if;
  elsif new.assignee is distinct from old.assignee then
    insert into public.messages (order_id, task_id, sender, body, kind)
    values (new.order_id, new.id, who, 'Moved from ' || coalesce(public.pname(old.assignee),'nobody') || ' to ' || coalesce(public.pname(new.assignee),'nobody'), 'system');
    if new.status in ('todo','doing') then
      perform public.notify(new.assignee, coalesce(public.pname(who),'Someone') || ' gave you a task: ' || new.title,
        concat_ws(' · ', lbl, nullif(public.due_words(new.due_date, new.due_time), '')), new.id, new.order_id, who);
    end if;
  end if;
  return new;
end $$;
revoke execute on function public.task_notify() from public, anon, authenticated;
drop trigger if exists tasks_notify on public.tasks;
create trigger tasks_notify after insert or update of assignee on public.tasks for each row execute function public.task_notify();

-- ---------- status changes (done / in progress), workflow hand-on ----------
create or replace function public.set_task_status(p_id uuid, p_status text)
returns void language plpgsql security definer set search_path = public as $$
declare t record; nx record; me uuid := auth.uid(); lbl text;
begin
  if p_status not in ('todo','doing','done') then raise exception 'bad status'; end if;
  select * into t from public.tasks where id = p_id for update;
  if not found then raise exception 'task not found'; end if;
  if not (t.assignee = me or public.has_perm('tasks_assign')) then raise exception 'not allowed'; end if;
  if t.status = 'wait' and not public.has_perm('tasks_assign') then raise exception 'This task starts when the step before it is done'; end if;
  if t.status = p_status then return; end if;
  update public.tasks set status = p_status, updated_at = now(),
    done_at = case when p_status = 'done' then now() end, done_by = case when p_status = 'done' then me end
  where id = p_id;
  lbl := public.order_label(t.order_id);
  insert into public.messages (order_id, task_id, sender, body, kind) values (t.order_id, t.id, me,
    public.pname(me) || case p_status when 'done' then ' marked this done' when 'doing' then ' started this' else ' moved this back to To do' end, 'system');
  if p_status in ('done','doing') and t.created_by is distinct from me then
    perform public.notify(t.created_by, public.pname(me) || case when p_status = 'done' then ' finished ' else ' started ' end || t.title, lbl, t.id, t.order_id, me);
  end if;
  if p_status = 'done' and t.flow_id is not null then
    select * into nx from public.tasks where flow_id = t.flow_id and step = t.step + 1 for update;
    if found and nx.status = 'wait' then
      update public.tasks set status = 'todo', updated_at = now() where id = nx.id;
      insert into public.messages (order_id, task_id, sender, body, kind) values (nx.order_id, nx.id, me,
        public.pname(me) || ' finished ' || t.title || '. ' || coalesce(public.pname(nx.assignee),'The next person') || ' was notified.', 'system');
      perform public.notify(nx.assignee, 'Your turn: ' || nx.title,
        concat_ws(' · ', lbl, coalesce(public.pname(t.assignee),'Someone') || ' finished the step before', nullif(public.due_words(nx.due_date, nx.due_time),'')), nx.id, nx.order_id, me);
    end if;
  end if;
end $$;
revoke execute on function public.set_task_status(uuid, text) from public, anon;
grant execute on function public.set_task_status(uuid, text) to authenticated;

-- ---------- workflows: hand out all steps at once ----------
create or replace function public.make_workflow(p_order uuid, p_name text, p_steps jsonb, p_by uuid)
returns uuid language plpgsql security definer set search_path = public as $$
declare fid uuid := gen_random_uuid(); s jsonb; i int := 0; n int := jsonb_array_length(p_steps); d date := current_date;
begin
  if n = 0 then raise exception 'workflow has no steps'; end if;
  for s in select * from jsonb_array_elements(p_steps) loop
    i := i + 1;
    d := d + greatest(0, coalesce((s->>'days')::int, 1));
    insert into public.tasks (order_id, title, assignee, created_by, due_date, status, flow_id, flow_name, step, steps)
    values (p_order, coalesce(nullif(s->>'title',''), 'Step ' || i), nullif(s->>'assignee','')::uuid, p_by, d,
            case when i = 1 then 'todo' else 'wait' end, fid, coalesce(p_name,''), i, n);
  end loop;
  return fid;
end $$;
revoke execute on function public.make_workflow(uuid, text, jsonb, uuid) from public, anon, authenticated;

create or replace function public.start_workflow(p_order uuid, p_name text, p_steps jsonb)
returns uuid language plpgsql security definer set search_path = public as $$
begin
  if not public.has_perm('tasks_assign') then raise exception 'not allowed'; end if;
  return public.make_workflow(p_order, p_name, p_steps, auth.uid());
end $$;
revoke execute on function public.start_workflow(uuid, text, jsonb) from public, anon;
grant execute on function public.start_workflow(uuid, text, jsonb) to authenticated;

-- New Shopify orders can start a workflow by themselves (switch on the Workflows page)
create or replace function public.auto_workflow()
returns trigger language plpgsql security definer set search_path = public as $$
declare w record;
begin
  if new.source is distinct from 'shopify' then return new; end if;
  select * into w from public.workflows where auto_shopify order by created_at limit 1;
  if found and jsonb_array_length(w.steps) > 0 then perform public.make_workflow(new.id, w.name, w.steps, null); end if;
  return new;
exception when others then return new;
end $$;
revoke execute on function public.auto_workflow() from public, anon, authenticated;
drop trigger if exists orders_auto_workflow on public.orders;
create trigger orders_auto_workflow after insert on public.orders for each row execute function public.auto_workflow();

-- ---------- messages -> tell the right people ----------
create or replace function public.message_notify()
returns trigger language plpgsql security definer set search_path = public as $$
declare t record; lbl text := public.order_label(new.order_id); who text := public.pname(new.sender); u uuid; title text;
begin
  if new.kind = 'system' then return new; end if;
  if new.task_id is not null then
    select * into t from public.tasks where id = new.task_id;
    u := coalesce(new.recipient, case when new.sender = t.assignee then t.created_by else t.assignee end);
    title := case when new.kind = 'followup' then who || ' followed up: “' || left(new.body, 80) || '”'
                  else who || ': “' || left(new.body, 80) || '”' end;
    perform public.notify(u, title, t.title || ' · ' || lbl, new.task_id, new.order_id, new.sender);
  elsif new.recipient is not null then
    perform public.notify(new.recipient, who || ': “' || left(new.body, 80) || '”', lbl, null, new.order_id, new.sender);
  else
    for u in select distinct x from (
        select assignee x from public.tasks where order_id = new.order_id
        union select created_by from public.tasks where order_id = new.order_id
        union select assignee from public.orders where id = new.order_id) s where x is not null loop
      perform public.notify(u, who || ': “' || left(new.body, 80) || '”', lbl, null, new.order_id, new.sender);
    end loop;
    if not exists (select 1 from public.tasks where order_id = new.order_id)
       and not exists (select 1 from public.orders where id = new.order_id and assignee is not null) then
      for u in select id from public.profiles where role in ('worker','admin') loop
        perform public.notify(u, who || ': “' || left(new.body, 80) || '”', lbl, null, new.order_id, new.sender);
      end loop;
    end if;
  end if;
  return new;
end $$;
revoke execute on function public.message_notify() from public, anon, authenticated;
drop trigger if exists messages_notify on public.messages;
create trigger messages_notify after insert on public.messages for each row execute function public.message_notify();

-- ---------- "Remind again if no reply" ----------
create or replace function public.send_reminders()
returns int language plpgsql security definer set search_path = public as $$
declare m record; t record; n int := 0;
begin
  for m in select * from public.messages where kind = 'followup' and not reminded and remind_at <= now() for update skip locked loop
    update public.messages set reminded = true where id = m.id;
    select * into t from public.tasks where id = m.task_id;
    continue when t.id is null or t.status = 'done';
    continue when exists (select 1 from public.messages r where r.task_id = m.task_id and r.created_at > m.created_at
                          and r.kind <> 'system' and r.sender = coalesce(m.recipient, t.assignee));
    perform public.notify(coalesce(m.recipient, t.assignee), 'Reminder from ' || public.pname(m.sender) || ': “' || left(m.body, 80) || '”',
      t.title || ' · ' || public.order_label(t.order_id), t.id, t.order_id, m.sender);
    n := n + 1;
  end loop;
  return n;
end $$;
revoke execute on function public.send_reminders() from public, anon, authenticated;

-- ---------- every notification also goes to the person's phone ----------
create or replace function public.push_notification()
returns trigger language plpgsql security definer set search_path = public as $$
declare s text;
begin
  select decrypted_secret into s from vault.decrypted_secrets where name = 'order_push_hook';
  if s is null then return new; end if;
  perform net.http_post(
    url := 'https://evjigbzcwytqssrtdfup.supabase.co/functions/v1/notify-new-order',
    headers := jsonb_build_object('Content-Type','application/json','x-hook-secret', s),
    body := jsonb_build_object('type','note','record', jsonb_build_object('id', new.id, 'user_id', new.user_id,
      'title', new.title, 'body', new.body, 'task_id', new.task_id, 'order_id', new.order_id)),
    timeout_milliseconds := 8000);
  return new;
exception when others then return new;
end $$;
revoke execute on function public.push_notification() from public, anon, authenticated;
drop trigger if exists notifications_push on public.notifications;
create trigger notifications_push after insert on public.notifications for each row execute function public.push_notification();

-- Reminders run every 15 minutes
create extension if not exists pg_cron;
do $$ begin
  if exists (select 1 from cron.job where jobname = 'order-desk-reminders') then perform cron.unschedule('order-desk-reminders'); end if;
  perform cron.schedule('order-desk-reminders', '*/15 * * * *', 'select public.send_reminders()');
end $$;

-- A ready-made workflow to start from (edit names and people on the Workflows page)
insert into public.workflows (name, steps)
select 'Varsity jacket production', '[{"title":"Cut leather and wool","assignee":null,"days":1},{"title":"Stitch sleeves to body","assignee":null,"days":1},{"title":"Chenille patches and embroidery","assignee":null,"days":1},{"title":"Quality check and photos","assignee":null,"days":1},{"title":"Pack and ship","assignee":null,"days":1}]'::jsonb
where not exists (select 1 from public.workflows);


-- =============================================================
-- 11. Access switch: Edit or delete bills
-- =============================================================
-- New access switch: "Edit or delete bills" (bills_edit). Admins always have it.
alter table public.profiles alter column perms set default
  '{"orders_add":true,"orders_edit":true,"orders_delete":false,"money_view":false,"money_edit":false,"bills_edit":false,"tasks_assign":false}'::jsonb;

do $$
declare t text;
begin
  foreach t in array array['vendors','bills','payments'] loop
    execute format('drop policy if exists "money read" on public.%I', t);
    execute format('create policy "money read" on public.%I for select to authenticated using (public.has_perm(''money_view'') or public.has_perm(''money_edit'') or public.has_perm(''bills_edit''))', t);
  end loop;
end $$;

drop policy if exists "money change" on public.bills;
create policy "money change" on public.bills for update to authenticated
  using (public.has_perm('bills_edit')) with check (public.has_perm('bills_edit'));
drop policy if exists "money remove" on public.bills;
create policy "money remove" on public.bills for delete to authenticated using (public.has_perm('bills_edit'));

create or replace function public.save_bill(
  p_id uuid, p_vendor uuid, p_bill_no text, p_bill_date date, p_due_date date, p_amount numeric,
  p_orders text default '', p_note text default '', p_photos jsonb default null)
returns uuid language plpgsql security definer set search_path = public as $$
declare b record; bid uuid;
begin
  if p_id is null and not public.has_perm('money_edit') then raise exception 'not allowed'; end if;
  if p_id is not null and not public.has_perm('bills_edit') then raise exception 'not allowed to edit bills'; end if;
  if p_amount is null or p_amount < 0 then raise exception 'amount must be zero or more'; end if;
  if p_id is null then
    insert into public.bills (vendor_id, bill_no, bill_date, due_date, amount, orders, note, photos)
    values (p_vendor, coalesce(p_bill_no,''), coalesce(p_bill_date, current_date), p_due_date, p_amount,
            coalesce(p_orders,''), coalesce(p_note,''), coalesce(p_photos,'[]'::jsonb))
    returning id into bid;
    perform public.settle_vendor(p_vendor, bid);
    return bid;
  end if;
  select * into b from public.bills where id = p_id for update;
  if not found then raise exception 'bill not found'; end if;
  if p_vendor is not null and p_vendor <> b.vendor_id and b.paid > 0 then
    raise exception 'This bill already has payments, so its vendor can''t be changed';
  end if;
  if b.paid > p_amount then perform public.unpay_bill(p_id, b.paid - p_amount); end if;
  update public.bills set vendor_id = coalesce(p_vendor, vendor_id), bill_no = coalesce(p_bill_no,''),
    bill_date = coalesce(p_bill_date, bill_date), due_date = p_due_date, amount = p_amount,
    orders = coalesce(p_orders,''), note = coalesce(p_note,''), photos = coalesce(p_photos, photos), updated_at = now()
  where id = p_id;
  perform public.settle_vendor(coalesce(p_vendor, b.vendor_id), p_id);
  return p_id;
end $$;

create or replace function public.delete_bill(p_id uuid)
returns void language plpgsql security definer set search_path = public as $$
declare v uuid;
begin
  if not public.has_perm('bills_edit') then raise exception 'not allowed to delete bills'; end if;
  select vendor_id into v from public.bills where id = p_id;
  if v is null then return; end if;
  update public.payments set alloc = coalesce((select jsonb_agg(x) from jsonb_array_elements(alloc) x where x->>'bill' <> p_id::text), '[]'::jsonb)
  where alloc @> jsonb_build_array(jsonb_build_object('bill', p_id));
  delete from public.bills where id = p_id;
  perform public.settle_vendor(v);
end $$;


-- =============================================================
-- 12. Admin password reset (also deploy the admin-reset-password Edge Function)
-- =============================================================
-- Admin password reset: lets the server sign a person out of every phone after their password is changed.
-- Only the server (service role) can run it; the app calls the admin-reset-password Edge Function, which checks the caller is an admin.
create or replace function public.revoke_user_sessions(p_user uuid)
returns void language plpgsql security definer set search_path = auth, public as $$
begin
  delete from auth.refresh_tokens where user_id = p_user::text;
  delete from auth.sessions where user_id = p_user;
end $$;
revoke execute on function public.revoke_user_sessions(uuid) from public, anon, authenticated;
grant execute on function public.revoke_user_sessions(uuid) to service_role;

-- Done. Now go back to the setup guide (README) for the next step.
