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
  const out = new Map<string, { all: string[]; variants: Map<string, string> }>();
  if (!ids.size) return out;
  try {
    for (let page = 1; page <= 4 && out.size < ids.size; page++) {
      const ctl = new AbortController(); const t = setTimeout(() => ctl.abort(), 20000);
      const r = await fetch(`${STOREFRONT}/products.json?limit=250&page=${page}`, {
        signal: ctl.signal,
        headers: { "Accept": "application/json", "User-Agent": "Mozilla/5.0 (compatible; OrderDesk/1.0)" },
      });
      clearTimeout(t);
      if (!r.ok) { console.error("storefront feed status", r.status); break; }
      const { products } = await r.json();
      if (!products?.length) break;
      for (const p of products) {
        if (!ids.has(String(p.id))) continue;
        const variants = new Map<string, string>();
        for (const v of p.variants ?? []) if (v.featured_image?.src) variants.set(String(v.id), v.featured_image.src);
        out.set(String(p.id), { all: (p.images ?? []).map((i: any) => i.src).filter(Boolean), variants });
      }
      console.log("storefront feed page", page, "products", products.length, "matched", out.size, "of", ids.size);
      if (products.length < 250) break;
    }
  } catch (e) { console.error("storefront feed failed", (e as any)?.name, (e as any)?.message); }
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
  // Several angles (front, back, sleeves) from the saved copy of the store's product photos
  const per = needImg.length > 1 ? 3 : 5;
  const addProductPhotos = (li: any, p?: { all: string[]; variants: Map<string, string> }) => {
    const urls = [p?.variants.get(String(li.variant_id)), ...(p?.all ?? []), li.image_url].filter(Boolean) as string[];
    const uniq = [...new Set(urls)].slice(0, per);
    uniq.forEach((u, k) => add(u, uniq.length > 1 ? `${li.title} — photo ${k + 1}` : li.title));
    return uniq.length;
  };
  const missing: any[] = [];
  if (needImg.length) {
    const ids = [...new Set(needImg.map((li) => String(li.product_id ?? "")).filter(Boolean))];
    const { data: cat } = ids.length ? await sb.from("product_images").select("product_id, images, variant_images").in("product_id", ids) : { data: [] as any[] };
    const byId = new Map((cat ?? []).map((c: any) => [c.product_id, { all: c.images ?? [], variants: new Map(Object.entries(c.variant_images ?? {})) as Map<string, string> }]));
    for (const li of needImg) if (!addProductPhotos(li, byId.get(String(li.product_id)))) missing.push(li);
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
  const { data: saved, error } = await sb.from("orders")
    .upsert(row, { onConflict: "shopify_id", ignoreDuplicates: true }).select("id");
  if (error) { console.error("insert failed", error.message); return json({ error: error.message }, 500); }

  // A brand-new product not in the saved copy yet: try the storefront in the background
  if (missing.length && saved?.length) {
    const job = (async () => {
      const imgs = await productImages(new Set(missing.map((li) => String(li.product_id ?? "")).filter(Boolean)));
      const before = photos.length;
      for (const li of missing) addProductPhotos(li, imgs.get(String(li.product_id)));
      if (photos.length === before) return;
      const { data: cur } = await sb.from("orders").select("photos").eq("id", saved[0].id).maybeSingle();
      const mine = (cur?.photos ?? []).filter((x: any) => !x.ext);   // keep anything the team uploaded meanwhile
      const { error: upErr } = await sb.from("orders").update({ photos: [...photos, ...mine] }).eq("id", saved[0].id);
      if (upErr) console.error("photo update failed", upErr.message);
    })().catch((e) => console.error("photo lookup failed", e?.message));
    // @ts-ignore EdgeRuntime is provided by Supabase
    if (typeof EdgeRuntime !== "undefined") EdgeRuntime.waitUntil(job); else await job;
  }
  return json({ ok: true, order: o.name, photos: photos.length, more_photos_pending: missing.length > 0 && !!saved?.length });
});
