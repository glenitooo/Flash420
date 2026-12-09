-- Flash420 : amis + duels 1v1
-- À coller dans Supabase > SQL Editor > New query > Run (après supabase_setup.sql). Peut être relancé sans risque.

-- Présence en ligne
alter table public.players add column if not exists last_seen timestamptz;

-- ============ AMIS ============
create table if not exists public.friendships (
  id         uuid primary key default gen_random_uuid(),
  requester  uuid not null references auth.users(id) on delete cascade,
  addressee  uuid not null references auth.users(id) on delete cascade,
  status     text not null default 'pending' check (status in ('pending','accepted')),
  created_at timestamptz not null default now(),
  constraint friendships_distinct check (requester <> addressee)
);
create unique index if not exists friendships_pair
  on public.friendships (least(requester, addressee), greatest(requester, addressee));

-- ============ DUELS ============
create table if not exists public.duels (
  id          uuid primary key default gen_random_uuid(),
  host        uuid not null references auth.users(id) on delete cascade,
  guest       uuid not null references auth.users(id) on delete cascade,
  label       text not null check (length(label) <= 80),
  questions   jsonb not null,              -- [{q, opts:[...]}] sans la bonne réponse
  keys        int[] not null,              -- bonnes réponses (jamais renvoyées avant la fin de la question)
  q_count     int  not null,
  status      text not null default 'invited' check (status in ('invited','playing','finished','declined','cancelled')),
  current     int  not null default 0,
  q_start     timestamptz,
  created_at  timestamptz not null default now(),
  finished_at timestamptz,
  constraint duels_distinct check (host <> guest),
  constraint duels_count check (q_count between 3 and 20),
  constraint duels_size check (pg_column_size(questions) < 200000)
);
create index if not exists duels_guest_idx on public.duels (guest, status);
create index if not exists duels_host_idx on public.duels (host, status);

create table if not exists public.duel_answers (
  duel_id uuid not null references public.duels(id) on delete cascade,
  q       int  not null,
  user_id uuid not null references auth.users(id) on delete cascade,
  choice  int  not null check (choice between 0 and 3),
  ms      int  not null,
  points  int  not null,
  primary key (duel_id, q, user_id)
);

-- Aucun accès direct aux tables : tout passe par les fonctions ci-dessous
alter table public.friendships  enable row level security;
alter table public.duels        enable row level security;
alter table public.duel_answers enable row level security;
revoke all on public.friendships  from anon, authenticated;
revoke all on public.duels        from anon, authenticated;
revoke all on public.duel_answers from anon, authenticated;

-- ============ FONCTIONS AMIS ============
create or replace function public.friend_request(p_pseudo text)
returns text language plpgsql security definer set search_path = '' as $$
declare me uuid := auth.uid(); other uuid; f public.friendships;
begin
  if me is null then raise exception 'not_authenticated'; end if;
  select user_id into other from public.players where lower(pseudo) = lower(trim(p_pseudo));
  if other is null then raise exception 'unknown_pseudo'; end if;
  if other = me then raise exception 'self'; end if;
  select * into f from public.friendships
    where (requester = me and addressee = other) or (requester = other and addressee = me);
  if found then
    if f.status = 'accepted' then return 'already_friends'; end if;
    if f.requester = other then
      update public.friendships set status = 'accepted' where id = f.id;
      return 'accepted';
    end if;
    return 'already_pending';
  end if;
  insert into public.friendships (requester, addressee) values (me, other);
  return 'sent';
end $$;

create or replace function public.friend_respond(p_id uuid, p_accept boolean)
returns void language plpgsql security definer set search_path = '' as $$
declare me uuid := auth.uid();
begin
  if p_accept then
    update public.friendships set status = 'accepted' where id = p_id and addressee = me and status = 'pending';
  else
    delete from public.friendships where id = p_id and addressee = me and status = 'pending';
  end if;
end $$;

