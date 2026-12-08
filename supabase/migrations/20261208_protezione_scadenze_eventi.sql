-- Gestionale Bee&blu: protezione dei dati, scadenze, eventi di Milano.

-- 1. Importi mai negativi, senza mai bloccare un salvataggio (un webhook rifiutato farebbe perdere la prenotazione).
--    Il controllo "commissione <= incasso" sta nel gestionale.
create or replace function private.importi_sicuri() returns trigger
language plpgsql security definer set search_path = '' as $$
begin
  if coalesce(new.importo_lordo, 0) < 0 or coalesce(new.costo_portale, 0) < 0 or coalesce(new.tassa_soggiorno, 0) < 0 then
    new.importo_lordo := greatest(new.importo_lordo, 0);
    new.costo_portale := greatest(new.costo_portale, 0);
    new.tassa_soggiorno := greatest(new.tassa_soggiorno, 0);
    insert into public.controlli (chiave, prenotazione_id, tipo, messaggio)
    values ('importo_negativo_' || new.id, case when tg_op = 'UPDATE' then new.id end, 'importi',
            new.titolare || ': arrivato un importo negativo, l''ho messo a 0. Controlla gli importi.')
    on conflict (chiave) do nothing;
  end if;
  return new;
end $$;
drop trigger if exists importi_sicuri on public.prenotazioni;
create trigger importi_sicuri before insert or update on public.prenotazioni for each row execute function private.importi_sicuri();
alter table public.costi add constraint costi_importo_massimo check (importo < 100000);

-- 2. Storico di ogni modifica (per vedere chi ha cambiato cosa e ripristinare) -----
create table if not exists public.storico (
  id bigint generated always as identity primary key,
  tabella text not null,
  riga_id text not null,
  azione text not null check (azione in ('inserita','modificata','eliminata')),
  prima jsonb,
  dopo jsonb,
  chi text,
  quando timestamptz not null default now()
);
create index if not exists storico_quando on public.storico (quando desc);
create index if not exists storico_riga on public.storico (tabella, riga_id);
alter table public.storico enable row level security;
drop policy if exists "admin legge storico" on public.storico;
create policy "admin legge storico" on public.storico for select to authenticated using ((select private.is_admin()));
grant select on public.storico to authenticated;

create or replace function private.registra_storico() returns trigger
language plpgsql security definer set search_path = '' as $$
declare
  vecchio jsonb := case when tg_op <> 'INSERT' then to_jsonb(old) end;
  nuovo jsonb := case when tg_op <> 'DELETE' then to_jsonb(new) end;
  chi text := coalesce(nullif(current_setting('request.jwt.claims', true), '')::jsonb ->> 'email', 'sistema');
begin
  -- Ignora gli aggiornamenti che non cambiano niente (o solo la data di aggiornamento)
  if tg_op = 'UPDATE' and (vecchio - 'aggiornato_il') = (nuovo - 'aggiornato_il') then return new; end if;
  insert into public.storico (tabella, riga_id, azione, prima, dopo, chi)
  values (tg_table_name, coalesce(nuovo ->> 'id', vecchio ->> 'id', nuovo ->> 'email', vecchio ->> 'email'),
          case tg_op when 'INSERT' then 'inserita' when 'UPDATE' then 'modificata' else 'eliminata' end,
          vecchio, nuovo, chi);
  return coalesce(new, old);
end $$;

do $$ declare t text; begin
  foreach t in array array['prenotazioni','costi','amministratori'] loop
    execute format('drop trigger if exists storico on public.%I', t);
    execute format('create trigger storico after insert or update or delete on public.%I for each row execute function private.registra_storico()', t);
  end loop;
end $$;

-- Ripristino di una riga dallo storico (solo admin): rimette la riga com'era "prima" della modifica
create or replace function public.ripristina(p_storico_id bigint) returns text
language plpgsql security definer set search_path = '' as $$
declare s public.storico;
begin
  if not private.is_admin() then raise exception 'non autorizzato'; end if;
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
revoke all on function public.ripristina(bigint) from public, anon;
grant execute on function public.ripristina(bigint) to authenticated;

-- 3. Copia di sicurezza giornaliera di tutte le tabelle (60 giorni) --------------
create schema if not exists backup;
revoke all on schema backup from public, anon, authenticated;
create table if not exists backup.copie (
  giorno date not null,
  tabella text not null,
  righe int not null,
  dati jsonb not null,
  primary key (giorno, tabella)
);
create or replace function private.copia_di_sicurezza() returns void
language plpgsql security definer set search_path = '' as $$
declare t text; n int; d jsonb;
begin
  foreach t in array array['prenotazioni','ospiti','costi','scadenze','invii_alloggiati','pulizie','amministratori','impostazioni','controlli','eventi'] loop
    execute format('select count(*), coalesce(jsonb_agg(to_jsonb(x)), ''[]'') from public.%I x', t) into n, d;
    insert into backup.copie (giorno, tabella, righe, dati) values ((now() at time zone 'Europe/Rome')::date, t, n, d)
      on conflict (giorno, tabella) do update set righe = excluded.righe, dati = excluded.dati;
  end loop;
  delete from backup.copie where giorno < (now() at time zone 'Europe/Rome')::date - 60;
end $$;

