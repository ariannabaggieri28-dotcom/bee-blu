-- I collaboratori invitati vedono solo check-in e calendario: niente importi, costi, scadenze, storico, impostazioni.
-- I soldi restano visibili solo alla proprietaria (amministratori.ruolo = 'proprietaria').

-- Prenotazioni complete (con gli importi): solo la proprietaria
drop policy if exists "admin gestisce prenotazioni" on public.prenotazioni;
create policy "proprietaria gestisce prenotazioni" on public.prenotazioni for all to authenticated
  using ((select private.is_proprietaria())) with check ((select private.is_proprietaria()));

-- Vista senza soldi per tutti gli amministratori (proprietaria e collaboratori)
create or replace view public.v_prenotazioni_base as
  select id, canale, codice_canale, titolare, email, telefono, data_arrivo, notti, ospiti_attesi, stato, note, lingua
  from public.prenotazioni
  where private.is_admin();
revoke all on public.v_prenotazioni_base from anon, public;
grant select on public.v_prenotazioni_base to authenticated;

-- Soldi e dati sensibili: solo la proprietaria
do $$ declare t text; begin
  foreach t in array array['costi','scadenze'] loop
    execute format('drop policy if exists "admin gestisce %s" on public.%I', t, t);
    execute format('create policy "proprietaria gestisce %s" on public.%I for all to authenticated using ((select private.is_proprietaria())) with check ((select private.is_proprietaria()))', t, t);
  end loop;
end $$;
drop policy if exists "admin legge storico" on public.storico;
create policy "proprietaria legge storico" on public.storico for select to authenticated using ((select private.is_proprietaria()));
drop policy if exists "admin legge impostazioni" on public.impostazioni;
drop policy if exists "admin aggiorna impostazioni" on public.impostazioni;
drop policy if exists "admin scrive impostazioni" on public.impostazioni;
create policy "proprietaria legge impostazioni" on public.impostazioni for select to authenticated using ((select private.is_proprietaria()));
create policy "proprietaria aggiorna impostazioni" on public.impostazioni for update to authenticated using ((select private.is_proprietaria()));
create policy "proprietaria scrive impostazioni" on public.impostazioni for insert to authenticated with check ((select private.is_proprietaria()));

-- Scadenze con i totali: vista che gira con i permessi del proprietario del database, filtrata sulla proprietaria
drop view if exists public.v_scadenze;
create view public.v_scadenze as
select s.*,
  t.prenotazioni, t.pernottamenti, t.dovuto, t.da_incassare, t.airbnb,
  (s.scadenza - (now() at time zone 'Europe/Rome')::date) as giorni_mancanti
from public.scadenze s
left join lateral (
  select count(*)::int as prenotazioni,
    coalesce(sum(case when p.tassa_stato <> 'portale' and coalesce(p.tassa_soggiorno, 0) > 0 then p.ospiti_attesi * least(p.notti, 14) end), 0)::int as pernottamenti,
    coalesce(sum(p.tassa_soggiorno) filter (where p.tassa_stato <> 'portale'), 0)::numeric(10,2) as dovuto,
    coalesce(sum(p.tassa_soggiorno) filter (where p.tassa_stato = 'da_incassare'), 0)::numeric(10,2) as da_incassare,
    coalesce(sum(p.tassa_soggiorno) filter (where p.tassa_stato = 'portale'), 0)::numeric(10,2) as airbnb
  from public.prenotazioni p
  where p.stato <> 'annullata' and p.codice_canale <> 'PROVA-2410'
    and s.periodo_inizio is not null and p.data_arrivo between s.periodo_inizio and s.periodo_fine
) t on s.tipo in ('tassa_trimestre','tassa_annuale')
where private.is_proprietaria() or current_user in ('postgres', 'service_role');
revoke all on public.v_scadenze from anon, public;
grant select on public.v_scadenze to authenticated, service_role;

-- Copie di sicurezza e ripristino: solo la proprietaria
create or replace function public.copie_di_sicurezza() returns table (giorno date, tabelle int, righe bigint)
language sql security definer set search_path = '' as $$
  select c.giorno, count(*)::int, sum(c.righe) from backup.copie c where private.is_proprietaria() group by c.giorno order by c.giorno desc;
$$;
create or replace function public.ripristina(p_storico_id bigint) returns text
language plpgsql security definer set search_path = '' as $$
declare s public.storico;
begin
  if not private.is_proprietaria() then raise exception 'non autorizzato'; end if;
  select * into s from public.storico where id = p_storico_id;
  if s is null or s.prima is null then raise exception 'niente da ripristinare'; end if;
  if s.tabella = 'costi' then
    insert into public.costi select * from jsonb_populate_record(null::public.costi, s.prima)
      on conflict (id) do update set giorno = excluded.giorno, categoria = excluded.categoria,
        descrizione = excluded.descrizione, importo = excluded.importo, prenotazione_id = excluded.prenotazione_id;
  elsif s.tabella = 'prenotazioni' then
    update public.prenotazioni p set
      importo_lordo = r.importo_lordo, costo_portale = r.costo_portale, tassa_soggiorno = r.tassa_soggiorno,
      tassa_stato = r.tassa_stato, importi_manuali = r.importi_manuali, note = r.note
    from jsonb_populate_record(null::public.prenotazioni, s.prima) r where p.id = r.id;
  elsif s.tabella = 'scadenze' then
    update public.scadenze x set pagata_il = r.pagata_il, importo_pagato = r.importo_pagato, note = r.note
    from jsonb_populate_record(null::public.scadenze, s.prima) r where x.id = r.id;
  else
    raise exception 'ripristino non previsto per %', s.tabella;
  end if;
  return 'ok';
end $$;

-- Note sulla prenotazione: anche i collaboratori possono scriverle (solo il campo note)
create or replace function public.salva_nota(p_id uuid, p_nota text) returns void
language sql security definer set search_path = '' as $$
  update public.prenotazioni set note = nullif(left(p_nota, 1000), '') where id = p_id and private.is_admin();
$$;
revoke all on function public.salva_nota(uuid, text) from public, anon;
grant execute on function public.salva_nota(uuid, text) to authenticated;
