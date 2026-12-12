-- Meno, priezvisko, prezývka a voľba, čo sa zobrazuje v rebríčkoch
alter table public.profiles add column if not exists nickname text;
alter table public.profiles add column if not exists name_display text not null default 'name';
alter table public.profiles drop constraint if exists profiles_name_display_chk;
alter table public.profiles add constraint profiles_name_display_chk check (name_display in ('name','nick'));
alter table public.profiles drop constraint if exists profiles_nickname_len_chk;
alter table public.profiles add constraint profiles_nickname_len_chk check (nickname is null or char_length(btrim(nickname)) between 2 and 30);
create unique index if not exists profiles_nickname_uq on public.profiles (lower(btrim(nickname))) where nickname is not null;

-- Skutočné meno: vidí ho len vlastník a superadmin
create table if not exists public.profile_private (
  id uuid primary key references public.profiles(id) on delete cascade,
  first_name text check (first_name is null or char_length(first_name) <= 30),
  last_name text check (last_name is null or char_length(last_name) <= 40),
  updated_at timestamptz not null default now()
);
alter table public.profile_private enable row level security;
drop policy if exists profile_private_read on public.profile_private;
create policy profile_private_read on public.profile_private for select to authenticated
  using (id = (select auth.uid()) or public.is_superadmin());
revoke all on public.profile_private from anon;
grant select on public.profile_private to authenticated;

alter table public.pre_invites add column if not exists first_name text;
alter table public.pre_invites add column if not exists last_name text;
alter table public.pre_invites add column if not exists nickname text;
alter table public.pre_invites add column if not exists name_display text not null default 'nick';

-- Jednoduchý filter nevhodných prezývok
create or replace function public.is_bad_nick(p text)
returns boolean language sql immutable as $$
  select translate(lower(coalesce(p, '')), 'áäčďéěíĺľňóôŕřšťúůýž', 'aacdeeillnoorrstuuyz')
    ~ '(kokot|pic[ae]|picu|kurv|jeba|jebe|jebn|zmrd|mrdk|chuj|hovn|curak|debil|kreten|fuck|shit|bitch|cunt|dick|nigg|hitler|nazi|porn|penis|vagin)';
$$;

create or replace function public.nickname_available(p_nick text, p_except uuid default null)
returns boolean language sql security definer set search_path = public stable as $$
  select not exists (select 1 from profiles where nickname is not null and lower(btrim(nickname)) = lower(btrim(p_nick)) and (p_except is null or id <> p_except))
     and not exists (select 1 from pre_invites where claimed_by is null and nickname is not null and lower(btrim(nickname)) = lower(btrim(p_nick)));
$$;
grant execute on function public.nickname_available(text, uuid) to anon, authenticated;

-- Spoločná logika: uloží mená a prepočíta verejné display_name
create or replace function public.apply_names(p_id uuid, p_first text, p_last text, p_nick text, p_display text)
returns text language plpgsql security definer set search_path = public as $$
declare
  f text := nullif(btrim(coalesce(p_first, '')), '');
  l text := nullif(btrim(coalesce(p_last, '')), '');
  n text := nullif(btrim(coalesce(p_nick, '')), '');
  d text := case when p_display = 'nick' then 'nick' else 'name' end;
  disp text;
begin
  if f is not null and char_length(f) > 30 then raise exception 'bad_length'; end if;
  if l is not null and char_length(l) > 40 then raise exception 'bad_length'; end if;
  if n is not null and (char_length(n) < 2 or char_length(n) > 30) then raise exception 'nick_length'; end if;
  if n is not null and public.is_bad_nick(n) then raise exception 'nick_bad'; end if;
  if n is not null and exists (select 1 from profiles where nickname is not null and lower(btrim(nickname)) = lower(n) and id <> p_id) then raise exception 'nick_taken'; end if;
  if d = 'nick' and n is null then raise exception 'nick_required'; end if;
  if d = 'name' and (f is null or l is null) then raise exception 'name_required'; end if;
  disp := left(case when d = 'nick' then n else f || ' ' || l end, 60);
  if char_length(disp) < 2 then raise exception 'bad_length'; end if;
  insert into profile_private (id, first_name, last_name) values (p_id, f, l)
    on conflict (id) do update set first_name = excluded.first_name, last_name = excluded.last_name, updated_at = now();
  update profiles set nickname = n, name_display = d, display_name = disp where id = p_id;
  return disp;