create or replace function public.friend_remove(p_id uuid)
returns void language plpgsql security definer set search_path = '' as $$
declare me uuid := auth.uid();
begin
  delete from public.friendships where id = p_id and (requester = me or addressee = me);
end $$;

create or replace function public.friend_list()
returns table (id uuid, other_id uuid, pseudo text, status text, incoming boolean,
               last_seen timestamptz, streak int, acquired int, server_now timestamptz)
language sql security definer set search_path = '' stable as $$
  select f.id,
         p.user_id,
         p.pseudo,
         f.status,
         (f.addressee = auth.uid()) as incoming,
         p.last_seen, p.streak, p.acquired,
         now()
  from public.friendships f
  join public.players p on p.user_id = case when f.requester = auth.uid() then f.addressee else f.requester end
  where auth.uid() in (f.requester, f.addressee)
  order by f.status desc, p.pseudo;
$$;

-- ============ FONCTIONS DUELS ============
create or replace function public.create_duel(p_guest uuid, p_label text, p_questions jsonb, p_keys int[])
returns uuid language plpgsql security definer set search_path = '' as $$
declare me uuid := auth.uid(); n int; new_id uuid; i int; nopts int;
begin
  if me is null then raise exception 'not_authenticated'; end if;
  if p_guest is null or p_guest = me then raise exception 'bad_guest'; end if;
  if not exists (select 1 from public.players where user_id = p_guest) then raise exception 'unknown_guest'; end if;
  if jsonb_typeof(p_questions) <> 'array' then raise exception 'bad_questions'; end if;
  n := jsonb_array_length(p_questions);
  if n < 3 or n > 20 or coalesce(array_length(p_keys, 1), 0) <> n then raise exception 'bad_questions'; end if;
  for i in 0 .. n - 1 loop
    nopts := coalesce(jsonb_array_length(p_questions -> i -> 'opts'), 0);
    if nopts < 2 or nopts > 4 or p_keys[i + 1] < 0 or p_keys[i + 1] >= nopts then raise exception 'bad_questions'; end if;
  end loop;
  update public.duels set status = 'cancelled' where host = me and status = 'invited';
  insert into public.duels (host, guest, label, questions, keys, q_count)
    values (me, p_guest, left(p_label, 80), p_questions, p_keys, n)
    returning id into new_id;
  return new_id;
end $$;

create or replace function public.my_invites()
returns table (id uuid, host_pseudo text, label text, q_count int, created_at timestamptz, server_now timestamptz)
language sql security definer set search_path = '' stable as $$
  select d.id, p.pseudo, d.label, d.q_count, d.created_at, now()
  from public.duels d join public.players p on p.user_id = d.host
  where d.guest = auth.uid() and d.status = 'invited' and d.created_at > now() - interval '2 minutes'
  order by d.created_at desc;
$$;

create or replace function public.respond_duel(p_id uuid, p_accept boolean)
returns void language plpgsql security definer set search_path = '' as $$
declare me uuid := auth.uid(); d public.duels;
begin
  select * into d from public.duels where id = p_id for update;
  if not found or d.guest <> me or d.status <> 'invited' then raise exception 'not_available'; end if;
  if d.created_at < now() - interval '2 minutes' then
    update public.duels set status = 'cancelled' where id = p_id;
    raise exception 'expired';
  end if;
  if p_accept then
    update public.duels set status = 'playing', current = 0, q_start = now() + interval '5 seconds' where id = p_id;
  else
    update public.duels set status = 'declined' where id = p_id;
  end if;
end $$;

create or replace function public.cancel_duel(p_id uuid)
returns void language plpgsql security definer set search_path = '' as $$
begin
  update public.duels set status = 'cancelled' where id = p_id and host = auth.uid() and status = 'invited';
end $$;

create or replace function public.get_duel(p_id uuid)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  me uuid := auth.uid(); d public.duels; opp uuid; i int;
  ans_me public.duel_answers; ans_op public.duel_answers;
  timed_out boolean; seen boolean; resolved boolean := false;
  arr_ans jsonb := '[]'::jsonb; arr_keys jsonb := '[]'::jsonb;
  s_me int := 0; s_op int := 0; me_p text; op_p text; one_mine jsonb; one_opp jsonb;