-- Elenco delle copie per il gestionale (senza i dati)
create or replace function public.copie_di_sicurezza() returns table (giorno date, tabelle int, righe bigint)
language sql security definer set search_path = '' as $$
  select c.giorno, count(*)::int, sum(c.righe) from backup.copie c where private.is_admin() group by c.giorno order by c.giorno desc;
$$;
revoke all on function public.copie_di_sicurezza() from public, anon;
grant execute on function public.copie_di_sicurezza() to authenticated;

-- 4. Scadenze ------------------------------------------------------------------
create table if not exists public.scadenze (
  id uuid primary key default gen_random_uuid(),
  tipo text not null check (tipo in ('tassa_trimestre','tassa_annuale','altro')),
  titolo text not null,
  scadenza date not null,
  periodo_inizio date,
  periodo_fine date,
  importo_pagato numeric(10,2) check (importo_pagato is null or importo_pagato >= 0),
  pagata_il date,
  note text,
  creato_il timestamptz not null default now(),
  unique (tipo, periodo_inizio)
);
alter table public.scadenze enable row level security;
drop policy if exists "admin gestisce scadenze" on public.scadenze;
create policy "admin gestisce scadenze" on public.scadenze for all to authenticated
  using ((select private.is_admin())) with check ((select private.is_admin()));
grant select, insert, update, delete on public.scadenze to authenticated;
drop trigger if exists storico on public.scadenze;
create trigger storico after insert or update or delete on public.scadenze for each row execute function private.registra_storico();

-- Crea le scadenze del Comune di Milano (trimestri e dichiarazione annuale) per l'anno in corso e il successivo
create or replace function private.genera_scadenze() returns void
language plpgsql security definer set search_path = '' as $$
declare a int; q int; ini date;
begin
  for a in select generate_series(extract(year from now())::int - 1, extract(year from now())::int + 1) loop
    for q in 1..4 loop
      ini := make_date(a, (q - 1) * 3 + 1, 1);
      insert into public.scadenze (tipo, titolo, scadenza, periodo_inizio, periodo_fine)
      values ('tassa_trimestre', format('Tassa di soggiorno %s° trimestre %s', q, a),
              (ini + interval '3 months')::date + 14, ini, (ini + interval '3 months')::date - 1)
      on conflict (tipo, periodo_inizio) do nothing;
    end loop;
    insert into public.scadenze (tipo, titolo, scadenza, periodo_inizio, periodo_fine)
    values ('tassa_annuale', format('Dichiarazione annuale tassa di soggiorno %s', a), make_date(a + 1, 6, 30), make_date(a, 1, 1), make_date(a, 12, 31))
    on conflict (tipo, periodo_inizio) do nothing;
  end loop;
  -- Nessun ospite prima di novembre 2026: i trimestri precedenti non servono
  delete from public.scadenze where tipo = 'tassa_trimestre' and periodo_fine < date '2026-10-01' and pagata_il is null;
  delete from public.scadenze where tipo = 'tassa_annuale' and periodo_fine < date '2026-12-31' and pagata_il is null;
end $$;

-- Vista con i totali calcolati sempre dalle prenotazioni (mai numeri scritti a mano)
create or replace view public.v_scadenze with (security_invoker = true) as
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
) t on s.tipo in ('tassa_trimestre','tassa_annuale');
grant select on public.v_scadenze to authenticated;

select private.genera_scadenze();

-- 5. Eventi di Milano -------------------------------------------------------------
create table if not exists public.eventi (
  id uuid primary key default gen_random_uuid(),
  titolo text not null,
  inizio date not null,
  fine date,
  luogo text,
  categoria text not null default 'altro' check (categoria in ('fiera','moda','design','concerto','sport','cultura','festa','altro')),
  impatto text not null default 'medio' check (impatto in ('alto','medio','basso')),
  descrizione text,
  fonte text,
  aggiornato_il timestamptz not null default now(),
  unique (titolo, inizio)
);
create index if not exists eventi_inizio on public.eventi (inizio);
alter table public.eventi enable row level security;
drop policy if exists "admin gestisce eventi" on public.eventi;
create policy "admin gestisce eventi" on public.eventi for all to authenticated
  using ((select private.is_admin())) with check ((select private.is_admin()));
grant select, insert, update, delete on public.eventi to authenticated;

-- 6. Lavori automatici -----------------------------------------------------------
select cron.unschedule(jobname) from cron.job where jobname in ('beeblu-copia-sicurezza','beeblu-scadenze');
select cron.schedule('beeblu-copia-sicurezza', '30 1 * * *', 'select private.copia_di_sicurezza()');
select cron.schedule('beeblu-scadenze', '0 2 1 * *', 'select private.genera_scadenze()');
select private.copia_di_sicurezza();

-- 7. Verifica quotidiana Smoobu ↔ database (funzione "smoobu", serve SMOOBU_API_KEY)
select cron.schedule('beeblu-verifica-smoobu', '20 6 * * *', $c$
  select net.http_post(
    url := 'https://alumoatfcmeosoncyukx.supabase.co/functions/v1/smoobu',
    body := '{"azione":"verifica"}'::jsonb,
    headers := jsonb_build_object('Content-Type','application/json','x-cron-chiave',(select decrypted_secret from vault.decrypted_secrets where name='cron_chiave')),
    timeout_milliseconds := 30000
  );
$c$);
