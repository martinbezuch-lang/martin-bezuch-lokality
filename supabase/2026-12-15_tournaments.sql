-- Turnaje (fáza 1: základ + KO pavúk) a Elo po disciplínach.
-- Všetko nové; existujúce tabuľky a funkcie sa nemenia.
-- Stránka Turnaje aj Elo rebríčky sú skryté, kým ich superadmin nezverejní (tour_settings).
-- Čítanie aj zápis idú iba cez funkcie nižšie (security definer); tabuľky nemajú priame práva.

-- ---------- nastavenia viditeľnosti ----------
create table if not exists public.tour_settings(
  id int primary key default 1 check (id = 1),
  tournaments_public boolean not null default false,
  ratings_public boolean not null default false,
  updated_at timestamptz not null default now()
);
insert into public.tour_settings(id) values (1) on conflict do nothing;
alter table public.tour_settings enable row level security;

create or replace function public.tour_can_see() returns boolean
language sql stable security definer set search_path = public as $$
  select coalesce((select tournaments_public from tour_settings where id = 1), false) or coalesce(public.is_superadmin(), false)
$$;

create or replace function public.tour_settings_get() returns json
language sql stable security definer set search_path = public as $$
  select json_build_object(
    'tournaments_public', s.tournaments_public,
    'ratings_public', s.ratings_public,
    'admin', coalesce(public.is_superadmin(), false))
  from tour_settings s where s.id = 1
$$;

create or replace function public.tour_set_flags(p_tournaments boolean, p_ratings boolean) returns json
language plpgsql security definer set search_path = public as $$
begin
  if not coalesce(public.is_superadmin(), false) then raise exception 'forbidden'; end if;
  update tour_settings set
    tournaments_public = coalesce(p_tournaments, tournaments_public),
    ratings_public = coalesce(p_ratings, ratings_public),
    updated_at = now()
  where id = 1;
  return public.tour_settings_get();
end $$;

-- ---------- testy povolené v turnajoch ----------
-- Len testy s pevným časom alebo so stropom úrovne (strop rieši klient cez CAP).
-- Zariadením ovplyvnené testy (reakcia, gonogo, mierenie, klikanie, písanie) tu nie sú.
create or replace function public.tour_tests() returns text[] language sql immutable as
$$ select array['pocty','stroop','anagramy','skcz','vybrane','rotacia','schulte','pismeno','cas','uhol','ciara','bodky','farby','cisla','vizualna','simpanz'] $$;

-- jazykové testy (slovenčina/čeština) – do mixu len ak to admin povolí
create or replace function public.tour_lang_tests() returns text[] language sql immutable as
$$ select array['anagramy','skcz','vybrane'] $$;

-- nižší výsledok = lepší
create or replace function public.tour_low(p_test text) returns boolean language sql immutable as
$$ select p_test in ('schulte','pismeno','cas','uhol','ciara','bodky') $$;

-- koľko sekúnd má hráč na jednu hru, kým ju súper môže uznať za prehratú (+60 s rezerva v tour_claim)
create or replace function public.tour_limit(p_test text) returns int language sql immutable as
$$ select case p_test
  when 'pocty' then 75 when 'stroop' then 45 when 'anagramy' then 75 when 'skcz' then 60 when 'vybrane' then 60
  when 'rotacia' then 75 when 'schulte' then 180 when 'pismeno' then 180 when 'cas' then 120 when 'uhol' then 120
  when 'ciara' then 120 when 'bodky' then 120 else 300 end $$;

-- ---------- tabuľky ----------
create table if not exists public.tournaments(
  id uuid primary key default gen_random_uuid(),
  code text not null unique default upper(substr(md5(gen_random_uuid()::text), 1, 6)),
  name text not null check (char_length(btrim(name)) between 2 and 80),
  kind text not null default 'ko' check (kind in ('ko','swiss','groups','stream')),
  mode text not null default 'single' check (mode in ('single','mix')),
  test text,
  lang_tests boolean not null default true,
  tests text[] not null default '{}',
  games int not null default 5 check (games between 1 and 9),
  status text not null default 'registration' check (status in ('registration','running','done','cancelled')),
  starts_at timestamptz not null,
  rounds int,
  winner uuid references public.profiles(id),
  note text,
  created_by uuid references public.profiles(id),
  created_at timestamptz not null default now(),
  started_at timestamptz,
  finished_at timestamptz
);
create index if not exists tournaments_status_idx on public.tournaments(status, starts_at desc);
alter table public.tournaments enable row level security;