begin
  select * into d from public.duels where id = p_id and me in (host, guest);
  if not found then return null; end if;
  opp := case when d.host = me then d.guest else d.host end;
  select pseudo into me_p from public.players where user_id = me;
  select pseudo into op_p from public.players where user_id = opp;
  if d.status in ('playing', 'finished') then
    for i in 0 .. d.q_count - 1 loop
      select * into ans_me from public.duel_answers where duel_id = d.id and q = i and user_id = me;
      select * into ans_op from public.duel_answers where duel_id = d.id and q = i and user_id = opp;
      timed_out := d.q_start is not null and now() >= d.q_start + interval '30 seconds';
      if d.status = 'finished' or i < d.current then
        seen := true;
      elsif i = d.current then
        seen := (ans_me.user_id is not null) or timed_out;
        resolved := timed_out or (ans_me.user_id is not null and ans_op.user_id is not null);
      else
        seen := false;
      end if;
      if seen then
        one_mine := case when ans_me.user_id is null then 'null'::jsonb
                    else jsonb_build_object('choice', ans_me.choice, 'ms', ans_me.ms, 'points', ans_me.points) end;
        one_opp  := case when ans_op.user_id is null then 'null'::jsonb
                    else jsonb_build_object('choice', ans_op.choice, 'ms', ans_op.ms, 'points', ans_op.points) end;
        s_me := s_me + coalesce(ans_me.points, 0);
        s_op := s_op + coalesce(ans_op.points, 0);
        arr_keys := arr_keys || to_jsonb(d.keys[i + 1]);
      else
        -- ma propre réponse est toujours visible ; celle de l'adversaire jamais avant la fin de la question
        one_mine := case when ans_me.user_id is null then 'null'::jsonb
                    else jsonb_build_object('choice', ans_me.choice, 'ms', ans_me.ms, 'points', ans_me.points) end;
        one_opp := 'null'::jsonb;
        arr_keys := arr_keys || 'null'::jsonb;
      end if;
      arr_ans := arr_ans || jsonb_build_array(jsonb_build_object('mine', one_mine, 'opp', one_opp));
    end loop;
    if d.status = 'finished' then resolved := true; end if;
  end if;
  return jsonb_build_object(
    'id', d.id, 'status', d.status, 'current', d.current, 'q_count', d.q_count, 'label', d.label,
    'q_start', d.q_start, 'now', now(), 'resolved', resolved,
    'host_is_me', d.host = me, 'me', me_p, 'opp', op_p, 'opp_id', opp,
    'questions', case when d.status in ('playing', 'finished') then d.questions else null end,
    'answers', arr_ans, 'keys', arr_keys, 'score_me', s_me, 'score_opp', s_op
  );
end $$;

create or replace function public.answer_duel(p_id uuid, p_q int, p_choice int)
returns void language plpgsql security definer set search_path = '' as $$
declare me uuid := auth.uid(); d public.duels; elapsed_ms int; ok boolean; nopts int;
begin
  select * into d from public.duels where id = p_id and me in (host, guest);
  if not found or d.status <> 'playing' or d.current <> p_q then return; end if;
  if now() < d.q_start or now() > d.q_start + interval '31 seconds' then return; end if;
  nopts := jsonb_array_length(d.questions -> p_q -> 'opts');
  if p_choice < 0 or p_choice >= nopts then return; end if;
  elapsed_ms := least(30000, greatest(0, floor(extract(epoch from (now() - d.q_start)) * 1000)::int));
  ok := (d.keys[p_q + 1] = p_choice);
  insert into public.duel_answers (duel_id, q, user_id, choice, ms, points)
    values (p_id, p_q, me, p_choice, elapsed_ms,
            case when ok then 100 + round(100 * (1 - elapsed_ms / 30000.0))::int else 0 end)
    on conflict do nothing;
end $$;

