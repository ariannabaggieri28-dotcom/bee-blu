-- Solo le email in public.amministratori possono creare un account.
create or replace function private.solo_amministratori_signup() returns trigger
language plpgsql security definer set search_path = '' as $$
begin
  if not exists (select 1 from public.amministratori a where lower(a.email) = lower(new.email)) then
    raise exception 'Registrazione non consentita';
  end if;
  return new;
end $$;
revoke all on function private.solo_amministratori_signup() from public, anon, authenticated;
drop trigger if exists solo_amministratori_signup on auth.users;
create trigger solo_amministratori_signup before insert on auth.users
for each row execute function private.solo_amministratori_signup();