create table if not exists public.tour_players(
  tournament_id uuid not null references public.tournaments(id) on delete cascade,
  user_id uuid not null references public.profiles(id) on delete cascade,
  joined_at timestamptz not null default now(),
  primary key (tournament_id, user_id)
);
alter table public.tour_players enable row level security;

create table if not exists public.tour_matches(
  id uuid primary key default gen_random_uuid(),
  tournament_id uuid not null references public.tournaments(id) on delete cascade,
  round int not null,
  slot int not null,
  a uuid references public.profiles(id),
  b uuid references public.profiles(id),
  test text not null,
  seed int not null default floor(random() * 2000000000)::int,
  status text not null default 'waiting' check (status in ('waiting','ready','done')),
  bye boolean not null default false,
  res_a numeric[] not null default '{}',
  res_b numeric[] not null default '{}',
  ga numeric not null default 0,
  gb numeric not null default 0,
  sa numeric not null default 0,
  sb numeric not null default 0,
  last_a timestamptz,
  last_b timestamptz,
  ready_at timestamptz,
  winner uuid references public.profiles(id),
  forfeit uuid references public.profiles(id),
  elo_delta int,
  finished_at timestamptz,
  unique (tournament_id, round, slot)
);
create index if not exists tour_matches_a_idx on public.tour_matches(a, status);
create index if not exists tour_matches_b_idx on public.tour_matches(b, status);
alter table public.tour_matches enable row level security;

-- Elo zvlášť pre každú disciplínu
create table if not exists public.tour_ratings(
  user_id uuid not null references public.profiles(id) on delete cascade,
  test text not null,
  elo int not null default 1000,
  games int not null default 0,
  wins int not null default 0,
  losses int not null default 0,
  draws int not null default 0,
  updated_at timestamptz not null default now(),
  primary key (user_id, test)
);
create index if not exists tour_ratings_test_idx on public.tour_ratings(test, elo desc);
alter table public.tour_ratings enable row level security;

-- ---------- pomocné ----------
create or replace function public.tour_name(p_user uuid) returns text
language sql stable security definer set search_path = public as $$
  select case when p.name_display = 'nick' and coalesce(btrim(p.nickname), '') <> '' then p.nickname else p.display_name end
  from profiles p where p.id = p_user
$$;

-- ---------- správa (superadmin) ----------
create or replace function public.tour_create(p_name text, p_kind text, p_mode text, p_test text, p_starts_at timestamptz, p_lang_tests boolean default true)
returns json language plpgsql security definer set search_path = public as $$
declare t tournaments;
begin
  if not coalesce(public.is_superadmin(), false) then raise exception 'forbidden'; end if;
  if p_kind is distinct from 'ko' then raise exception 'kind_not_ready'; end if;
  if p_mode not in ('single','mix') then raise exception 'bad_mode'; end if;
  if p_mode = 'single' and (p_test is null or not (p_test = any(tour_tests()))) then raise exception 'bad_test'; end if;
  if p_starts_at is null or p_starts_at < now() - interval '1 minute' or p_starts_at > now() + interval '60 days' then raise exception 'bad_start'; end if;
  insert into tournaments(name, kind, mode, test, lang_tests, starts_at, created_by)
    values (btrim(p_name), p_kind, p_mode, case when p_mode = 'single' then p_test end, coalesce(p_lang_tests, true), p_starts_at, auth.uid())
    returning * into t;
  return json_build_object('id', t.id, 'code', t.code);
end $$;

create or replace function public.tour_cancel(p_id uuid) returns void
language plpgsql security definer set search_path = public as $$
begin
  if not coalesce(public.is_superadmin(), false) then raise exception 'forbidden'; end if;
  update tournaments set status = 'cancelled', finished_at = now(), note = 'admin'
    where id = p_id and status in ('registration','running');
