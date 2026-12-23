# Pausa

A guided journal landing page and small store: 90 daily prompts for ten quiet
minutes a day, sold as a PDF soft copy (₹499) or a printed hardcopy shipped
across India (₹1,499).

## Files

- `index.html` — landing page, pricing, order + order-tracking dialogs, free
  sample signup, and an interactive "try a prompt" mini-journal (private to the
  visitor's browser).
- `policies.html` — privacy, refund, shipping and terms.
- `admin.html` — Supabase Auth protected control panel (orders, products,
  content, FAQs, testimonials, subscribers). Keep this URL private; it is
  marked `noindex` and is not linked from the public pages.
- `store.js` — Supabase data layer (public publishable key only; row-level
  security and the `place_order` / `track_orders` RPCs protect the data).
- `supabase-hardening.sql`, then `supabase-hardening-v2.sql` — database hardening / RPC definitions.
- `hero-bg.mp4`, `og-cover.svg` — hero video and social share image.

## Run locally

```sh
python3 -m http.server 4173
# open http://127.0.0.1:4173
```

Any static host works for deployment (GitHub Pages, Netlify, Vercel,
Cloudflare Pages). There is no build step.

## Before taking real orders

1. **Payments:** checkout currently saves the order in Supabase and tells the
   customer you will contact them to confirm payment. To collect payment
   online, connect Razorpay (or another gateway) with a server-side order +
   signature verification step — never put a secret key in this repo or in
   browser code.
2. **Contact details:** replace the placeholder phone number in Supabase
   `site_settings` with a real support number (the site hides the placeholder
   automatically), and confirm the support email.
3. **Digital delivery:** the free-sample form saves emails to `subscribers`;
   sending the sample PDF and the purchased soft copy still needs an email
   step (manual, or automated with a transactional email provider).
4. **Policies:** confirm business address, GST details if applicable, courier
   partner, and dispatch/refund timelines in `policies.html`.
5. **Admin:** make sure only intended admin users exist in Supabase Auth /
   `admin_users`, and keep RLS enabled on every table.
