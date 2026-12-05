// برق — يفتح روابط خرائط جوجل المختصرة (maps.app.goo.gl) ويطلّع منها الإحداثيات
const HOSTS = /^(maps\.app\.goo\.gl|goo\.gl|g\.co|maps\.google\.[a-z.]+|(www\.)?google\.[a-z.]+)$/i;
const pick = s => {
  s = decodeURIComponent(String(s || '')).replace(/\+/g, ' ');
  const pats = [/!3d(-?\d{1,2}\.\d+)!4d(-?\d{1,3}\.\d+)/, /@(-?\d{1,2}\.\d+),(-?\d{1,3}\.\d+)/,
    /[?&](?:q|query|ll|destination|daddr|center|sll)=(?:loc:)?\s*(-?\d{1,2}\.\d+)\s*,\s*(-?\d{1,3}\.\d+)/,
    /\/(?:search|place|dir)\/\s*(-?\d{1,2}\.\d+)\s*,\s*(-?\d{1,3}\.\d+)/, /center=(-?\d{1,2}\.\d+)(?:%2C|,)(-?\d{1,3}\.\d+)/,
    /\[null,null,(-?\d{1,2}\.\d+),(-?\d{1,3}\.\d+)\]/];
  for (const p of pats) { const m = s.match(p); if (m) { const lat = +m[1], lng = +m[2]; if (Math.abs(lat) <= 90 && Math.abs(lng) <= 180 && (lat || lng)) return { lat, lng }; } }
  return null;
};
module.exports = async (req, res) => {
  res.setHeader('Cache-Control', 'no-store');
  let u;
  try { u = new URL(String(req.query.u || '')); } catch (e) { return res.status(400).json({ error: 'URL' }); }
  if (!/^https?:$/.test(u.protocol) || !HOSTS.test(u.hostname)) return res.status(400).json({ error: 'HOST' });
  let at = pick(u.href);
  try {
    for (let i = 0; i < 6 && !at; i++) {
      const r = await fetch(u.href, { redirect: 'manual', headers: { 'User-Agent': 'Mozilla/5.0 (Linux; Android 14) AppleWebKit/537.36 Chrome/131 Mobile Safari/537.36', 'Accept-Language': 'ar,en' } });
      const loc = r.headers.get('location');
      if (loc) { u = new URL(loc, u); if (!HOSTS.test(u.hostname)) break; at = pick(u.href); continue; }
      if (r.ok) at = pick(u.href) || pick((await r.text()).slice(0, 600000));
      break;
    }
  } catch (e) { }
  if (!at) return res.status(200).json({ error: 'NOLOC' });
  res.status(200).json(at);
};