end $$;

-- admin môže presunúť začiatok (napr. spustiť hneď)
create or replace function public.tour_set_start(p_id uuid, p_starts_at timestamptz) returns void
language plpgsql security definer set search_path = public as $$
begin
  if not coalesce(public.is_superadmin(), false) then raise exception 'forbidden'; end if;
  update tournaments set starts_at = greatest(p_starts_at, now()) where id = p_id and status = 'registration';
end $$;

-- ---------- prihlasovanie ----------
create or replace function public.tour_join(p_code text) returns json
language plpgsql security definer set search_path = public as $$
declare t tournaments;
begin
  if auth.uid() is null then raise exception 'not_logged_in'; end if;
  if not tour_can_see() then raise exception 'not_found'; end if;
  select * into t from tournaments where code = upper(p_code);
  if t.id is null then raise exception 'not_found'; end if;
  if t.status <> 'registration' or now() >= t.starts_at then raise exception 'closed'; end if;
  if not exists (select 1 from profiles where id = auth.uid() and consent_at is not null) then raise exception 'no_profile'; end if;
  insert into tour_players(tournament_id, user_id) values (t.id, auth.uid()) on conflict do nothing;
  return json_build_object('ok', true);
end $$;

create or replace function public.tour_leave(p_code text) returns json
language plpgsql security definer set search_path = public as $$
declare t tournaments;
begin
  if auth.uid() is null then raise exception 'not_logged_in'; end if;
  select * into t from tournaments where code = upper(p_code);
  if t.id is null then raise exception 'not_found'; end if;
  if t.status <> 'registration' then raise exception 'closed'; end if;
  delete from tour_players where tournament_id = t.id and user_id = auth.uid();
  return json_build_object('ok', true);
end $$;

-- ---------- losovanie KO ----------
-- Pavúk má veľkosť najbližšej mocniny 2. Chýbajúci hráči = voľné žreby, len v 1. kole,
-- rozložené rovnomerne po pavúku. Od 2. kola má každý súpera.
create or replace function public.tour_ko_place(p_tid uuid, p_round int, p_slot int, p_player uuid) returns void
language plpgsql security definer set search_path = public as $$
declare t tournaments; m tour_matches;
begin
  select * into t from tournaments where id = p_tid;
  if p_round > t.rounds then
    update tournaments set status = 'done', winner = p_player, finished_at = now() where id = p_tid;
    return;
  end if;
  insert into tour_matches(tournament_id, round, slot, test)
    values (p_tid, p_round, p_slot / 2, t.tests[p_round])
    on conflict (tournament_id, round, slot) do nothing;
  select * into m from tour_matches where tournament_id = p_tid and round = p_round and slot = p_slot / 2 for update;
  if p_slot % 2 = 0 then update tour_matches set a = p_player where id = m.id;
  else update tour_matches set b = p_player where id = m.id; end if;
  update tour_matches set status = 'ready', ready_at = now()
    where id = m.id and a is not null and b is not null and status = 'waiting';
end $$;

create or replace function public.tour_tick(p_id uuid) returns void
language plpgsql security definer set search_path = public as $$
declare t tournaments; n int; p int; r int; byes int; ids uuid[]; pool text[]; tl text[]; i int; k int;
  half int; bye_slots int[] := '{}'; pi int := 1; m_id uuid;
