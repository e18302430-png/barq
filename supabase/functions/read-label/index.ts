// برق — Edge Function: قراءة ملصق الشحنة بـ Gemini
// مفتاح Gemini محفوظ كـ Secret في Supabase ولا يظهر أبدًا في التطبيق.
// الإعداد: Edge Functions > Secrets > أضف GEMINI_API_KEY (واختياري GEMINI_MODEL)

const CORS = {
  'Access-Control-Allow-Origin': '*',
  'Access-Control-Allow-Headers': 'authorization, x-client-info, apikey, content-type',
  'Access-Control-Allow-Methods': 'POST, OPTIONS',
};
const json = (b: unknown, status = 200) =>
  new Response(JSON.stringify(b), { status, headers: { ...CORS, 'Content-Type': 'application/json' } });

Deno.serve(async (req) => {
  if (req.method === 'OPTIONS') return new Response('ok', { headers: CORS });
  if (req.method !== 'POST') return json({ error: 'METHOD' }, 405);
  try {
    const { token, image, mime, districts } = await req.json();
    if (!token || !image) return json({ error: 'INPUT' }, 400);
    if (image.length > 6_000_000) return json({ error: 'TOO_BIG' }, 413);

    // 1) التأكد إن المستخدم داخل بحساب صحيح + حد يومي للاستخدام
    const base = Deno.env.get('SUPABASE_URL')!;
    const key = req.headers.get('apikey') || Deno.env.get('SUPABASE_ANON_KEY') || '';
    const h: Record<string, string> = { apikey: key, 'Content-Type': 'application/json' };
    if (key.startsWith('eyJ')) h.Authorization = 'Bearer ' + key;
    const q = await fetch(base + '/rest/v1/rpc/label_quota', { method: 'POST', headers: h, body: JSON.stringify({ p_token: token }) });
    const qj = await q.json().catch(() => ({}));
    if (!q.ok) return json({ error: qj?.message || 'AUTH' }, 401);
    if (qj?.error) return json({ error: qj.error }, 429);

    // 2) قراءة الملصق
    const apiKey = Deno.env.get('GEMINI_API_KEY');
    if (!apiKey) return json({ error: 'NO_KEY' }, 500);
    const model = Deno.env.get('GEMINI_MODEL') || 'gemini-3.5-flash-lite';
    const list = Array.isArray(districts) ? districts.slice(0, 200).join('، ') : '';
    const prompt = `أنت تقرأ صورة ملصق شحنة طرد في السعودية. استخرج بيانات المستلم فقط (وليس المرسل أو الشركة).
أرجع JSON فقط بهذه المفاتيح:
{"name":"اسم المستلم","phone":"جوال المستلم بصيغة 05XXXXXXXX","dist":"الحي","street":"اسم الشارع","bno":"رقم المبنى","short":"العنوان الوطني المختصر مثل RRRD2929","cod":مبلغ الدفع عند الاستلام بالريال كرقم أو 0,"item":"وصف المحتوى","track":"رقم الشحنة أو البوليصة"}
- اختر "dist" من هذه القائمة لو ينفع: ${list}. لو الحي مش في القائمة اكتبه كما هو.
- لو أي حقل مش موجود أو مش واضح اكتبه "" (أو 0 للمبلغ). لا تخمّن.`;
    const g = await fetch(`https://generativelanguage.googleapis.com/v1beta/models/${model}:generateContent`, {
      method: 'POST',
      headers: { 'Content-Type': 'application/json', 'x-goog-api-key': apiKey },
      body: JSON.stringify({
        contents: [{ role: 'user', parts: [{ text: prompt }, { inline_data: { mime_type: mime || 'image/jpeg', data: image } }] }],
        generationConfig: { temperature: 0, responseMimeType: 'application/json' },
      }),
    });
    const gj = await g.json().catch(() => ({}));
    if (!g.ok) return json({ error: 'GEMINI', detail: gj?.error?.message || g.status }, 502);
    const text = gj?.candidates?.[0]?.content?.parts?.map((p: { text?: string }) => p.text || '').join('') || '{}';
    let d: Record<string, unknown> = {};
    try { d = JSON.parse(text.replace(/^```json|```$/g, '').trim()); } catch { d = {}; }
    const s = (v: unknown) => (typeof v === 'string' ? v.trim().slice(0, 120) : '');
    return json({
      name: s(d.name), phone: s(d.phone), dist: s(d.dist), street: s(d.street), bno: s(d.bno),
      short: s(d.short).toUpperCase().replace(/\s/g, ''), item: s(d.item), track: s(d.track),
      cod: Number(d.cod) > 0 ? Number(d.cod) : 0,
    });
  } catch (e) {
    return json({ error: 'SERVER', detail: String(e) }, 500);
  }
});
