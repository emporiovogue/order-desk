// Order Desk: receives Shopify "order created" webhooks from Emporio Vogue
// and adds each order to Order Desk (once — the Shopify id is unique).
// The webhook address carries a private key (?key=...) kept in Supabase Vault.
// Deployed to Supabase as Edge Function "shopify-order" (verify_jwt = false).
import { createClient } from "npm:@supabase/supabase-js@2.119.2";

const STORE_HANDLE = "b3f177-gm";          // admin.shopify.com/store/<handle>
const STOREFRONT = "https://emporiovogue.com";
const BRAND = "Emporio Vogue";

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
const isUrl = (v: unknown) => typeof v === "string" && /^https:\/\/\S+$/i.test(v);

// Product photos from the public storefront feed (best effort, never blocks the order)
async function productImages(ids: Set<string>) {
  const out = new Map<string, { product: string; variants: Map<string, string> }>();
  if (!ids.size) return out;
  try {
    for (let page = 1; page <= 4 && out.size < ids.size; page++) {
      const ctl = new AbortController(); const t = setTimeout(() => ctl.abort(), 3500);
      const r = await fetch(`${STOREFRONT}/products.json?limit=250&page=${page}`, { signal: ctl.signal });
      clearTimeout(t);
      if (!r.ok) break;
      const { products } = await r.json();
      if (!products?.length) break;
      for (const p of products) {
        if (!ids.has(String(p.id))) continue;
        const variants = new Map<string, string>();
        for (const v of p.variants ?? []) if (v.featured_image?.src) variants.set(String(v.id), v.featured_image.src);
        out.set(String(p.id), { product: p.images?.[0]?.src ?? "", variants });
      }
      if (products.length < 250) break;
    }
  } catch { /* photos are optional */ }
  return out;
}

Deno.serve(async (req) => {
  if (req.method !== "POST") return json({ ok: true });
  const sb = createClient(Deno.env.get("SUPABASE_URL")!, serverKey(), { auth: { persistSession: false } });
  const { data: cfg } = await sb.rpc("push_config");
  const params = new URL(req.url).searchParams;
  if (!cfg?.shopify_hook || params.get("key") !== cfg.shopify_hook) return json({ error: "forbidden" }, 403);
  const isImport = params.get("import") === "1";   // bulk import of existing orders: no phone alerts

  let o: any;
  try { o = await req.json(); } catch { return json({ error: "bad body" }, 400); }
  if (!o?.id || !o?.name) return json({ ok: true, skipped: "not an order" });
  // Shopify's "Send test notification" button: confirm the connection, don't add a fake order
  if (req.headers.get("x-shopify-test") === "true" || String(o.id) === "820982911946154508") {
    console.log("Shopify test webhook received", o.name);
    return json({ ok: true, test: true });
  }

  const items: any[] = o.line_items ?? [];
  const props = (li: any) => (li.properties ?? []).filter((p: any) => p?.name && p.value !== "" && p.value != null);
  const product = items.map((li) => {
    const head = `${li.quantity}× ${li.title}${li.variant_title ? ` (${li.variant_title})` : ""}${li.sku ? ` · SKU ${li.sku}` : ""}`;
    const lines = props(li).filter((p: any) => !String(p.name).startsWith("_") && !isUrl(p.value)).map((p: any) => `   ${p.name}: ${p.value}`);
    return [head, ...lines].join("\n");
  }).join("\n");
  const qty = items.reduce((n, li) => n + (Number(li.quantity) || 0), 0);

  // Photos: the customer's own design previews first; otherwise the product photo
  const seen = new Set<string>();
  const photos: any[] = [];
  const add = (url: string, name: string) => {
    url = url.replace(/^http:/, "https:");
    if (!isUrl(url) || seen.has(url)) return; seen.add(url);
    photos.push({ url, name, ext: true, t: Date.now() });
  };
  for (const li of items) for (const p of props(li)) if (isUrl(p.value) && /preview|design|image|photo|mockup/i.test(p.name)) add(p.value, `${li.title} — ${p.name}`);
  const needImg = items.filter((li) => !props(li).some((p: any) => isUrl(p.value)));
  if (needImg.length) {
    const imgs = await productImages(new Set(needImg.map((li) => String(li.product_id ?? "")).filter(Boolean)));
    for (const li of needImg) {
      const p = imgs.get(String(li.product_id));
      const url = p?.variants.get(String(li.variant_id)) || p?.product || li.image_url || "";
      if (url) add(url, li.title);
    }
  }

  const ship = o.shipping_address ?? {};
  const cust = ship.name || [o.customer?.first_name, o.customer?.last_name].filter(Boolean).join(" ") || "Shopify customer";
  const extra = (o.note_attributes ?? []).filter((a: any) => a?.name && !String(a.name).startsWith("_")).map((a: any) => `${a.name}: ${a.value}`);
  const where = [ship.city, ship.province, ship.country_code].filter(Boolean).join(", ");
  const notes = [
    o.note ? `Customer note: ${o.note}` : "",
    ...extra,
    where ? `Ships to: ${where}` : "",
    o.total_price ? `Order total: ${o.total_price} ${o.currency ?? ""}`.trim() : "",
  ].filter(Boolean).join("\n");
  const now = new Date().toISOString();
  const created = o.created_at ? new Date(o.created_at).toISOString() : now;

  const row = {
    order_no: o.name, customer: cust, brand: BRAND, channel: "Shopify", product, qty: qty ? String(qty) : "",
    notes, priority: "Normal", stage: "new", stage_at: created, created_at: created, updated_at: now,
    source: isImport ? "import" : "shopify", shopify_id: String(o.id), photos,
    links: [{ url: `https://admin.shopify.com/store/${STORE_HANDLE}/orders/${o.id}`, label: "Open this order in Shopify", t: Date.now() }],
    log: [{ t: Date.now(), by: null, m: isImport ? "Imported from Shopify" : "Received from Shopify" }],
  };
  const { error } = await sb.from("orders").upsert(row, { onConflict: "shopify_id", ignoreDuplicates: true });
  if (error) { console.error("insert failed", error.message); return json({ error: error.message }, 500); }
  return json({ ok: true, order: o.name, photos: photos.length });
});