begin
  select * into t from tournaments where id = p_id for update;
  if t.id is null or t.status <> 'registration' or now() < t.starts_at then return; end if;
  select count(*) into n from tour_players where tournament_id = p_id;
  if n < 2 then
    update tournaments set status = 'cancelled', finished_at = now(), note = 'few_players' where id = p_id;
    return;
  end if;
  p := 2; r := 1;
  while p < n loop p := p * 2; r := r + 1; end loop;
  byes := p - n; half := p / 2;
  -- testy pre kolá
  if t.mode = 'single' then
    tl := array_fill(t.test, array[r]);
  else
    pool := case when t.lang_tests then tour_tests()
      else array(select x from unnest(tour_tests()) x where not (x = any(tour_lang_tests()))) end;
    tl := '{}';
    while coalesce(array_length(tl, 1), 0) < r loop
      tl := tl || array(select x from unnest(pool) x order by random());
    end loop;
    tl := tl[1:r];
  end if;
  update tournaments set status = 'running', started_at = now(), rounds = r, tests = tl where id = p_id;
  -- náhodné poradie hráčov
  select array_agg(user_id order by random()) into ids from tour_players where tournament_id = p_id;
  -- sloty 1. kola s voľným žrebom, rovnomerne rozložené
  for i in 0 .. byes - 1 loop
    bye_slots := bye_slots || ((i * half) / byes);
  end loop;
  for k in 0 .. half - 1 loop
    if k = any(bye_slots) then
      insert into tour_matches(tournament_id, round, slot, a, test, status, bye, winner, finished_at)
        values (p_id, 1, k, ids[pi], tl[1], 'done', true, ids[pi], now());
      pi := pi + 1;
    else
      insert into tour_matches(tournament_id, round, slot, a, b, test, status, ready_at)
        values (p_id, 1, k, ids[pi], ids[pi + 1], tl[1], 'ready', now());
      pi := pi + 2;
    end if;
  end loop;
  -- víťazi voľných žrebov rovno do 2. kola
  for k in 0 .. half - 1 loop
    if k = any(bye_slots) then
      perform tour_ko_place(p_id, 2, k, (select winner from tour_matches where tournament_id = p_id and round = 1 and slot = k));
    end if;
  end loop;
end $$;

-- ---------- vyhodnotenie zápasu + Elo po disciplínach ----------
create or replace function public.tour_settle(p_match uuid, p_forfeit uuid default null) returns void
language plpgsql security definer set search_path = public as $$
declare m tour_matches; t tournaments; ra int; rb int; ea numeric; s numeric; d int; w uuid;
begin
  select * into m from tour_matches where id = p_match for update;
  if m.status <> 'ready' then return; end if;
  select * into t from tournaments where id = m.tournament_id;
  if p_forfeit is not null then
    w := case when p_forfeit = m.a then m.b else m.a end;
    s := case when w = m.a then 1 else 0 end;
  else
    s := case when m.ga > m.gb then 1 when m.ga < m.gb then 0 else 0.5 end;
    -- postupujúci: viac vyhratých hier, potom lepší súčet výsledkov, potom los podľa seedu
    w := case
      when m.ga > m.gb then m.a when m.gb > m.ga then m.b
      when m.sa <> m.sb then case when (m.sa < m.sb) = tour_low(m.test) then m.a else m.b end
      when m.seed % 2 = 0 then m.a else m.b end;
  end if;
  insert into tour_ratings(user_id, test) values (m.a, m.test), (m.b, m.test) on conflict do nothing;
  select elo into ra from tour_ratings where user_id = m.a and test = m.test;
  select elo into rb from tour_ratings where user_id = m.b and test = m.test;
  ea := 1 / (1 + power(10, (rb - ra) / 400.0));
  d := round(32 * (s - ea));
  update tour_ratings set elo = elo + d, games = games + 1, wins = wins + (s = 1)::int, losses = losses + (s = 0)::int,
    draws = draws + (s = 0.5)::int, updated_at = now() where user_id = m.a and test = m.test;
  update tour_ratings set elo = elo - d, games = games + 1, wins = wins + (s = 0)::int, losses = losses + (s = 1)::int,
    draws = draws + (s = 0.5)::int, updated_at = now() where user_id = m.b and test = m.test;
  update tour_matches set status = 'done', winner = w, forfeit = p_forfeit, elo_delta = d, finished_at = now() where id = m.id;
  if t.kind = 'ko' and t.status = 'running' then
    perform tour_ko_place(t.id, m.round + 1, m.slot, w);
  end if;
end $$;

