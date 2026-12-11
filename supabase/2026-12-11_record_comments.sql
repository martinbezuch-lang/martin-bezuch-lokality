-- Komentáre pod výsledkami
create table if not exists public.record_comments (
  id uuid primary key default gen_random_uuid(),
  record_id uuid not null references public.records(id) on delete cascade,
  user_id uuid not null references public.profiles(id) on delete cascade,
  body text not null check (char_length(btrim(body)) between 1 and 500),
  created_at timestamptz not null default now(),
  reported_at timestamptz,
  reported_by uuid references public.profiles(id) on delete set null
);
create index if not exists record_comments_record_idx on public.record_comments (record_id, created_at);
create index if not exists record_comments_user_idx on public.record_comments (user_id, created_at);

alter table public.record_comments enable row level security;
drop policy if exists record_comments_read on public.record_comments;
create policy record_comments_read on public.record_comments for select to anon, authenticated using (true);
drop policy if exists record_comments_delete on public.record_comments;
create policy record_comments_delete on public.record_comments for delete to authenticated
  using (user_id = (select auth.uid()) or public.is_superadmin());
revoke all on public.record_comments from anon, authenticated;
grant select (id, record_id, user_id, body, created_at, reported_at) on public.record_comments to anon, authenticated;
grant delete on public.record_comments to authenticated;

alter table public.notification_prefs add column if not exists comments boolean not null default true;

alter table public.notifications drop constraint if exists notifications_type_check;
alter table public.notifications add constraint notifications_type_check check (type = any (array[
  'friend_record','celebrity_record','challenge_invite','challenge_response','challenge_result','event','system',
  'invite_joined','friend_request','friend_accepted','celebrity_decision','celebrity_new','comment']));

-- Pridanie komentára: prihlásený, max 500 znakov, max 5 za minútu.
-- Upozorní autora výsledku a ľudí, ktorí pod ním už komentovali.
create or replace function public.add_record_comment(p_record uuid, p_body text)
returns public.record_comments language plpgsql security definer set search_path = public as $$
declare
  me uuid := auth.uid();
  b text := btrim(coalesce(p_body, ''));
  rec public.records;
  c public.record_comments;
begin
  if me is null then raise exception 'not_authenticated'; end if;
  if not exists (select 1 from profiles where id = me) then raise exception 'no_profile'; end if;
  if char_length(b) < 1 or char_length(b) > 500 then raise exception 'bad_length'; end if;
  select * into rec from records where id = p_record;
  if not found then raise exception 'no_record'; end if;
  if (select count(*) from record_comments where user_id = me and created_at > now() - interval '1 minute') >= 5 then
    raise exception 'rate_limited';
  end if;
  insert into record_comments (record_id, user_id, body) values (p_record, me, b) returning * into c;

  insert into notifications (user_id, type, actor_id, record_id, payload)
  select t.uid, 'comment', me, p_record,
         jsonb_build_object('comment_id', c.id, 'sport_id', rec.sport_id, 'value', rec.value,
                            'owner', t.uid = rec.user_id, 'excerpt', left(b, 80))
  from (
    select rec.user_id as uid
    union
    select distinct rc.user_id from record_comments rc where rc.record_id = p_record
  ) t
  left join notification_prefs np on np.user_id = t.uid
  where t.uid <> me and coalesce(np.comments, true);
  return c;
end $$;
revoke all on function public.add_record_comment(uuid, text) from public;
grant execute on function public.add_record_comment(uuid, text) to authenticated;

-- Nahlásenie komentára
create or replace function public.report_record_comment(p_id uuid)
returns void language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is null then raise exception 'not_authenticated'; end if;
  update record_comments set reported_at = now(), reported_by = auth.uid()
  where id = p_id and reported_at is null and user_id <> auth.uid();
end $$;
revoke all on function public.report_record_comment(uuid) from public;
grant execute on function public.report_record_comment(uuid) to authenticated;

-- Admin: nahlásenie zamietnuť (komentár ostáva)
create or replace function public.clear_comment_report(p_id uuid)
returns void language plpgsql security definer set search_path = public as $$
begin
  if not public.is_superadmin() then raise exception 'forbidden'; end if;
  update record_comments set reported_at = null, reported_by = null where id = p_id;
end $$;
revoke all on function public.clear_comment_report(uuid) from public;
grant execute on function public.clear_comment_report(uuid) to authenticated;
