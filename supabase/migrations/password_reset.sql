-- Admin password reset: lets the server sign a person out of every phone after their password is changed.
-- Only the server (service role) can run it; the app calls the admin-reset-password Edge Function, which checks the caller is an admin.
create or replace function public.revoke_user_sessions(p_user uuid)
returns void language plpgsql security definer set search_path = auth, public as $$
begin
  delete from auth.refresh_tokens where user_id = p_user::text;
  delete from auth.sessions where user_id = p_user;
end $$;
revoke execute on function public.revoke_user_sessions(uuid) from public, anon, authenticated;
grant execute on function public.revoke_user_sessions(uuid) to service_role;