end $$;
revoke all on function public.apply_names(uuid, text, text, text, text) from public, anon, authenticated;

create or replace function public.set_my_names(p_first text, p_last text, p_nick text, p_display text)
returns text language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is null then raise exception 'not_authenticated'; end if;
  if not exists (select 1 from profiles where id = auth.uid()) then raise exception 'no_profile'; end if;
  return public.apply_names(auth.uid(), p_first, p_last, p_nick, p_display);
end $$;
revoke all on function public.set_my_names(text, text, text, text) from public;
grant execute on function public.set_my_names(text, text, text, text) to authenticated;

-- Admin: zmena / zrušenie prezývky
create or replace function public.admin_set_nickname(p_id uuid, p_nick text)
returns text language plpgsql security definer set search_path = public as $$
declare pr profiles; pv profile_private; n text := nullif(btrim(coalesce(p_nick, '')), '');
begin
  if not public.is_superadmin() then raise exception 'forbidden'; end if;
  select * into pr from profiles where id = p_id;
  if not found then raise exception 'no_profile'; end if;
  select * into pv from profile_private where id = p_id;
  if n is null then
    if pv.first_name is not null and pv.last_name is not null then
      return public.apply_names(p_id, pv.first_name, pv.last_name, null, 'name');
    end if;
    update profiles set nickname = null, name_display = 'name' where id = p_id;
    return pr.display_name;
  end if;
  return public.apply_names(p_id, pv.first_name, pv.last_name, n, case when pr.name_display = 'nick' or pv.first_name is null or pv.last_name is null then 'nick' else 'name' end);
end $$;
revoke all on function public.admin_set_nickname(uuid, text) from public;
grant execute on function public.admin_set_nickname(uuid, text) to authenticated;

-- Pozvánka: prevzatie s menami a prezývkou
create or replace function public.claim_pre_invite(p_token text)
returns jsonb language plpgsql security definer set search_path = public as $$
declare me uuid := auth.uid(); i pre_invites; n text;
begin
  if me is null then raise exception 'not_authenticated'; end if;
  select * into i from pre_invites where token = p_token for update;
  if not found then raise exception 'no_invite'; end if;
  if i.claimed_by is not null then
    if i.claimed_by = me then return jsonb_build_object('ok', true); end if;
    raise exception 'already_claimed';
  end if;
  if exists (select 1 from profiles where id = me) then raise exception 'has_profile'; end if;
  insert into profiles (id, display_name, gender, country, birth_year, height_cm, weight_kg, consent_at, consent_version)
  values (me, btrim(i.display_name), i.gender, i.country, i.birth_year, i.height_cm, i.weight_kg, now(), '2026-11');
  n := nullif(btrim(coalesce(i.nickname, '')), '');
  if n is not null and exists (select 1 from profiles where nickname is not null and lower(btrim(nickname)) = lower(n)) then
    n := left(n, 26) || ' ' || (10 + floor(random() * 90))::int;
  end if;
  if n is not null or (i.first_name is not null and i.last_name is not null) then
    perform public.apply_names(me, i.first_name, i.last_name, n,
      case when n is not null and (i.name_display = 'nick' or i.first_name is null or i.last_name is null) then 'nick' else 'name' end);
  end if;
  update pre_invites set claimed_by = me, claimed_at = now() where token = p_token;
  if i.created_by is not null and i.created_by <> me then
    insert into friendships (user_id, friend_id) values (me, i.created_by), (i.created_by, me) on conflict do nothing;
    if not exists (select 1 from friend_requests where (from_id = i.created_by and to_id = me) or (from_id = me and to_id = i.created_by)) then
      insert into friend_requests (from_id, to_id, status) values (i.created_by, me, 'accepted');
    end if;
    insert into notifications (user_id, type, actor_id, payload) values (i.created_by, 'invite_joined', me, '{}'::jsonb);
  end if;
  return jsonb_build_object('ok', true);
end $$;
revoke all on function public.claim_pre_invite(text) from public;
grant execute on function public.claim_pre_invite(text) to authenticated;