-- výsledok jednej hry; hrá sa synchrónne: hru g môžeš odoslať, až keď súper dohral hru g-1
create or replace function public.tour_game(p_match uuid, p_game int, p_score numeric, p_flagged boolean default false) returns json
language plpgsql security definer set search_path = public as $$
declare m tour_matches; t tournaments; me_a boolean; worst numeric; ma int; mb int;
begin
  select * into m from tour_matches where id = p_match for update;
  if m.id is null or auth.uid() is null or auth.uid() not in (m.a, m.b) then raise exception 'not_found'; end if;
  if m.status <> 'ready' then return tour_match(p_match); end if;
  select * into t from tournaments where id = m.tournament_id;
  me_a := auth.uid() = m.a;
  ma := coalesce(array_length(m.res_a, 1), 0); mb := coalesce(array_length(m.res_b, 1), 0);
  if p_game <> (case when me_a then ma else mb end) then return tour_match(p_match); end if;
  if p_game >= t.games then return tour_match(p_match); end if;
  if p_game > (case when me_a then mb else ma end) then raise exception 'wait_opponent'; end if;
  worst := case when tour_low(m.test) then 999999 else 0 end;
  if coalesce(p_flagged, false) or p_score is null or p_score < 0 then p_score := worst; end if;
  if me_a then update tour_matches set res_a = res_a || p_score, last_a = now() where id = m.id returning * into m;
  else update tour_matches set res_b = res_b || p_score, last_b = now() where id = m.id returning * into m; end if;
  perform tour_score(m.id);
  return tour_match(p_match);
end $$;

-- prepočíta skóre hier a pri konci zápas vyhodnotí
create or replace function public.tour_score(p_match uuid) returns void
language plpgsql security definer set search_path = public as $$
declare m tour_matches; t tournaments; n int; g int; x numeric; y numeric; v_ga numeric := 0; v_gb numeric := 0; v_sa numeric := 0; v_sb numeric := 0; low boolean;
begin
  select * into m from tour_matches where id = p_match for update;
  select * into t from tournaments where id = m.tournament_id;
  low := tour_low(m.test);
  n := least(coalesce(array_length(m.res_a, 1), 0), coalesce(array_length(m.res_b, 1), 0));
  for g in 1 .. n loop
    x := m.res_a[g]; y := m.res_b[g];
    if x <> y then
      if (x < y) = low then v_ga := v_ga + 1; else v_gb := v_gb + 1; end if;
    end if;
    v_sa := v_sa + least(x, 999999); v_sb := v_sb + least(y, 999999);
  end loop;
  update tour_matches set ga = v_ga, gb = v_gb, sa = v_sa, sb = v_sb where id = m.id;
  if n >= t.games then perform tour_settle(m.id, null); end if;
end $$;

-- čakajúci hráč: súper sa neozval -> jeho hra = najhorší výsledok; ak vôbec nezačal, prehráva celý zápas
create or replace function public.tour_claim(p_match uuid) returns json
language plpgsql security definer set search_path = public as $$
declare m tour_matches; me_a boolean; my_n int; ot_n int; ot_last timestamptz; my_last timestamptz; worst numeric;
begin
  select * into m from tour_matches where id = p_match for update;
  if m.id is null or auth.uid() is null or auth.uid() not in (m.a, m.b) then raise exception 'not_found'; end if;
  if m.status <> 'ready' then return tour_match(p_match); end if;
  me_a := auth.uid() = m.a;
  my_n := coalesce(array_length(case when me_a then m.res_a else m.res_b end, 1), 0);
  ot_n := coalesce(array_length(case when me_a then m.res_b else m.res_a end, 1), 0);
  my_last := case when me_a then m.last_a else m.last_b end;
  ot_last := case when me_a then m.last_b else m.last_a end;
  if ot_n >= my_n then return tour_match(p_match); end if;
  if ot_n = 0 and now() > coalesce(m.ready_at, now()) + interval '5 minutes' and now() > my_last + interval '60 seconds' then
    perform tour_settle(m.id, case when me_a then m.b else m.a end);
  elsif now() > greatest(my_last, coalesce(ot_last, m.ready_at)) + make_interval(secs => tour_limit(m.test) + 60) then
    worst := case when tour_low(m.test) then 999999 else 0 end;
    if me_a then update tour_matches set res_b = res_b || worst, last_b = now() where id = m.id;
    else update tour_matches set res_a = res_a || worst, last_a = now() where id = m.id; end if;
    perform tour_score(m.id);
  end if;
  return tour_match(p_match);