create or replace function public.advance_duel(p_id uuid, p_expected int)
returns void language plpgsql security definer set search_path = '' as $$
declare me uuid := auth.uid(); d public.duels; nans int;
begin
  select * into d from public.duels where id = p_id and me in (host, guest) for update;
  if not found or d.status <> 'playing' or d.current <> p_expected then return; end if;
  select count(*) into nans from public.duel_answers where duel_id = p_id and q = d.current;
  if now() >= d.q_start + interval '30 seconds' or nans >= 2 then
    if d.current + 1 >= d.q_count then
      update public.duels set status = 'finished', finished_at = now() where id = p_id;
    else
      update public.duels set current = d.current + 1, q_start = now() + interval '2 seconds' where id = p_id;
    end if;
  end if;
end $$;

-- Droits d'exécution : uniquement les comptes connectés
do $$
declare fn text;
begin
  foreach fn in array array[
    'friend_request(text)', 'friend_respond(uuid,boolean)', 'friend_remove(uuid)', 'friend_list()',
    'create_duel(uuid,text,jsonb,int[])', 'my_invites()', 'respond_duel(uuid,boolean)', 'cancel_duel(uuid)',
    'get_duel(uuid)', 'answer_duel(uuid,int,int)', 'advance_duel(uuid,int)'
  ] loop
    execute format('revoke all on function public.%s from public, anon', fn);
    execute format('grant execute on function public.%s to authenticated', fn);
  end loop;
end $$;

-- ============ STATS DE DUELS (v15) ============
create or replace function public.duel_stats()
returns jsonb language plpgsql security definer set search_path = '' stable as $$
declare me uuid := auth.uid(); res jsonb;
begin
  if me is null then raise exception 'not_authenticated'; end if;
  with fin as (
    select d.id, d.host, d.guest,
           coalesce((select sum(a.points) from public.duel_answers a where a.duel_id = d.id and a.user_id = d.host), 0) as hs,
           coalesce((select sum(a.points) from public.duel_answers a where a.duel_id = d.id and a.user_id = d.guest), 0) as gs
    from public.duels d where d.status = 'finished'
  ),
  per as (
    select id, host as u, guest as o, hs as s, gs as os from fin
    union all
    select id, guest as u, host as o, gs as s, hs as os from fin
  ),
  scope as (
    select me as u
    union
    select case when f.requester = me then f.addressee else f.requester end
    from public.friendships f where f.status = 'accepted' and me in (f.requester, f.addressee)
  ),
  board as (
    select sc.u, p.pseudo,
           count(per.id) as played,
           count(per.id) filter (where per.s > per.os) as wins,
           count(per.id) filter (where per.s < per.os) as losses,
           count(per.id) filter (where per.s = per.os) as draws,
           coalesce(sum(per.s), 0) as points
    from scope sc
    join public.players p on p.user_id = sc.u
    left join per on per.u = sc.u
    group by sc.u, p.pseudo
  ),
  h2h as (
    select p.pseudo,
           count(*) filter (where per.s > per.os) as wins,
           count(*) filter (where per.s < per.os) as losses,
           count(*) filter (where per.s = per.os) as draws
    from per join public.players p on p.user_id = per.o
    where per.u = me
    group by p.pseudo
  )
  select jsonb_build_object(
    'board', coalesce((select jsonb_agg(jsonb_build_object('pseudo', b.pseudo, 'played', b.played, 'wins', b.wins,
              'losses', b.losses, 'draws', b.draws, 'points', b.points, 'is_me', b.u = me)) from board b), '[]'::jsonb),
    'h2h', coalesce((select jsonb_agg(jsonb_build_object('pseudo', h.pseudo, 'wins', h.wins, 'losses', h.losses, 'draws', h.draws)
              order by h.wins + h.losses + h.draws desc, h.pseudo) from h2h h), '[]'::jsonb)
  ) into res;
  return res;
end $$;
revoke all on function public.duel_stats() from public, anon;
grant execute on function public.duel_stats() to authenticated;
