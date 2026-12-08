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
