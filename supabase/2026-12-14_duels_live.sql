-- Súboje v reálnom čase + Elo (fáza 2)
create or replace function public.duel_limit(p_test text) returns int language sql immutable as
$$ select case p_test when 'pocty' then 75 when 'reakcia' then 120 when 'schulte' then 180 when 'mierenie' then 150 else 180 end $$;

create or replace function public.duel_low(p_test text) returns boolean language sql immutable as
$$ select p_test in ('reakcia','schulte','mierenie') $$;

create or replace function public.duel_create(p_test text, p_opponent uuid default null)
returns json language plpgsql security definer set search_path=public as $$
declare d duels;
begin
  if auth.uid() is null then raise exception 'not_logged_in'; end if;
  if p_test not in ('pocty','reakcia','schulte','mierenie') then raise exception 'bad_test'; end if;
  if p_opponent = auth.uid() then raise exception 'self'; end if;
  if p_opponent is not null and not exists (select 1 from friendships where user_id=auth.uid() and friend_id=p_opponent) then raise exception 'not_friend'; end if;
  -- staré nevybavené výzvy toho istého hráča zruš
  update duels set status='cancelled' where challenger=auth.uid() and status='pending' and created_at < now()-interval '30 minutes';
  insert into duels(challenger,opponent,test) values (auth.uid(),p_opponent,p_test) returning * into d;
  if p_opponent is not null then
    insert into notifications(user_id,type,actor_id,payload) values (p_opponent,'duel_invite',auth.uid(),jsonb_build_object('code',d.code,'test',p_test));
  end if;
  return json_build_object('id',d.id,'code',d.code);
end $$;

create or replace function public.duel_join(p_code text)
returns duels language plpgsql security definer set search_path=public as $$
declare d duels;
begin
  if auth.uid() is null then raise exception 'not_logged_in'; end if;
  select * into d from duels where code=p_code for update;
  if d.id is null then raise exception 'not_found'; end if;
  if auth.uid()=d.challenger or auth.uid()=d.opponent then return d; end if;
  if d.opponent is not null then raise exception 'full'; end if;
  if d.status<>'pending' then raise exception 'not_pending'; end if;
  update duels set opponent=auth.uid() where id=d.id returning * into d;
  return d;
end $$;

create or replace function public.duel_start(p_id uuid)
returns duels language plpgsql security definer set search_path=public as $$
declare d duels;
begin
  select * into d from duels where id=p_id for update;
  if d.id is null or auth.uid() not in (d.challenger,coalesce(d.opponent,d.challenger)) then raise exception 'not_found'; end if;
  if d.opponent is null then raise exception 'no_opponent'; end if;
  if d.status='pending' then
    update duels set status='live',started_at=now() where id=p_id returning * into d;
  end if;
  return d;
end $$;

create or replace function public.duel_cancel(p_id uuid)
returns void language plpgsql security definer set search_path=public as $$
begin
  update duels set status='cancelled' where id=p_id and status='pending' and auth.uid() in (challenger,opponent);
end $$;

-- interné: vyhodnotenie a Elo
create or replace function public.duel_settle(p_id uuid, p_winner uuid, p_forfeit uuid default null)
returns duels language plpgsql security definer set search_path=public as $$
declare d duels; ra int; rb int; ea numeric; sa numeric; k int := 32; delta int;
begin
  select * into d from duels where id=p_id for update;
  if d.status<>'live' then return d; end if;
  insert into ratings(user_id) values (d.challenger),(d.opponent) on conflict do nothing;
  select elo into ra from ratings where user_id=d.challenger;
  select elo into rb from ratings where user_id=d.opponent;
  ea := 1/(1+power(10,(rb-ra)/400.0));
  sa := case when p_winner is null then 0.5 when p_winner=d.challenger then 1 else 0 end;
  delta := round(k*(sa-ea));
  update ratings set elo=elo+delta, games=games+1, wins=wins+(sa=1)::int, losses=losses+(sa=0)::int, draws=draws+(sa=0.5)::int, updated_at=now() where user_id=d.challenger;
  update ratings set elo=elo-delta, games=games+1, wins=wins+(sa=0)::int, losses=losses+(sa=1)::int, draws=draws+(sa=0.5)::int, updated_at=now() where user_id=d.opponent;
  update duels set status='done', winner=p_winner, forfeit=p_forfeit, finished_at=now(),
    elo_challenger=ra+delta, elo_opponent=rb-delta, elo_delta=delta where id=p_id returning * into d;
  return d;
end $$;
revoke all on function public.duel_settle(uuid,uuid,uuid) from public, anon, authenticated;

