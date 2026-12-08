-- Bee&blu – gestionale: importi delle prenotazioni, costi, impostazioni contabili.

-- Importi per prenotazione
alter table public.prenotazioni
  add column if not exists importo_lordo numeric(10,2),      -- quanto paga l'ospite per il soggiorno (notti + pulizie), tassa esclusa
  add column if not exists costo_portale numeric(10,2),      -- commissioni e costi del portale, IVA compresa
  add column if not exists tassa_soggiorno numeric(10,2),    -- tassa di soggiorno della prenotazione
  add column if not exists tassa_stato text,                 -- portale | da_incassare | incassata | a_carico_mio
  add column if not exists importi_manuali boolean not null default false, -- se true il webhook non sovrascrive gli importi
  add column if not exists dati_prezzo jsonb;                -- dati grezzi del prezzo ricevuti da Smoobu

do $$ begin
  alter table public.prenotazioni add constraint prenotazioni_tassa_stato_chk
    check (tassa_stato is null or tassa_stato in ('portale','da_incassare','incassata','a_carico_mio'));
exception when duplicate_object then null; end $$;

-- Costi (pulizie, biancheria, rimborsi, bolli, spese generali)
create table if not exists public.costi (
  id uuid primary key default gen_random_uuid(),
  prenotazione_id uuid references public.prenotazioni(id) on delete set null,
  giorno date not null default current_date,
  categoria text not null check (categoria in ('pulizie','biancheria','rimborso','bollo','consumabili','manutenzione','altro')),
  descrizione text,
  importo numeric(10,2) not null check (importo >= 0),
  creato_il timestamptz not null default now()
);
create index if not exists costi_prenotazione_idx on public.costi (prenotazione_id);
create index if not exists costi_giorno_idx on public.costi (giorno);
alter table public.costi enable row level security;
drop policy if exists "admin gestisce costi" on public.costi;
create policy "admin gestisce costi" on public.costi for all to authenticated
  using ((select private.is_admin())) with check ((select private.is_admin()));

-- I controlli (avvisi del sistema) devono essere leggibili e risolvibili dal gestionale
drop policy if exists "admin gestisce controlli" on public.controlli;
create policy "admin gestisce controlli" on public.controlli for all to authenticated
  using ((select private.is_admin())) with check ((select private.is_admin()));

-- Parametri contabili
insert into public.impostazioni (chiave, valore)
values ('contabilita', '{"cedolare": 0.21, "tassa_notte": 9.5, "tassa_max_notti": 14, "iva_booking": 0.22}')
on conflict (chiave) do nothing;
