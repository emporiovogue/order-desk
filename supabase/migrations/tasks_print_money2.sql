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
