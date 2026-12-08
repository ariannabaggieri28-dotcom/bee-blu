// Bee&blu – collegamento in lettura alle API di Smoobu per il gestionale.
//   azione "calendario": prezzo e disponibilità notte per notte di un mese (dal calendario prezzi di Smoobu)
//   azione "verifica":   confronta le prenotazioni di Smoobu con il database e segnala quelle mancanti o diverse
// Accesso: amministratori del gestionale (token di accesso) oppure il cron (header x-cron-chiave).
// La chiave API di Smoobu sta nei segreti delle funzioni: SMOOBU_API_KEY. Questa funzione non scrive mai su Smoobu.
import { createClient } from 'jsr:@supabase/supabase-js@2';

const sb = createClient(Deno.env.get('SUPABASE_URL')!, Deno.env.get('SUPABASE_SERVICE_ROLE_KEY')!, { auth: { persistSession: false } });
const API = 'https://login.smoobu.com/api';
const APPARTAMENTO = '3587537';
const CORS = {
  'Access-Control-Allow-Origin': '*',
  'Access-Control-Allow-Headers': 'authorization, x-client-info, apikey, content-type',
  'Access-Control-Allow-Methods': 'POST, OPTIONS',
};
const json = (corpo: unknown, stato = 200) =>
  new Response(JSON.stringify(corpo), { status: stato, headers: { ...CORS, 'Content-Type': 'application/json' } });

const chiave = () => Deno.env.get('SMOOBU_API_KEY') ?? '';
async function smoobu(percorso: string) {
  const r = await fetch(`${API}${percorso}`, { headers: { 'Api-Key': chiave(), 'Cache-Control': 'no-cache' } });
  if (!r.ok) throw new Error(`Smoobu ${r.status}`);
  return await r.json();
}
const isoMese = (m: string) => {
  const [y, mm] = m.split('-').map(Number);
  const fine = new Date(Date.UTC(y, mm, 0)).toISOString().slice(0, 10);
  return { inizio: `${m}-01`, fine };
};

async function calendario(mese: string) {
  if (!/^\d{4}-\d{2}$/.test(mese)) return { errore: 'mese' };
  const { inizio, fine } = isoMese(mese);
  const d = await smoobu(`/rates?apartments[]=${APPARTAMENTO}&start_date=${inizio}&end_date=${fine}`);
  const giorni = d?.data?.[APPARTAMENTO] ?? {};
  const out: Record<string, { prezzo: number | null; libero: boolean; minimo: number | null }> = {};
  for (const [g, v] of Object.entries(giorni as Record<string, { price: number | null; available: number; min_length_of_stay: number | null }>)) {
    out[g] = { prezzo: v.price, libero: v.available === 1, minimo: v.min_length_of_stay };
  }
  return { configurato: true, mese, giorni: out };
}

async function verifica() {
  const oggi = new Date().toISOString().slice(0, 10);
  const fino = new Date(Date.now() + 400 * 864e5).toISOString().slice(0, 10);
  const da = new Date(Date.now() - 30 * 864e5).toISOString().slice(0, 10);
  const prenSmoobu: { id: number; arrival: string; departure: string; 'guest-name': string; type: string; 'is-blocked-booking'?: boolean; channel?: { name: string } }[] = [];
  for (let pagina = 1; pagina <= 10; pagina++) {
    const d = await smoobu(`/reservations?apartmentId=${APPARTAMENTO}&arrivalFrom=${da}&arrivalTo=${fino}&showCancellation=true&pageSize=100&page=${pagina}`);
    prenSmoobu.push(...(d.bookings ?? []));
    if (pagina >= (d.page_count ?? 1)) break;
  }
  const { data: db } = await sb.from('prenotazioni').select('id,smoobu_id,titolare,data_arrivo,notti,stato').gte('data_arrivo', da);
  const perId = new Map((db ?? []).filter((p) => p.smoobu_id).map((p) => [String(p.smoobu_id), p]));
  const problemi: { chiave: string; messaggio: string; prenotazione_id?: string }[] = [];
  for (const b of prenSmoobu) {
    if (b['is-blocked-booking']) continue;
    const p = perId.get(String(b.id));
    const annullata = b.type === 'cancellation';
    const notti = Math.round((Date.parse(b.departure) - Date.parse(b.arrival)) / 864e5);
    if (!p && !annullata) {
      problemi.push({ chiave: `smoobu_mancante_${b.id}`, messaggio: `Su Smoobu c'è la prenotazione di ${b['guest-name']} (${b.arrival}, ${b.channel?.name ?? ''}) ma non nel gestionale: il webhook potrebbe non averla ricevuta.` });
    } else if (p && annullata && p.stato !== 'annullata') {
      problemi.push({ chiave: `smoobu_annullata_${b.id}`, prenotazione_id: p.id, messaggio: `${p.titolare}: su Smoobu risulta annullata, nel gestionale no.` });
    } else if (p && !annullata && (p.data_arrivo !== b.arrival || p.notti !== notti)) {
      problemi.push({ chiave: `smoobu_date_${b.id}_${b.arrival}_${notti}`, prenotazione_id: p.id, messaggio: `${p.titolare}: su Smoobu le date sono ${b.arrival} per ${notti} notti, nel gestionale ${p.data_arrivo} per ${p.notti}.` });
    }
  }
  for (const x of problemi) {
    await sb.from('controlli').upsert({ chiave: x.chiave, tipo: 'smoobu', messaggio: x.messaggio, prenotazione_id: x.prenotazione_id ?? null }, { onConflict: 'chiave', ignoreDuplicates: true });
  }
  await sb.from('impostazioni').upsert({ chiave: 'ultima_verifica_smoobu', valore: { quando: new Date().toISOString(), smoobu: prenSmoobu.length, problemi: problemi.length, oggi }, aggiornato_il: new Date().toISOString() });
  return { configurato: true, smoobu: prenSmoobu.length, problemi };
}

Deno.serve(async (req) => {
  if (req.method === 'OPTIONS') return new Response('ok', { headers: CORS });
  if (req.method !== 'POST') return json({ errore: 'metodo' }, 405);

  const cron = req.headers.get('x-cron-chiave');
  if (cron) {
    const { data: atteso } = await sb.rpc('leggi_segreto', { p_nome: 'cron_chiave' });
    if (!atteso || cron !== atteso) return json({ errore: 'non autorizzato' }, 401);
  } else {
    const jwt = (req.headers.get('authorization') ?? '').replace(/^Bearer\s+/i, '');
    const { data: u } = await sb.auth.getUser(jwt);
    const email = u.user?.email?.toLowerCase();
    if (!email) return json({ errore: 'non autorizzato' }, 401);
    const { data: adm } = await sb.from('amministratori').select('email').ilike('email', email).maybeSingle();
    if (!adm) return json({ errore: 'non autorizzato' }, 403);
  }

  if (!chiave()) return json({ configurato: false });
  const corpo = await req.json().catch(() => ({}));
  try {
    if (corpo.azione === 'calendario') return json(await calendario(String(corpo.mese ?? '')));
    if (corpo.azione === 'verifica' || cron) return json(await verifica());
    return json({ errore: 'azione' }, 400);
  } catch (e) {
    return json({ configurato: true, errore: String((e as Error).message ?? e) }, 502);
  }
});
