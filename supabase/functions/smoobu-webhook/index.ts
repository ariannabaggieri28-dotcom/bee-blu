// Bee&blu – riceve i webhook di Smoobu (nuova, modificata, cancellata, eliminata)
// e tiene allineata la tabella prenotazioni. Smoobu non firma i webhook:
// l'URL contiene un token segreto (?k=...) salvato in impostazioni.smoobu.
import { createClient } from 'jsr:@supabase/supabase-js@2';

const sb = createClient(Deno.env.get('SUPABASE_URL')!, Deno.env.get('SUPABASE_SERVICE_ROLE_KEY')!, {
  auth: { persistSession: false },
});
const json = (c: unknown, s = 200) => new Response(JSON.stringify(c), { status: s, headers: { 'Content-Type': 'application/json' } });

const giorni = (a: string, b: string) => Math.round((Date.parse(b + 'T12:00:00Z') - Date.parse(a + 'T12:00:00Z')) / 864e5);
const canale = (n: unknown) => {
  const s = String(n ?? '').toLowerCase();
  if (s.includes('airbnb')) return 'airbnb';
  // "Direct booking" contiene "booking": le dirette vanno riconosciute prima di Booking.com
  if (s.includes('direct') || s.includes('homepage') || s.includes('smoobu') || s.includes('diretta')) return 'diretta';
  if (s.includes('booking')) return 'booking';
  return 'altro';
};
const t = (v: unknown, max: number) => String(v ?? '').replace(/\s+/g, ' ').trim().slice(0, max) || null;
const num = (v: unknown) => { const n = Number(String(v ?? '').replace(',', '.')); return Number.isFinite(n) ? n : 0; };
const r2 = (n: number) => Math.round(n * 100) / 100;

// Tassa di soggiorno del Comune di Milano: conta la singola notte, max 14 notti.
// Le tariffe stanno in impostazioni.contabilita.tassa_tariffe; queste sono la riserva.
type Tariffa = { dal: string; euro: number };
const TARIFFE: Tariffa[] = [{ dal: '2000-01-01', euro: 9.5 }, { dal: '2027-01-01', euro: 4.8 }];
function tassaMilano(arrivo: string, adulti: number, notti: number, tariffe: Tariffa[]) {
  const ord = [...tariffe].sort((a, b) => b.dal.localeCompare(a.dal));
  let tot = 0;
  for (let i = 0; i < Math.min(notti, 14); i++) {
    const g = new Date(Date.parse(arrivo + 'T12:00:00Z') + i * 864e5).toISOString().slice(0, 10);
    tot += adulti * (ord.find((x) => g >= x.dal)?.euro ?? 0);
  }
  return tot;
}

// Importi della prenotazione dai dati di Smoobu.
// Airbnb: "price" è quanto versa Airbnb; il lordo è la somma degli elementi del prezzo (tassa esclusa).
// Booking: "price" è il lordo; costo = (commissione + costo pagamento) + IVA 22%.
// Dirette: lordo = price, costi del pagamento da inserire a mano.
function importi(d: any, can: string, ospiti: number, notti: number, tariffe: Tariffa[]) {
  const price = num(d.price);
  const tassa = num(d['city-tax']);
  const comm = num(d['commission-included']);
  const elementi = Array.isArray(d.priceElements) ? d.priceElements : [];
  const somma = elementi
    .filter((e: any) => !/tax|tassa/i.test(String(e?.type ?? '') + ' ' + String(e?.name ?? '')))
    .reduce((a: number, e: any) => a + num(e?.amount), 0);
  const pagamento = num(String(d.notice ?? '').match(/Payment charge is EUR\s*([\d.,]+)/i)?.[1]);
  let lordo = price, costo = 0, stato = 'da_incassare', tassaFin = tassa;
  if (can === 'airbnb') {
    lordo = somma > price ? somma : price + comm;
    costo = Math.max(0, lordo - price);
    stato = 'portale';
  } else if (can === 'booking') {
    costo = (comm + pagamento) * 1.22;
  }
  if (can !== 'airbnb' && !tassaFin) tassaFin = tassaMilano(String(d.arrival), ospiti, notti, tariffe);
  return {
    importo_lordo: r2(lordo), costo_portale: r2(costo), tassa_soggiorno: r2(tassaFin), stato_tassa: stato,
    dati_prezzo: { price, tassa, comm, pagamento, somma_elementi: r2(somma), price_paid: d['price-paid'] ?? null, elementi: elementi.slice(0, 20) },
  };
}

