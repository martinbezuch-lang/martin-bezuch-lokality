-- Pozvánky s predvyplneným profilom (admin vytvorí, kamarát otvorí odkaz, odsúhlasí a je prihlásený anonymne)
create table if not exists public.pre_invites (
  token text primary key default replace(gen_random_uuid()::text, '-', ''),
  created_by uuid references public.profiles(id) on delete set null,
  created_at timestamptz not null default now(),
  display_name text not null check (char_length(btrim(display_name)) between 2 and 60),
  gender text check (gender is null or gender in ('M','Z')),
  country text check (country is null or char_length(country) <= 80),
  birth_year int check (birth_year is null or birth_year between 1900 and 2100),
  height_cm numeric check (height_cm is null or height_cm between 80 and 260),
  weight_kg numeric check (weight_kg is null or weight_kg between 20 and 400),
  claimed_by uuid references public.profiles(id) on delete set null,
  claimed_at timestamptz
);
alter table public.pre_invites enable row level security;
drop policy if exists pre_invites_admin on public.pre_invites;
create policy pre_invites_admin on public.pre_invites for all to authenticated
  using (public.is_superadmin()) with check (public.is_superadmin());
revoke all on public.pre_invites from anon;
grant select, insert, delete on public.pre_invites to authenticated;

-- Anonymné prihlásenie nevytvára profil automaticky – vytvorí ho až pozvánka
create or replace function public.handle_new_user()
returns trigger language plpgsql security definer set search_path to '' as $function$
declare v_name text;
begin
  if coalesce(new.is_anonymous, false) then return new; end if;
  v_name := left(coalesce(nullif(trim(new.raw_user_meta_data->>'display_name'), ''),
                          nullif(trim(new.raw_user_meta_data->>'full_name'), ''),
                          split_part(new.email, '@', 1)), 60);
  if char_length(v_name) < 2 then v_name := 'Športovec'; end if;
  insert into public.profiles(id, display_name) values (new.id, v_name);
  return new;
end $function$;

-- Verejné info o pozvánke (bez osobných údajov okrem mena)
create or replace function public.get_pre_invite(p_token text)
returns jsonb language sql security definer set search_path = public stable as $$
  select jsonb_build_object('display_name', i.display_name, 'inviter', p.display_name,
                            'claimed', i.claimed_by is not null,
                            'mine', i.claimed_by is not null and i.claimed_by = auth.uid())
  from pre_invites i left join profiles p on p.id = i.created_by
  where i.token = p_token;
$$;
grant execute on function public.get_pre_invite(text) to anon, authenticated;

-- Prevzatie pozvánky prihláseným (anonymným) používateľom bez profilu
create or replace function public.claim_pre_invite(p_token text)
returns jsonb language plpgsql security definer set search_path = public as $$
declare me uuid := auth.uid(); i pre_invites;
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
