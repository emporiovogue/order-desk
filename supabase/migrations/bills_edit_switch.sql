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
