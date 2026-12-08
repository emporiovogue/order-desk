// =============================================================
//  ORDER DESK — connection settings
//  Paste your two Supabase values below (Supabase → Project Settings → API Keys).
//  These two values are safe to put on GitHub: the database only lets in
//  people who are logged in AND approved by you.
// =============================================================
window.ORDER_DESK_CONFIG = {
  // Project URL, looks like https://abcdefghijkl.supabase.co
  SUPABASE_URL: "https://evjigbzcwytqssrtdfup.supabase.co",

  // Publishable key (starts with sb_publishable_) or the older "anon public" key
  SUPABASE_KEY: "sb_publishable_XoCrK1EcRej2xCAq2m1ZAA_uBt_EWSQ",

  // Team members log in with a simple username like "ali".
  // Behind the scenes it becomes ali@squarfit.com. No email is ever sent to it.
  USERNAME_DOMAIN: "squarfit.com",

  // Public key for phone notifications (safe to share; the private half stays in Supabase Vault)
  VAPID_PUBLIC_KEY: "BMQpzHiuDOPoa9obKcgtd2QXfNvsVj1szJ928nVUZBWYqOJwxO1Ew8FwSwfWczers-QUk2niRn3re-lkSkhIxdw"
};
