// Order Desk phone notifications.
//  - New order: every approved team member except the person who added it
//    (database trigger `orders_notify_new`).
//  - Tasks and messages: one person (database trigger `notifications_push`,
//    body {type:"note", record:{user_id, title, body, task_id, order_id}}).
// Both triggers sign each call with a shared secret kept in Supabase Vault.
// Deployed to Supabase as Edge Function "notify-new-order" (verify_jwt = false).
import webpush from "npm:web-push@3.6.7";
import { createClient } from "npm:@supabase/supabase-js@2.119.2";

function serverKey(): string {
  const k = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY");
  if (k) return k;
  try {
    const all = JSON.parse(Deno.env.get("SUPABASE_SECRET_KEYS") ?? "{}");
    return all.default ?? Object.values(all)[0] ?? "";
  } catch { return ""; }
}

const json = (b: unknown, status = 200) =>
  new Response(JSON.stringify(b), { status, headers: { "Content-Type": "application/json" } });

Deno.serve(async (req) => {
  if (req.method !== "POST") return json({ error: "method" }, 405);
  const sb = createClient(Deno.env.get("SUPABASE_URL")!, serverKey(), { auth: { persistSession: false } });

  const { data: cfg, error: cfgErr } = await sb.rpc("push_config");
  if (cfgErr || !cfg?.order_push_hook) return json({ error: "config", detail: cfgErr?.message }, 500);
  if (req.headers.get("x-hook-secret") !== cfg.order_push_hook) return json({ error: "forbidden" }, 403);

  let body: any = {};
  try { body = await req.json(); } catch { /* empty */ }
  webpush.setVapidDetails("mailto:contact@emporiovogue.com", cfg.vapid_public, cfg.vapid_private);

  const send = async (subs: any[], payload: string) => {
    let sent = 0, removed = 0, failed = 0;
    await Promise.all(subs.map(async (s: any) => {
      try {
        await webpush.sendNotification(s.sub, payload, { TTL: 86400, urgency: "high" });
        sent++;
      } catch (e: any) {
        if (e?.statusCode === 404 || e?.statusCode === 410) {
          await sb.from("push_subs").delete().eq("endpoint", s.endpoint);
          removed++;
        } else {
          failed++;
          console.error("push failed", e?.statusCode, e?.body ?? e?.message);
        }
      }
    }));
    return json({ sent, removed, failed, devices: subs.length });
  };

  if (body.type === "note") {
    const n = body.record ?? {};
    if (!n.user_id) return json({ error: "no user" }, 400);
    const { data: subs } = await sb.from("push_subs").select("endpoint, sub").eq("user_id", n.user_id);
    if (!subs?.length) return json({ sent: 0, devices: 0 });
    return send(subs, JSON.stringify({
      title: n.title || "Order Desk",
      body: n.body || "",
      url: n.task_id ? `./#task-${n.task_id}` : n.order_id ? `./#order-${n.order_id}` : "./",
      tag: n.task_id ? `task-${n.task_id}` : `note-${n.id}`,
    }));
  }

  const r = body.record ?? {};
  if (!r.id) return json({ error: "no record" }, 400);

  const [{ data: who }, { data: members }] = await Promise.all([
    r.created_by ? sb.from("profiles").select("name").eq("id", r.created_by).maybeSingle() : Promise.resolve({ data: null }),
    sb.from("profiles").select("id").in("role", ["worker", "admin"]),
  ]);
  const ids = (members ?? []).map((m: any) => m.id).filter((id: string) => body.test || id !== r.created_by);
  if (!ids.length) return json({ sent: 0, devices: 0 });

  const { data: subs } = await sb.from("push_subs").select("endpoint, sub").in("user_id", ids);
  const detail = [r.customer, r.brand].filter(Boolean).join(" · ");
  return send(subs ?? [], JSON.stringify({
    title: `New ${r.source === "shopify" ? "Shopify " : ""}order ${r.order_no ?? ""}`.trim(),
    body: [detail, who?.name ? `Added by ${who.name}` : ""].filter(Boolean).join(" — ") || "Tap to open it.",
    url: `./#order-${r.id}`,
    tag: `order-${r.id}`,
  }));
});
