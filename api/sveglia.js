// Tiene sveglio il database Supabase: Vercel la chiama ogni giorno (vedi "crons" in vercel.json).
// Legge una tabella pubblica con la chiave pubblicabile: nessun dato privato.
export default async function handler(req, res) {
  const url = 'https://alumoatfcmeosoncyukx.supabase.co/rest/v1/tipi_documento?select=codice&limit=1';
  const chiave = 'sb_publishable_DREoKX9VMjADC-rd3biK5Q_lhVxY6WE';
  try {
    const r = await fetch(url, { headers: { apikey: chiave, Authorization: `Bearer ${chiave}` } });
    res.status(r.ok ? 200 : 502).json({ ok: r.ok, stato: r.status, quando: new Date().toISOString() });
  } catch (e) {
    res.status(502).json({ ok: false, errore: String(e) });
  }
}
