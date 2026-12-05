// برق — تحديث يومي تلقائي لقاعدة بيانات Supabase (عشان المشروع المجاني ما يتوقفش)
// Vercel بيشغّله كل يوم حسب vercel.json
module.exports = async (req, res) => {
  const secret = process.env.CRON_SECRET;
  if (secret && req.headers.authorization !== 'Bearer ' + secret) return res.status(401).json({ error: 'unauthorized' });
  const url = (process.env.SUPABASE_URL || '').trim().replace(/\/+$/, '');
  const key = (process.env.SUPABASE_KEY || '').trim();
  if (!url || !key) return res.status(500).json({ error: 'SUPABASE_URL أو SUPABASE_KEY مش متحطين في Vercel' });
  const headers = { apikey: key, 'Content-Type': 'application/json' };
  if (key.startsWith('eyJ')) headers.Authorization = 'Bearer ' + key;
  let last = '';
  for (let i = 0; i < 3; i++) {
    try {
      const r = await fetch(url + '/rest/v1/rpc/keepalive', { method: 'POST', headers, body: '{}' });
      const j = await r.json().catch(() => ({}));
      if (r.ok) return res.status(200).json({ ok: true, db: j });
      last = r.status + ' ' + JSON.stringify(j);
    } catch (e) { last = String(e); }
    await new Promise(s => setTimeout(s, 3000));
  }
  res.status(502).json({ ok: false, error: last });
};