Deno.serve(async (req) => {
  if (req.method !== 'POST') return json({ ok: true });

  const { data: imp } = await sb.from('impostazioni').select('valore').eq('chiave', 'smoobu').single();
  const atteso = imp?.valore?.token_webhook;
  const k = new URL(req.url).searchParams.get('k');
  if (!atteso || k !== atteso) return json({ errore: 'non_autorizzato' }, 401);

  let corpo: any;
  try { corpo = await req.json(); } catch { return json({ errore: 'richiesta' }, 400); }
  const azione = String(corpo?.action ?? '');
  const d = corpo?.data ?? {};
  const smoobuId = Number(d.id);

  const prenotazione = ['newReservation', 'updateReservation', 'cancelReservation', 'deleteReservation'].includes(azione);
  if (prenotazione) {
    // teniamo anche l'elenco dei campi ricevuti (non i valori) per verificare cosa manda Smoobu
    await sb.from('impostazioni').update({ valore: { ...imp!.valore, ultimo_evento: { azione, id: smoobuId || null, il: new Date().toISOString(), campi: Object.keys(d).slice(0, 80) } }, aggiornato_il: new Date().toISOString() }).eq('chiave', 'smoobu');
  }
  if (!prenotazione) return json({ ok: true, ignorato: azione });
  if (!smoobuId) return json({ ok: true, ignorato: 'senza_id' });

  if (azione === 'cancelReservation' || azione === 'deleteReservation' || d.type === 'cancellation') {
    await sb.from('prenotazioni').update({ stato: 'annullata', aggiornato_il: new Date().toISOString() }).eq('smoobu_id', smoobuId);
    return json({ ok: true, stato: 'annullata' });
  }
  // Blocchi del calendario: non sono ospiti
  if (d['is-blocked-booking']) return json({ ok: true, ignorato: 'blocco' });

  const arrivo = String(d.arrival ?? '');
  const partenza = String(d.departure ?? '');
  if (!/^\d{4}-\d{2}-\d{2}$/.test(arrivo) || !/^\d{4}-\d{2}-\d{2}$/.test(partenza)) return json({ errore: 'date' }, 400);
  const notti = Math.min(30, Math.max(1, giorni(arrivo, partenza)));
  const ospiti = Math.min(20, Math.max(1, (Number(d.adults) || 0) + (Number(d.children) || 0)));
  const nome = t(d['guest-name'], 120) ?? t([d.firstname, d.lastname].filter(Boolean).join(' '), 120) ?? 'Ospite';

  const { data: app } = await sb.from('appartamenti').select('id').order('creato_il').limit(1).single();

  const riga = {
    smoobu_id: smoobuId,
    appartamento_id: app?.id ?? null,
    canale: canale(d.channel?.name),
    codice_canale: t(d['reference-id'], 64) ?? String(smoobuId),
    titolare: nome,
    email: t(d.email, 200),
    telefono: t(d.phone, 40),
    data_arrivo: arrivo,
    notti,
    ospiti_attesi: ospiti,
    lingua: t(d.language, 10),
    // "Istruzioni per l'assistente" di Smoobu: lì Arianna scrive il codice del tastierino
    note_assistente: t(d['assistant-notice'] ?? d.assistantNotice ?? d['assistant_notice'], 500),
    aggiornato_il: new Date().toISOString(),
  };

  const { data: cont } = await sb.from('impostazioni').select('valore').eq('chiave', 'contabilita').maybeSingle();
  const tt = cont?.valore?.tassa_tariffe;
  const tariffe: Tariffa[] = Array.isArray(tt) && tt.length ? tt : TARIFFE;
  const imp2 = importi(d, riga.canale, Number(d.adults) || ospiti, notti, tariffe);
  const { data: esiste } = await sb.from('prenotazioni').select('id,stato,importi_manuali,tassa_stato').eq('smoobu_id', smoobuId).maybeSingle();
  if (esiste) {
    const agg: Record<string, unknown> = { ...riga, dati_prezzo: imp2.dati_prezzo };
    // Gli importi corretti a mano nel gestionale non vengono sovrascritti
    if (!esiste.importi_manuali && imp2.importo_lordo > 0) Object.assign(agg, { importo_lordo: imp2.importo_lordo, costo_portale: imp2.costo_portale, tassa_soggiorno: imp2.tassa_soggiorno });
    if (!esiste.tassa_stato) agg.tassa_stato = imp2.stato_tassa;
    // Una prenotazione annullata che torna attiva riparte da capo; le altre tengono il loro stato di check-in
    if (esiste.stato === 'annullata') agg.stato = 'in_attesa';
    const { error } = await sb.from('prenotazioni').update(agg).eq('id', esiste.id);
    if (error) return json({ errore: 'salvataggio', dettaglio: error.message }, 500);
    return json({ ok: true, aggiornata: esiste.id });
  }
  const { data: nuova, error } = await sb.from('prenotazioni').insert({ ...riga, importo_lordo: imp2.importo_lordo, costo_portale: imp2.costo_portale, tassa_soggiorno: imp2.tassa_soggiorno, tassa_stato: imp2.stato_tassa, dati_prezzo: imp2.dati_prezzo }).select('id').single();
  if (error) return json({ errore: 'salvataggio', dettaglio: error.message }, 500);
  return json({ ok: true, creata: nuova.id });
});
