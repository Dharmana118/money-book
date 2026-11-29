# Money Book

A free daily expense tracker you can install on your phone, with groups for roommates and trips: split bills, chat about them and settle up.

- `index.html`: the website and its **Download the app** button
- `app.html`: the Money Book app
- `privacy.html`: the privacy policy
- `manifest.webmanifest`, `sw.js`, and the icons: what lets the app install, work offline and show notifications
- `supabase.js`: the Supabase browser library (v2.118.0), included so the app works offline
- `api/notify.js`: sends a phone notification to roommates when a split or payment is added (runs on Vercel)
- `supabase/schema.sql` and `supabase/002_groups.sql`: the database setup for groups, splits and messages (both already run on the Supabase project)

Personal entries stay only on each person's phone. Only group data (splits, payments and messages) is stored in Supabase, and each group is visible only to its members.

Vercel environment variables: `SUPABASE_URL`, `SUPABASE_SECRET_KEY`, `VAPID_PUBLIC_KEY`, `VAPID_PRIVATE_KEY`, `VAPID_SUBJECT`.
