// برق — Edge Function: قراءة ملصق الشحنة بـ Gemini
// مفتاح Gemini محفوظ كـ Secret في Supabase ولا يظهر أبدًا في التطبيق.
// الإعداد: Edge Functions > Secrets > أضف GEMINI_API_KEY (واختياري GEMINI_MODEL)
// الإصدار 2: التحقق من الحساب والقراءة بيشتغلوا في نفس الوقت (أسرع)، وبيقرا المدينة ولينك الموقع.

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
    const { token, image, mime, districts, city, cities } = await req.json();
    if (!token || !image) return json({ error: 'INPUT' }, 400);
    if (image.length > 6_000_000) return json({ error: 'TOO_BIG' }, 413);

    const apiKey = Deno.env.get('GEMINI_API_KEY');
    if (!apiKey) return json({ error: 'NO_KEY' }, 500);

    // 1) التأكد إن المستخدم داخل بحساب صحيح + حد يومي (بيشتغل بالتوازي مع القراءة)
    const base = Deno.env.get('SUPABASE_URL')!;
    const key = req.headers.get('apikey') || Deno.env.get('SUPABASE_ANON_KEY') || '';
    const h: Record<string, string> = { apikey: key, 'Content-Type': 'application/json' };
    if (key.startsWith('eyJ')) h.Authorization = 'Bearer ' + key;
    const quota = fetch(base + '/rest/v1/rpc/label_quota', { method: 'POST', headers: h, body: JSON.stringify({ p_token: token }) })
      .then(async (q) => ({ ok: q.ok, j: await q.json().catch(() => ({})) }));

    // 2) قراءة الملصق
    const model = Deno.env.get('GEMINI_MODEL') || 'gemini-3.5-flash-lite';
    const list = Array.isArray(districts) ? districts.slice(0, 250).join('، ') : '';
    const clist = Array.isArray(cities) ? cities.slice(0, 60).join('، ') : '';
    const prompt = `أنت تقرأ صورة ملصق شحنة طرد في السعودية (غالبًا المنطقة الشرقية). استخرج بيانات المستلم فقط (وليس المرسل أو المتجر أو شركة الشحن).
أرجع JSON فقط بهذه المفاتيح:
{"name":"اسم المستلم","phone":"جوال المستلم بصيغة 05XXXXXXXX","city":"المدينة","dist":"الحي","street":"اسم الشارع","bno":"رقم المبنى (4 أرقام غالبًا)","short":"العنوان الوطني المختصر: 4 حروف إنجليزي و4 أرقام مثل DAMA2929","cod":مبلغ الدفع عند الاستلام بالريال كرقم أو 0,"item":"وصف المحتوى","track":"رقم الشحنة أو البوليصة","map":"أي رابط خرائط أو إحداثيات مكتوبة للمستلم"}
- المدينة: اخترها من القائمة دي لو ينفع: ${clist || 'الدمام، الخبر، الظهران، القطيف، الجبيل، الهفوف، المبرز'}.${city ? ` لو مش مكتوبة على الملصق اكتب "${city}".` : ''}
- الحي: اختره من القائمة دي لو ينفع: ${list}. لو الحي مش في القائمة اكتبه كما هو من غير كلمة "حي".
- الجوال: لو فيه أكتر من رقم، خد رقم المستلم. حوّل +966 أو 966 لـ 0.
- لو الملصق بالإنجليزي، اكتب الاسم والحي والمدينة بالعربي لو تعرف المقابل، وإلا كما هي.
- لو أي حقل مش موجود أو مش واضح اكتبه "" (أو 0 للمبلغ). لا تخمّن.`;
    const gem = fetch(`https://generativelanguage.googleapis.com/v1beta/models/${model}:generateContent`, {
      method: 'POST',
      headers: { 'Content-Type': 'application/json', 'x-goog-api-key': apiKey },
      body: JSON.stringify({
        contents: [{ role: 'user', parts: [{ text: prompt }, { inline_data: { mime_type: mime || 'image/jpeg', data: image } }] }],
        generationConfig: { temperature: 0, maxOutputTokens: 600, responseMimeType: 'application/json' },
      }),
    });
    gem.catch(() => {});

    const q = await quota;
    if (!q.ok) return json({ error: q.j?.message || 'AUTH' }, 401);
    if (q.j?.error) return json({ error: q.j.error }, 429);

    const g = await gem;
    const gj = await g.json().catch(() => ({}));
    if (!g.ok) return json({ error: 'GEMINI', detail: gj?.error?.message || g.status }, 502);
    const text = gj?.candidates?.[0]?.content?.parts?.map((p: { text?: string }) => p.text || '').join('') || '{}';
    let d: Record<string, unknown> = {};
    try { d = JSON.parse(text.replace(/^```json|```$/g, '').trim()); } catch { d = {}; }
    const s = (v: unknown, n = 120) => (typeof v === 'string' ? v.trim().slice(0, n) : '');
    return json({
      name: s(d.name), phone: s(d.phone), city: s(d.city), dist: s(d.dist).replace(/^حي\s+/, ''), street: s(d.street), bno: s(d.bno),
      short: s(d.short).toUpperCase().replace(/\s/g, ''), item: s(d.item), track: s(d.track), map: s(d.map, 300),
      cod: Number(d.cod) > 0 ? Number(d.cod) : 0,
    });
  } catch (e) {
    return json({ error: 'SERVER', detail: String(e) }, 500);
  }
});