create or replace function public.duel_result(p_id uuid, p_score numeric, p_flagged boolean default false)
returns duels language plpgsql security definer set search_path=public as $$
declare d duels; me_ch boolean; a numeric; b numeric; w uuid;
begin
  select * into d from duels where id=p_id for update;
  if d.id is null or auth.uid() not in (d.challenger,d.opponent) then raise exception 'not_found'; end if;
  if d.status<>'live' then return d; end if;
  me_ch := auth.uid()=d.challenger;
  -- podozrivý výsledok = najhorší možný
  if coalesce(p_flagged,false) or p_score is null then p_score := case when duel_low(d.test) then 999999 else 0 end; end if;
  if me_ch and d.challenger_score is null then update duels set challenger_score=p_score where id=p_id returning * into d;
  elsif not me_ch and d.opponent_score is null then update duels set opponent_score=p_score where id=p_id returning * into d; end if;
  if d.challenger_score is not null and d.opponent_score is not null then
    a := d.challenger_score; b := d.opponent_score;
    w := case when a=b then null when (a<b)=duel_low(d.test) then d.challenger else d.opponent end;
    d := duel_settle(p_id, w, null);
  end if;
  return d;
end $$;

-- kto sa po časovom limite neozval, prehráva; aj vzdanie sa (p_resign)
create or replace function public.duel_claim(p_id uuid, p_resign boolean default false)
returns duels language plpgsql security definer set search_path=public as $$
declare d duels; me uuid := auth.uid(); other uuid; my_score numeric; other_score numeric;
begin
  select * into d from duels where id=p_id;
  if d.id is null or me not in (d.challenger,d.opponent) then raise exception 'not_found'; end if;
  if d.status<>'live' then return d; end if;
  other := case when me=d.challenger then d.opponent else d.challenger end;
  if p_resign then return duel_settle(p_id, other, me); end if;
  my_score := case when me=d.challenger then d.challenger_score else d.opponent_score end;
  other_score := case when me=d.challenger then d.opponent_score else d.challenger_score end;
  if other_score is null and now() > d.started_at + make_interval(secs => duel_limit(d.test)+60) then
    if my_score is null then return d; end if;
    return duel_settle(p_id, me, other);
  end if;
  return d;
end $$;

create or replace function public.elo_board(p_limit int default 50)
returns table(user_id uuid, name text, country text, elo int, games int, wins int, losses int, draws int)
language sql stable security definer set search_path=public as $$
  select r.user_id,
    case when p.name_display='nick' and coalesce(btrim(p.nickname),'')<>'' then p.nickname else p.display_name end,
    p.country, r.elo, r.games, r.wins, r.losses, r.draws
  from ratings r join profiles p on p.id=r.user_id where r.games>0
  order by r.elo desc, r.games desc limit greatest(1,least(p_limit,200))
$$;

create or replace function public.duel_names(p_id uuid)
returns table(user_id uuid, name text, country text, elo int)
language sql stable security definer set search_path=public as $$
  select p.id, case when p.name_display='nick' and coalesce(btrim(p.nickname),'')<>'' then p.nickname else p.display_name end,
    p.country, coalesce(r.elo,1000)
  from duels d join profiles p on p.id in (d.challenger,d.opponent) left join ratings r on r.user_id=p.id
  where d.id=p_id and auth.uid() in (d.challenger,d.opponent)
$$;

revoke all on function public.duel_create(text,uuid), public.duel_join(text), public.duel_start(uuid), public.duel_cancel(uuid), public.duel_result(uuid,numeric,boolean), public.duel_claim(uuid,boolean), public.duel_names(uuid) from public, anon;
grant execute on function public.duel_create(text,uuid), public.duel_join(text), public.duel_start(uuid), public.duel_cancel(uuid), public.duel_result(uuid,numeric,boolean), public.duel_claim(uuid,boolean), public.duel_names(uuid) to authenticated;
grant execute on function public.elo_board(int) to anon, authenticated;

create or replace function public.duel_friends()
returns table(user_id uuid, name text, country text, online boolean, elo int)
language sql stable security definer set search_path=public as $$
  select p.id, case when p.name_display='nick' and coalesce(btrim(p.nickname),'')<>'' then p.nickname else p.display_name end,
    p.country, coalesce(p.last_seen_at > now()-interval '5 minutes',false), coalesce(r.elo,1000)
  from friendships f join profiles p on p.id=f.friend_id left join ratings r on r.user_id=p.id
  where f.user_id=auth.uid()
  order by p.last_seen_at desc nulls last
$$;
revoke all on function public.duel_friends() from public, anon;
grant execute on function public.duel_friends() to authenticated;

-- ===== Úprava: Elo iba z desaťbojového súboja (migrácia duels_decathlon_elo) =====
-- duels: step_c, step_o, res_c, res_o, last_c, last_o; duel_create povoľuje 'desatboj';
-- duel_settle mení Elo len pre test='desatboj'; nová duel_dec_step(p_id,p_test,p_value,p_flagged);
-- duel_claim: v desaťboji prehráva ten, kto je pozadu a 5 minút neurobil pokrok.
-- Plné znenie je v histórii migrácií Supabase (duels_decathlon_elo).