end $$;

create or replace function public.tour_resign(p_match uuid) returns json
language plpgsql security definer set search_path = public as $$
declare m tour_matches;
begin
  select * into m from tour_matches where id = p_match;
  if m.id is null or auth.uid() is null or auth.uid() not in (m.a, m.b) then raise exception 'not_found'; end if;
  perform tour_settle(m.id, auth.uid());
  return tour_match(p_match);
end $$;

-- ---------- čítanie ----------
-- Zápas pre hráča: súperove výsledky vidí len pri hrách, ktoré už sám dohral.
create or replace function public.tour_match(p_match uuid) returns json
language plpgsql security definer set search_path = public as $$
declare m tour_matches; t tournaments; me_a boolean; mine numeric[]; other numeric[]; n int;
begin
  select * into m from tour_matches where id = p_match;
  if m.id is null or not tour_can_see() then raise exception 'not_found'; end if;
  select * into t from tournaments where id = m.tournament_id;
  me_a := auth.uid() = m.a;
  if auth.uid() is not null and auth.uid() in (m.a, m.b) and m.status = 'ready' then
    mine := case when me_a then m.res_a else m.res_b end;
    other := case when me_a then m.res_b else m.res_a end;
    n := coalesce(array_length(mine, 1), 0);
    other := other[1:n];
    m.res_a := case when me_a then mine else other end;
    m.res_b := case when me_a then other else mine end;
  end if;
  return json_build_object(
    'id', m.id, 'tournament', t.code, 'tname', t.name, 'round', m.round, 'rounds', t.rounds, 'slot', m.slot,
    'test', m.test, 'seed', m.seed, 'games', t.games, 'status', m.status, 'bye', m.bye,
    'a', m.a, 'b', m.b, 'a_name', tour_name(m.a), 'b_name', tour_name(m.b),
    'a_country', (select country from profiles where id = m.a), 'b_country', (select country from profiles where id = m.b),
    'a_elo', coalesce((select elo from tour_ratings where user_id = m.a and test = m.test), 1000),
    'b_elo', coalesce((select elo from tour_ratings where user_id = m.b and test = m.test), 1000),
    'res_a', m.res_a, 'res_b', m.res_b,
    'n_a', (select coalesce(array_length(res_a, 1), 0) from tour_matches where id = m.id),
    'n_b', (select coalesce(array_length(res_b, 1), 0) from tour_matches where id = m.id),
    'ga', case when m.status = 'done' then m.ga end, 'gb', case when m.status = 'done' then m.gb end,
    'sa', case when m.status = 'done' then m.sa end, 'sb', case when m.status = 'done' then m.sb end,
    'winner', m.winner, 'forfeit', m.forfeit, 'elo_delta', m.elo_delta, 'low', tour_low(m.test),
    'me', auth.uid());
end $$;

create or replace function public.tour_list() returns json
language sql stable security definer set search_path = public as $$
  select coalesce(json_agg(x order by x.ord, x.starts_at desc), '[]'::json) from (
    select t.id, t.code, t.name, t.kind, t.mode, t.test, t.status, t.starts_at, t.rounds, t.note,
      tour_name(t.winner) as winner_name,
      (select count(*) from tour_players p where p.tournament_id = t.id) as players,
      exists (select 1 from tour_players p where p.tournament_id = t.id and p.user_id = auth.uid()) as joined,
      case t.status when 'running' then 0 when 'registration' then 1 when 'done' then 2 else 3 end as ord
    from tournaments t
    where tour_can_see() and (t.status in ('registration','running') or t.created_at > now() - interval '30 days')
    limit 100) x
$$;

