-- Desaťboj + súboje + Elo (fáza 1: desaťboj; tabuľky súbojov a Elo pripravené pre fázu 2)

create table if not exists public.decathlons(
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null references public.profiles(id) on delete cascade,
  device text check (device in ('mouse','touch')),
  status text not null default 'running' check (status in ('running','done','abandoned')),
  step int not null default 0,
  results jsonb not null default '{}'::jsonb,
  total int not null default 0,
  started_at timestamptz not null default now(),
  finished_at timestamptz
);
create index if not exists decathlons_done_idx on public.decathlons(status,total desc);
alter table public.decathlons enable row level security;
create policy dec_read on public.decathlons for select using (status='done' or user_id=auth.uid() or public.is_superadmin());
grant select on public.decathlons to anon, authenticated;

create or replace function public.dec_order() returns text[] language sql immutable as
$$ select array['reakcia','gonogo','mierenie','schulte','farby','cisla','vizualna','simpanz','pocty','rotacia'] $$;

-- body 0–100: lineárne medzi hodnotou za 0 bodov (lo) a za 100 bodov (hi)
create or replace function public.dec_points(p_test text, p_v numeric) returns int language plpgsql immutable as $$
declare lo numeric; hi numeric; x numeric;
begin
  select a,b into lo,hi from (values
    ('reakcia',450,180),('gonogo',600,280),('mierenie',700,330),('schulte',45,12),('farby',5,28),
    ('cisla',3,14),('vizualna',3,15),('simpanz',3,15),('pocty',5,40),('rotacia',0,40)) t(k,a,b) where k=p_test;
  if lo is null or p_v is null then return 0; end if;
  x := (p_v-lo)/(hi-lo);
  return greatest(0,least(100,round(100*x)))::int;
end $$;

create or replace function public.decathlon_start(p_device text) returns uuid
language plpgsql security definer set search_path=public as $$
declare v uuid;
begin
  if auth.uid() is null then raise exception 'not_logged_in'; end if;
  update decathlons set status='abandoned' where user_id=auth.uid() and status='running';
  insert into decathlons(user_id,device) values (auth.uid(), case when p_device in ('mouse','touch') then p_device end) returning id into v;
  return v;
end $$;

create or replace function public.decathlon_step(p_id uuid, p_test text, p_value numeric, p_flagged boolean default false)
returns json language plpgsql security definer set search_path=public as $$
declare d decathlons; ord text[] := dec_order(); pts int;
begin
  select * into d from decathlons where id=p_id for update;
  if d.id is null or d.user_id<>auth.uid() then raise exception 'not_found'; end if;
  if d.status<>'running' then raise exception 'not_running'; end if;
  if d.started_at < now()-interval '24 hours' then update decathlons set status='abandoned' where id=p_id; raise exception 'expired'; end if;
  if ord[d.step+1] is distinct from p_test then raise exception 'wrong_step'; end if;
  pts := case when coalesce(p_flagged,false) then 0 else dec_points(p_test,p_value) end;
  update decathlons set step=step+1,
    results=results||jsonb_build_object(p_test,jsonb_build_object('v',p_value,'p',pts,'f',coalesce(p_flagged,false))),
    total=total+pts,
    status=case when step+1>=10 then 'done' else status end,
    finished_at=case when step+1>=10 then now() end
  where id=p_id returning * into d;
  return json_build_object('pts',pts,'total',d.total,'step',d.step,'done',d.status='done');
end $$;

create or replace function public.decathlon_board(p_device text default null, p_limit int default 50)
returns table(user_id uuid, name text, country text, gender text, total int, device text, finished_at timestamptz)
language sql stable security definer set search_path=public as $$
  select * from (
  select distinct on (d.user_id) d.user_id,
    case when p.name_display='nick' and coalesce(btrim(p.nickname),'')<>'' then p.nickname else p.display_name end as name,
    p.country, p.gender, d.total, d.device, d.finished_at
  from decathlons d join profiles p on p.id=d.user_id
  where d.status='done' and (p_device is null or d.device=p_device)
  order by d.user_id, d.total desc, d.finished_at) x
  order by total desc, finished_at limit greatest(1,least(p_limit,200))
$$;

revoke all on function public.decathlon_start(text) from public, anon;
revoke all on function public.decathlon_step(uuid,text,numeric,boolean) from public, anon;
grant execute on function public.decathlon_start(text) to authenticated;
grant execute on function public.decathlon_step(uuid,text,numeric,boolean) to authenticated;
grant execute on function public.decathlon_board(text,int) to anon, authenticated;
grant execute on function public.dec_points(text,numeric) to anon, authenticated;
grant execute on function public.dec_order() to anon, authenticated;

-- ===== Súboje a Elo (fáza 2) =====
create table if not exists public.ratings(
  user_id uuid primary key references public.profiles(id) on delete cascade,
  elo int not null default 1000,
  games int not null default 0, wins int not null default 0, losses int not null default 0, draws int not null default 0,
  updated_at timestamptz not null default now()
);
alter table public.ratings enable row level security;
create policy ratings_read on public.ratings for select using (true);
grant select on public.ratings to anon, authenticated;

create table if not exists public.duels(
  id uuid primary key default gen_random_uuid(),
  code text unique not null default substr(md5(gen_random_uuid()::text),1,8),
  challenger uuid not null references public.profiles(id) on delete cascade,
  opponent uuid references public.profiles(id) on delete cascade,
  test text not null,
  seed int not null default floor(random()*2147483647)::int,
  status text not null default 'pending' check (status in ('pending','live','done','cancelled')),
  challenger_score numeric, opponent_score numeric,
  winner uuid, forfeit uuid,
  elo_challenger int, elo_opponent int, elo_delta int,
  created_at timestamptz not null default now(), started_at timestamptz, finished_at timestamptz
);
create index if not exists duels_players_idx on public.duels(challenger,opponent,status);
alter table public.duels enable row level security;
create policy duels_read on public.duels for select using (auth.uid() in (challenger,opponent) or status='done' or public.is_superadmin());
grant select on public.duels to authenticated;
