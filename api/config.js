// برق — يرجّع بيانات Supabase العامة من Environment Variables في Vercel
module.exports = (req, res) => {
  res.setHeader('Cache-Control', 'no-store');
  res.status(200).json({
    url: (process.env.SUPABASE_URL || '').trim(),
    key: (process.env.SUPABASE_KEY || '').trim()
  });
};
