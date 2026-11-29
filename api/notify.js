// Money Book · sends phone notifications to group members.
// Kinds: split, settle, message (also replies on a split), remind.
// Runs on Vercel. Environment variables:
//   SUPABASE_URL, SUPABASE_SECRET_KEY (or SUPABASE_SERVICE_ROLE_KEY), VAPID_PUBLIC_KEY, VAPID_PRIVATE_KEY, VAPID_SUBJECT
const webpush = require('web-push');

const SB = (process.env.SUPABASE_URL || '').replace(/\/$/, '');
const KEY = process.env.SUPABASE_SECRET_KEY || process.env.SUPABASE_SERVICE_ROLE_KEY || '';
const UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;
const TABLE = { split: 'splits', settle: 'settlements', message: 'messages', remind: 'splits' };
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
const clip = (s, n) => (s.length > n ? s.slice(0, n - 1) + '…' : s);

module.exports = async (req, res) => {
  res.setHeader('Access-Control-Allow-Origin', '*');
  res.setHeader('Access-Control-Allow-Headers', 'authorization, content-type');
  res.setHeader('Access-Control-Allow-Methods', 'POST, OPTIONS');
  if (req.method === 'OPTIONS') return res.status(204).end();
  if (req.method !== 'POST') return res.status(405).json({ error: 'POST only' });
  if (!SB || !KEY || !process.env.VAPID_PRIVATE_KEY) return res.status(503).json({ error: 'server not configured' });

  try {
    const body = typeof req.body === 'string' ? JSON.parse(req.body || '{}') : (req.body || {});
    const { kind, id, member } = body;
    if (!TABLE[kind] || !UUID.test(id || '') || (kind === 'remind' && !UUID.test(member || ''))) return res.status(400).json({ error: 'bad request' });

    // Who is asking?
    const token = (req.headers.authorization || '').replace(/^Bearer\s+/i, '');
    if (!token) return res.status(401).json({ error: 'sign in first' });
    const ur = await fetch(`${SB}/auth/v1/user`, { headers: { apikey: KEY, Authorization: `Bearer ${token}` } });
    if (!ur.ok) return res.status(401).json({ error: 'sign in first' });
    const user = await ur.json();

    const table = TABLE[kind];
    const [row] = await rest(`${table}?id=eq.${id}&select=*`);
    if (!row) return res.status(404).json({ error: 'not found' });
    const [group] = await rest(`groups?id=eq.${row.group_id}&select=id,name`);
    const members = await rest(`members?group_id=eq.${row.group_id}&select=id,name,muted`);
    const byId = Object.fromEntries(members.map(m => [m.id, m]));
    const mine = await rest(`member_devices?user_id=eq.${user.id}&member_id=in.(${members.map(m => m.id).join(',')})&select=member_id`);
    if (!mine.length) return res.status(403).json({ error: 'not in this group' });
    const meId = mine[0].member_id;

    const authorId = kind === 'message' ? row.member_id : row.created_by;
    if (kind !== 'remind' && authorId !== meId) return res.status(403).json({ error: 'not yours' });
    if (row.deleted) return res.status(200).json({ sent: 0, skipped: 'deleted' });
    if (kind !== 'remind' && row.notified_at) return res.status(200).json({ sent: 0, skipped: 'already' });

    const me = byId[meId];
    const g = group ? group.name : 'your group';
    const msgs = new Map();
    const others = () => members.filter(m => m.id !== meId && !m.muted).map(m => m.id);

    if (kind === 'split') {
      const shares = row.shares || {};
      const ids = new Set([...Object.keys(shares), row.paid_by]);
      ids.delete(meId);
      const payer = byId[row.paid_by] ? byId[row.paid_by].name : 'someone';
      for (const mid of ids) {
        if (!byId[mid] || byId[mid].muted) continue;
        const share = Number(shares[mid] || 0);
        const line = mid === row.paid_by
          ? `You paid ${rupees(row.amount)}` + (share ? ` · your share ${rupees(share)}` : '')
          : `Your share ${rupees(share)} · paid by ${payer}`;
        msgs.set(mid, { title: `${me.name} added ${row.title} · ${rupees(row.amount)}`, body: `${g} · ${line}` });
      }
    } else if (kind === 'settle') {
      const from = byId[row.from_member], to = byId[row.to_member];
      for (const mid of [row.from_member, row.to_member]) {
        if (mid === meId || !byId[mid] || byId[mid].muted) continue;
        const text = mid === row.to_member ? `${from ? from.name : 'Someone'} paid you ${rupees(row.amount)}` : `${me.name} recorded that you paid ${to ? to.name : 'someone'} ${rupees(row.amount)}`;
        msgs.set(mid, { title: 'Payment recorded', body: `${g} · ${text}` });
      }
    } else if (kind === 'message') {
      let title = `${me.name} · ${g}`;
      if (row.split_id) {
        const [s] = await rest(`splits?id=eq.${row.split_id}&select=title`);
        title = `${me.name} replied on ${s ? s.title : 'a split'} · ${g}`;
      }
      for (const mid of others()) msgs.set(mid, { title, body: clip(row.body, 180) });
    } else if (kind === 'remind') {
      if (!byId[member] || member === meId) return res.status(400).json({ error: 'bad request' });
      const last = (row.reminded || {})[member];
      if (last && Date.now() - Date.parse(last) < 3600e3) return res.status(200).json({ sent: 0, skipped: 'recent' });
      const share = Number((row.shares || {})[member] || 0);
      const payer = byId[row.paid_by] ? byId[row.paid_by].name : 'someone';
      msgs.set(member, { title: `${me.name} sent a reminder`, body: `${g} · ${row.title}: your share is ${rupees(share)}, paid by ${payer}` });
    }

    let sent = 0, failed = 0;
    if (msgs.size) {
      setVapid();
      const subs = await rest(`push_subs?member_id=in.(${[...msgs.keys()].join(',')})&select=endpoint,member_id,p256dh,auth`);
      await Promise.all(subs.map(async s => {
        const m = msgs.get(s.member_id);
        const payload = JSON.stringify({ ...m, tag: `${kind}-${id}`, group: row.group_id });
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
    const patch = kind === 'remind' ? { reminded: { ...(row.reminded || {}), [member]: new Date().toISOString() } } : { notified_at: new Date().toISOString() };
    await rest(`${table}?id=eq.${id}`, { method: 'PATCH', body: JSON.stringify(patch) });
    return res.status(200).json({ sent, failed, people: msgs.size });
  } catch (e) {
    return res.status(500).json({ error: 'could not send' });
  }
};
