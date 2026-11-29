-- =============================================================================
-- Self-service account deletion (UK GDPR right to erasure).
-- Deletes the signed-in user's login; every table that references the profile
-- cascades, so their private data goes with it. Enquiries and payments keep
-- their records with the user link cleared (on delete set null).
-- =============================================================================
create or replace function public.delete_my_account()
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  uid uuid := auth.uid();
begin
  if uid is null then
    raise exception 'Not signed in' using errcode = '28000';
  end if;
  delete from auth.users where id = uid;
end $$;

revoke all on function public.delete_my_account() from public, anon;
grant execute on function public.delete_my_account() to authenticated;