-- Detail turnaja; zároveň spustí losovanie, ak nastal čas začiatku.
create or replace function public.tour_view(p_code text) returns json
language plpgsql security definer set search_path = public as $$
declare t tournaments;
begin
  if not tour_can_see() then raise exception 'not_found'; end if;
  select * into t from tournaments where code = upper(p_code);
  if t.id is null then raise exception 'not_found'; end if;
  if t.status = 'registration' and now() >= t.starts_at then
    perform tour_tick(t.id);
    select * into t from tournaments where id = t.id;
  end if;
  return json_build_object(
    't', json_build_object('id', t.id, 'code', t.code, 'name', t.name, 'kind', t.kind, 'mode', t.mode, 'test', t.test,
      'tests', t.tests, 'games', t.games, 'status', t.status, 'starts_at', t.starts_at, 'rounds', t.rounds,
      'winner', t.winner, 'winner_name', tour_name(t.winner), 'note', t.note, 'lang_tests', t.lang_tests),
    'now', now(),
    'players', coalesce((select json_agg(json_build_object('id', p.user_id, 'name', tour_name(p.user_id),
        'country', (select country from profiles where id = p.user_id)) order by p.joined_at)
      from tour_players p where p.tournament_id = t.id), '[]'::json),
    'joined', exists (select 1 from tour_players p where p.tournament_id = t.id and p.user_id = auth.uid()),
    'matches', coalesce((select json_agg(json_build_object('id', m.id, 'round', m.round, 'slot', m.slot, 'a', m.a, 'b', m.b,
        'ga', case when m.status = 'done' then m.ga end, 'gb', case when m.status = 'done' then m.gb end,
        'na', coalesce(array_length(m.res_a, 1), 0), 'nb', coalesce(array_length(m.res_b, 1), 0),
        'status', m.status, 'bye', m.bye, 'winner', m.winner, 'forfeit', m.forfeit, 'test', m.test) order by m.round, m.slot)
      from tour_matches m where m.tournament_id = t.id), '[]'::json),
    'my_match', (select m.id from tour_matches m where m.tournament_id = t.id and m.status = 'ready'
      and auth.uid() in (m.a, m.b) limit 1));
end $$;

-- Elo rebríček jednej disciplíny (skrytý, kým ho admin nezverejní)
create or replace function public.tour_ratings_board(p_test text, p_limit int default 100)
returns table(user_id uuid, name text, country text, elo int, games int, wins int, losses int, draws int)
language plpgsql stable security definer set search_path = public as $$
begin
  if not (coalesce((select ratings_public from tour_settings where id = 1), false) or coalesce(public.is_superadmin(), false)) then
    raise exception 'forbidden';
  end if;
  return query
    select r.user_id, tour_name(r.user_id), p.country, r.elo, r.games, r.wins, r.losses, r.draws
    from tour_ratings r join profiles p on p.id = r.user_id
    where r.test = p_test and r.games > 0
    order by r.elo desc, r.games desc
    limit greatest(1, least(coalesce(p_limit, 100), 500));
end $$;

-- ---------- práva ----------
revoke all on public.tour_settings, public.tournaments, public.tour_players, public.tour_matches, public.tour_ratings from anon, authenticated;
revoke all on function public.tour_ko_place(uuid,int,int,uuid), public.tour_settle(uuid,uuid), public.tour_score(uuid),
  public.tour_tick(uuid) from public, anon, authenticated;
grant execute on function public.tour_settings_get(), public.tour_can_see(), public.tour_list(), public.tour_view(text),
  public.tour_match(uuid), public.tour_ratings_board(text,int), public.tour_tests(), public.tour_low(text),
  public.tour_limit(text), public.tour_lang_tests(), public.tour_name(uuid) to anon, authenticated;
revoke all on function public.tour_set_flags(boolean,boolean), public.tour_create(text,text,text,text,timestamptz,boolean),
  public.tour_cancel(uuid), public.tour_set_start(uuid,timestamptz), public.tour_join(text), public.tour_leave(text),
  public.tour_game(uuid,int,numeric,boolean), public.tour_claim(uuid), public.tour_resign(uuid) from public, anon;
grant execute on function public.tour_set_flags(boolean,boolean), public.tour_create(text,text,text,text,timestamptz,boolean),
  public.tour_cancel(uuid), public.tour_set_start(uuid,timestamptz), public.tour_join(text), public.tour_leave(text),
  public.tour_game(uuid,int,numeric,boolean), public.tour_claim(uuid), public.tour_resign(uuid) to authenticated;
