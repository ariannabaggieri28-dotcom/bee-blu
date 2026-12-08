-- Ruoli: la proprietaria invita/rimuove collaboratori; i collaboratori gestiscono i dati ma non gli accessi.
alter table public.amministratori add column if not exists ruolo text not null default 'collaboratore' check (ruolo in ('proprietaria','collaboratore'));
alter table public.amministratori add column if not exists nome text;
update public.amministratori set ruolo = 'proprietaria' where lower(email) = 'ariannabaggieri28@gmail.com';
create unique index if not exists amministratori_email_lower on public.amministratori (lower(email));
create or replace function private.is_proprietaria() returns boolean
language sql stable security definer set search_path = '' as $$
  select exists (select 1 from public.amministratori a
    where a.ruolo = 'proprietaria' and lower(a.email) = lower(coalesce(auth.jwt() ->> 'email', '')));
$$;
revoke all on function private.is_proprietaria() from public, anon;
grant execute on function private.is_proprietaria() to authenticated;
drop policy if exists "proprietaria invita" on public.amministratori;
create policy "proprietaria invita" on public.amministratori for insert to authenticated
  with check ((select private.is_proprietaria()) and ruolo = 'collaboratore');
drop policy if exists "proprietaria rimuove" on public.amministratori;
create policy "proprietaria rimuove" on public.amministratori for delete to authenticated
  using ((select private.is_proprietaria()) and ruolo = 'collaboratore');
grant insert, delete on public.amministratori to authenticated;
