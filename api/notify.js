// Money Book · sends a phone notification to roommates when a split or payment is added.
// Runs on Vercel. Needs these environment variables:
//   SUPABASE_URL, SUPABASE_SECRET_KEY (or SUPABASE_SERVICE_ROLE_KEY), VAPID_PUBLIC_KEY, VAPID_PRIVATE_KEY, VAPID_SUBJECT
const webpush = require('web-push');

const SB = (process.env.SUPABASE_URL || '').replace(/\/$/, '');
const KEY = process.env.SUPABASE_SECRET_KEY || process.env.SUPABASE_SERVICE_ROLE_KEY || '';
const UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;
let vapidReady = false;

function setVapid() {
  if (vapidReady) return;
  webpush.setVapidDetails(process.env.VAPID_SUBJECT || 'mailto:moneybook@example.com', process.env.VAPID_PUBLIC_KEY, process.env.VAPID_PRIVATE_KEY);
  vapidReady = true;
}

async function rest(path, opts = {}) {
  const r = await fetch(`${SB}/rest/v1/${path}`, {
    ...opts,
    headers: { apikey: KEY, ...(KEY.startsWith('sb_') ? {} : { Authorization: `Bearer ${KEY}` }), 'Content-Type': 'application/json', Prefer: 'return=representation', ...(opts.headers || {}) }
  });
  if (!r.ok) throw new Error(`db ${r.status}`);
  const t = await r.text();
  return t ? JSON.parse(t) : null;
}

const rupees = n => '₹' + Number(n).toLocaleString('en-IN', { maximumFractionDigits: 2 });

module.exports = async (req, res) => {
  res.setHeader('Access-Control-Allow-Origin', '*');
  res.setHeader('Access-Control-Allow-Headers', 'authorization, content-type');
  res.setHeader('Access-Control-Allow-Methods', 'POST, OPTIONS');
  if (req.method === 'OPTIONS') return res.status(204).end();
  if (req.method !== 'POST') return res.status(405).json({ error: 'POST only' });
  if (!SB || !KEY || !process.env.VAPID_PRIVATE_KEY) return res.status(503).json({ error: 'server not configured' });

  try {
    const body = typeof req.body === 'string' ? JSON.parse(req.body || '{}') : (req.body || {});
    const { kind, id } = body;
    if (!['split', 'settle'].includes(kind) || !UUID.test(id || '')) return res.status(400).json({ error: 'bad request' });

    // Who is asking?
    const token = (req.headers.authorization || '').replace(/^Bearer\s+/i, '');
    if (!token) return res.status(401).json({ error: 'sign in first' });
    const ur = await fetch(`${SB}/auth/v1/user`, { headers: { apikey: KEY, Authorization: `Bearer ${token}` } });
    if (!ur.ok) return res.status(401).json({ error: 'sign in first' });
    const user = await ur.json();

    const table = kind === 'split' ? 'splits' : 'settlements';
    const [row] = await rest(`${table}?id=eq.${id}&select=*`);
    if (!row) return res.status(404).json({ error: 'not found' });
    const members = await rest(`members?group_id=eq.${row.group_id}&select=id,name,user_id`);
    const byId = Object.fromEntries(members.map(m => [m.id, m]));
    const creator = byId[row.created_by];
    if (!creator || creator.user_id !== user.id) return res.status(403).json({ error: 'not yours' });
    if (row.notified_at || row.deleted) return res.status(200).json({ sent: 0, skipped: true });

    // Build one message per recipient
    const msgs = new Map();
    if (kind === 'split') {
      const shares = row.shares || {};
      const ids = new Set([...Object.keys(shares), row.paid_by]);
      ids.delete(row.created_by);
      const payer = byId[row.paid_by] ? byId[row.paid_by].name : 'someone';
      for (const mid of ids) {
        if (!byId[mid]) continue;
        const share = Number(shares[mid] || 0);
        const line = mid === row.paid_by
          ? `You paid ${rupees(row.amount)}` + (share ? ` · your share ${rupees(share)}` : '')
          : `Your share ${rupees(share)} · paid by ${payer}`;
        msgs.set(mid, { title: `${creator.name} added ${row.title} · ${rupees(row.amount)}`, body: line });
      }
    } else {
      const from = byId[row.from_member], to = byId[row.to_member];
      for (const mid of [row.from_member, row.to_member]) {
        if (mid === row.created_by || !byId[mid]) continue;
        const text = mid === row.to_member ? `${from ? from.name : 'Someone'} paid you ${rupees(row.amount)}` : `${creator.name} recorded that you paid ${to ? to.name : 'someone'} ${rupees(row.amount)}`;
        msgs.set(mid, { title: 'Payment recorded', body: text });
      }
    }

    let sent = 0, failed = 0;
    if (msgs.size) {
      setVapid();
      const subs = await rest(`push_subs?member_id=in.(${[...msgs.keys()].join(',')})&select=endpoint,member_id,p256dh,auth`);
      await Promise.all(subs.map(async s => {
        const m = msgs.get(s.member_id);
        const payload = JSON.stringify({ ...m, tag: `${kind}-${id}`, view: 'splits' });
        try {
          await webpush.sendNotification({ endpoint: s.endpoint, keys: { p256dh: s.p256dh, auth: s.auth } }, payload, { TTL: 86400 });
          sent++;
        } catch (e) {
          failed++;
          if (e && (e.statusCode === 404 || e.statusCode === 410)) {
            await rest(`push_subs?endpoint=eq.${encodeURIComponent(s.endpoint)}`, { method: 'DELETE' }).catch(() => {});
          }
        }
      }));
    }
    await rest(`${table}?id=eq.${id}`, { method: 'PATCH', body: JSON.stringify({ notified_at: new Date().toISOString() }) });
    return res.status(200).json({ sent, failed, people: msgs.size });
  } catch (e) {
    return res.status(500).json({ error: 'could not send' });
  }
};
