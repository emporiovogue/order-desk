// Order Desk: an admin sets a new password for a team member.
// Nobody can read an existing password (they are stored hashed); an admin can only set a new one.
// Deployed to Supabase as Edge Function "admin-reset-password" (verify_jwt = false; the caller's
// sign-in token is checked here and the caller must be an admin).
import { createClient } from "npm:@supabase/supabase-js@2.119.2";

function serverKey(): string {
  const k = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY");
  if (k) return k;
  try {
    const all = JSON.parse(Deno.env.get("SUPABASE_SECRET_KEYS") ?? "{}");
    return all.default ?? Object.values(all)[0] ?? "";
  } catch { return ""; }
}
const cors = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
};
const json = (b: unknown, status = 200) =>
  new Response(JSON.stringify(b), { status, headers: { ...cors, "Content-Type": "application/json" } });

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: cors });
  if (req.method !== "POST") return json({ error: "Method not allowed" }, 405);
  const sb = createClient(Deno.env.get("SUPABASE_URL")!, serverKey(), { auth: { persistSession: false } });

  const token = (req.headers.get("authorization") ?? "").replace(/^Bearer\s+/i, "");
  if (!token) return json({ error: "Please sign in again." }, 401);
  const { data: who, error: whoErr } = await sb.auth.getUser(token);
  if (whoErr || !who?.user) return json({ error: "Please sign in again." }, 401);
  const { data: me } = await sb.from("profiles").select("role").eq("id", who.user.id).maybeSingle();
  if (me?.role !== "admin") return json({ error: "Only an admin can reset passwords." }, 403);

  let body: any = {};
  try { body = await req.json(); } catch { /* empty */ }
  const uid = String(body.user_id ?? ""), pw = String(body.password ?? "");
  if (!/^[0-9a-f-]{36}$/i.test(uid)) return json({ error: "Choose a team member." }, 400);
  if (pw.length < 6) return json({ error: "The password needs at least 6 characters." }, 400);
  if (pw.length > 72) return json({ error: "That password is too long." }, 400);

  const { data: target } = await sb.from("profiles").select("id, name").eq("id", uid).maybeSingle();
  if (!target) return json({ error: "That team member was not found." }, 404);

  const { data: upd, error } = await sb.auth.admin.updateUserById(uid, { password: pw });
  if (error) return json({ error: /weak|short|pwned|leaked/i.test(error.message) ? "That password is too easy to guess. Try a longer one." : error.message }, 400);

  let signedOut = false;
  if (body.signout && uid !== who.user.id) {
    const { error: e2 } = await sb.rpc("revoke_user_sessions", { p_user: uid });
    signedOut = !e2;
    if (e2) console.error("revoke failed", e2.message);
  }
  const email = upd?.user?.email ?? "";
  return json({ ok: true, username: email.split("@")[0], signedOut });
});
