# Order Desk: setup guide

Order Desk is your team's order tracker. It holds order photos, design files, production stages and shipping tracking. Your team installs it on their phones like an app. Everyone logs in with a username and password, and every change shows on every phone within a second.

**What you need:** about 30 to 45 minutes on a computer, a free **Supabase** account (the database) and a free **GitHub** account (which puts the app online).

> **Already done for you:** the database is set up in your Supabase project (`evjigbzcwytqssrtdfup`), and `config.js` already has its URL and key filled in.
> **What's left:** Part 1 **step 5 only** (turn off "Confirm email"), then Parts 3, 4 and 5.

---

## Part 1: Create the database (Supabase)

1. Go to **supabase.com** and click **Start your project**. Sign up with your email or GitHub.
2. Click **New project**.
   - Name: `order-desk`
   - Database password: click **Generate a password** and save it somewhere safe.
   - Region: pick the one closest to your team (for Pakistan, choose a Middle East or Asia region such as Mumbai or Singapore).
   - Click **Create new project** and wait about 2 minutes.
3. In the left menu, open **SQL Editor**, then click **New query**.
4. Open the file `supabase-setup.sql` from this folder in Notepad, copy **everything**, paste it into the editor, and click **Run**. It should say *Success. No rows returned*.
5. In the left menu, open **Authentication**, then **Sign In / Providers** (on some screens it's called Providers or Settings), then **Email**:
   - Turn **OFF** "Confirm email". Your team logs in with usernames, so no confirmation emails can be sent.
   - Leave "Enable Email provider" **ON**, then click **Save**.
6. Get your two connection values. Click **Connect** at the top of the project, or go to **Project Settings → API Keys / Data API**, and copy:
   - the **Project URL**, which looks like `https://abcdefghijkl.supabase.co`
   - the **Publishable key**, which starts with `sb_publishable_`. If you only see an "anon public" key, use that one.

## Part 2: Connect the app to the database

1. Open `config.js` from this folder in Notepad.
2. Replace `https://YOUR-PROJECT.supabase.co` with your Project URL.
3. Replace `YOUR-PUBLISHABLE-KEY` with your Publishable key.
4. Save the file. Keep the quote marks `"` around both values.

> Is it safe to put these on GitHub? Yes. The publishable key is designed to be public. The database lets nobody in unless they are logged in **and** you have approved them. Never paste the **secret** or **service_role** key anywhere.

## Part 3: Put the app online (GitHub)

1. Go to **github.com** and sign up (free).
2. Click the **+** at the top right, then **New repository**.
   - Repository name: `order-desk`
   - Choose **Public**. Free GitHub Pages needs it, and your order data is **not** in here. It stays in Supabase behind the login.
   - Click **Create repository**.
3. On the next page, click the link **uploading an existing file**.
4. Drag **all the files and the `icons` folder** from this folder into the upload box: `index.html`, `config.js`, `manifest.webmanifest`, `sw.js`, `icons`, `supabase-setup.sql`, `README.md`. Then click **Commit changes**.
5. Go to the repository's **Settings → Pages**.
   - Under *Build and deployment*, set Source to **Deploy from a branch**, Branch to **main**, folder **/ (root)**, then click **Save**.
6. Wait 1 to 2 minutes and refresh the page. Your app link appears at the top, for example:
   **`https://YOUR-GITHUB-NAME.github.io/order-desk/`**

## Part 4: First login (you become admin)

1. Open your app link.
2. Tap **Create account**, then enter your name, a username (for example `shan`) and a password.
3. **The first account ever created becomes the Admin automatically**, so do this before you send the link to anyone.

## Part 5: Add your team

1. Send your team the app link on WhatsApp.
2. Each person opens it, taps **Create account**, and picks a username and password.
3. They see "waiting for approval". Open **Team & access** (sidebar, or Menu → Team and access on a phone). People waiting appear at the top, highlighted. Change them to **Team member**.
4. Their screen opens by itself.
5. Under each team member, tick what they're allowed to do. Changes apply on their phone straight away.

| Switch | What it allows |
|---|---|
| Add orders | Quick Add, new orders |
| Edit orders and move stages | Change details, upload photos and files, move stages, add tracking |
| Delete orders | Delete an order and its files |
| Assign tasks to others | Give tasks to anyone, start workflows, follow up, edit workflows |
| See money | Dues & payments, Bills and Vendors pages (read only) |
| Manage money | Add vendors and bills, record and undo payments |
| Edit or delete bills | Change any bill (amount, dates, number) or delete it |

New team members start with Add orders and Edit orders on, and no money access. Admins can do everything. To take away someone's access, set them back to **Waiting (no access)**.

## Install on phones

- **Android (Chrome):** open the link, then tap **Menu → Install app on this phone**, or use the browser's ⋮ menu → **Install app / Add to Home screen**.
- **iPhone (Safari):** open the link, tap the **Share** button, then **Add to Home Screen**.

The app gets its own icon and opens full screen like a normal app.

---

## How the team uses it

- **+ New order:** order number, customer, brand, channel, product and specs, quantity, due date, priority, and who it's assigned to.
- Tap an order to:
  - add photos with **Take photo** (uses the camera) or **Choose photos**
  - upload **design files** of any type up to 50 MB (AI, PSD, PDF, CDR, DST and so on), or paste a Google Drive link
  - move it to the next stage, add the carrier and tracking number, and write notes
- The **→** button on a card moves an order to its next stage in one tap.
- **Mine** shows the orders assigned to you. **Overdue** shows late orders.
- Every change is recorded in the order's **Activity**, with who did it and when.

**What only the Admin can do:** delete orders, change stages and brands (**Menu → Stages and brands**), and approve team members.

## Notifications

When anyone adds an order, everyone else on the team gets a notification.

- **In the app:** the 🔔 bell at the top shows a count of new orders. Tap it to see the list, then tap an order to open it.
- **On the phone, even when the app is closed:** each person taps the bell, then **Turn on** (once per phone or computer).
  - **Android / computer (Chrome, Edge):** works straight away.
  - **iPhone:** first add the app to the Home Screen (Share → Add to Home Screen), open it from there, then tap the bell → **Turn on**. iPhone only allows notifications for apps on the Home Screen.
- Signing out stops notifications on that device.

## Shopify orders (Emporio Vogue)

New orders from emporiovogue.com arrive in Order Desk automatically (stage **New order**, channel Shopify), with the customer, every product and size, the custom-jacket design details and preview photos, ship-to city and order total, plus a link back to the order in Shopify. Everyone gets a "New Shopify order" notification. The same order is never added twice.

The connection is a Shopify webhook: Shopify admin → Settings → Notifications → Webhooks → **Order creation**, JSON, pointing at the `shopify-order` function address (with its private `key`). Order Desk only reads from Shopify; fulfil orders in Shopify as usual.

**Order photos:** custom "Design Your Own" orders show the customer's front and back design previews. Stock jackets show up to 5 product photos (front, back, sleeves). The database keeps a copy of the store's product photos and refreshes it every 6 hours, so new products are picked up automatically.

## Passwords

Nobody can see a password, not even an admin. If someone forgets theirs:

1. Open **Team & access** and tap **Reset password** under their name.
2. Type a new password or tap **Make one for me**, then **Set new password**.
3. Send them the username and new password with **Send on WhatsApp** or **Copy**. They can sign in straight away.

Keep **Sign them out on all phones** ticked if a phone is lost or someone else may know the old password. Only admins can reset passwords (checked by the `admin-reset-password` Edge Function). The sign-in screen's "Forgot your password?" tells people to ask their admin.

## Vendors, bills and dues

The **Money** section (Dues & payments, Bills, Vendors) tracks what you owe your suppliers.

- **Add a vendor** once (name, what they supply, WhatsApp number, payment terms).
- **Add a bill** when stock arrives: amount, bill and due date, the orders it's for, and a photo of the paper bill.
- **Record payment** (cash, bank transfer, JazzCash, Easypaisa or cheque) with a receipt photo. It pays the oldest unpaid bills first, or the bill you choose. Anything extra is kept as an advance with that vendor and pays their next bill automatically. Example: a Rs 20,000 bill paid with Rs 25,000 leaves Rs 5,000 advance.
- **Edit or delete any bill**, even a paid one. If a bill goes below what's already paid, the extra money pays the vendor's other unpaid bills first, then becomes advance.
- **Remove a vendor**: one with no bills is deleted; one with history is hidden from the list (history stays in the ledger and reports) and can be restored.
- **Dues & payments** shows total due, overdue, due this week and paid this month. Overdue bills are counted on the sidebar.
- Each vendor has a ledger with a running balance and a WhatsApp button. A payment entered by mistake can be undone there.

Only admins and team members with the money switches can see or change any of this, and the database enforces it as well.

## Tasks and follow-ups

- **Assign task** (Tasks page, or inside an order): what needs doing, which order, who, when, Normal or Urgent, and a note. The person gets a phone notification.
- Each task has its own message thread. Quick buttons send "Any update on this?" and similar; **Remind again if no reply** sends a second notification after 2 hours or the next morning if they haven't answered.
- The person taps the circle (or To do / In progress / Done) and whoever gave the task is told.
- **Workflows** hand out an order's jobs as steps (cutting → stitching → patches → quality check → packing). Only the first person is notified; each next person gets "Your turn" when the step before is ticked done. Edit the steps and usual people on the Workflows page. One workflow can start by itself for every new Shopify order.
- Every order has a **Messages** box: write to one person or everyone working on it.
- Everyone sees all tasks; only admins and people with "Assign tasks to others" can give tasks to others (anyone can add a task for themselves).

## Printing

- **Job card** (inside an order: Print job card): one A4 page with order date, ship-by date, shipped date, photos, customer and ship-to, every item detail, notes and sign-off boxes for each stage.
- **Order sheets** (Orders: Print): job cards or a compact list, for the orders on screen, picked orders, or by order date, ship-by date or date shipped.
- **Vendor bills** (Bills: Print bills): date-wise by bill date or due date, with day totals, payments and advance. **Vendor statement** (a vendor's page: Print statement) with opening and closing balance.
- Every print view has **Print** and **Save as PDF**. Save as PDF makes a real PDF file: on a computer it downloads; on a phone tap **Share or print PDF** to send it on WhatsApp, save it to Files, or print it. (On an iPhone with the app on the home screen, use Save as PDF and choose Print from the share menu.)

## Good to know

- **Free plan pause:** Supabase pauses free projects after about a week with **no use at all**. If your team uses the app daily, this won't happen. If it ever pauses, log in to supabase.com, open the project, and click **Resume project**. Your data is kept. To remove the pause completely, upgrade the project to the Pro plan.
- **Storage:** the free plan has limited file storage. Photos are shrunk automatically to save space. Check usage in Supabase under **Project Settings → Usage**, and upgrade when needed.
- **Backups:** the free plan has no automatic backups. To keep a copy, export the orders table from Supabase: open **Table Editor → orders**, then **Export → CSV**.
- **Making changes later:** edit a file on GitHub (open it, click the ✏️ pencil, then **Commit changes**). Phones get the update the next time the app is opened.
- **Logins** look like usernames, but behind the scenes `ali` becomes `ali@squarfit.com`. No email is ever sent. To change that domain, edit `USERNAME_DOMAIN` in `config.js` **before** your team signs up.
