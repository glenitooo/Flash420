-- Flash420 : comptes, synchronisation et classement
-- À coller dans Supabase > SQL Editor > Run (sans risque si tu le relances).

-- 1) Classement : une ligne par joueur (pseudo + statistiques seulement)
create table if not exists public.players (
  user_id       uuid primary key references auth.users(id) on delete cascade,
  pseudo        text not null,
  activity      jsonb not null default '{}'::jsonb,
  streak        int  not null default 0,
  best_streak   int  not null default 0,
  acquired      int  not null default 0,
  total_reviews int  not null default 0,
  last_active   date,
  updated_at    timestamptz not null default now(),
  constraint players_pseudo_format check (pseudo ~ '^[A-Za-z0-9_-]{3,16}$'),
  constraint players_activity_obj  check (jsonb_typeof(activity) = 'object' and length(activity::text) < 4000),
  constraint players_nonneg        check (streak >= 0 and best_streak >= 0 and acquired >= 0 and total_reviews >= 0)
);
create unique index if not exists players_pseudo_lower_key on public.players (lower(pseudo));

-- 2) Progression privée : visible uniquement par son propriétaire
create table if not exists public.progress (
  user_id    uuid primary key references auth.users(id) on delete cascade,
  data       jsonb not null,
  updated_at timestamptz not null default now(),
  constraint progress_size check (pg_column_size(data) < 3000000)
);

-- 3) L'heure de mise à jour est toujours fixée par le serveur
create or replace function public.touch_updated_at()
returns trigger language plpgsql set search_path = '' as $$
begin
  new.updated_at := now();
  return new;
end $$;

drop trigger if exists players_touch  on public.players;
drop trigger if exists progress_touch on public.progress;
create trigger players_touch  before insert or update on public.players  for each row execute function public.touch_updated_at();
create trigger progress_touch before insert or update on public.progress for each row execute function public.touch_updated_at();

-- 4) Sécurité : chacun ne modifie que ses propres lignes
alter table public.players  enable row level security;
alter table public.progress enable row level security;

revoke all on public.players  from anon, authenticated;
revoke all on public.progress from anon, authenticated;
grant select, insert, update, delete on public.players  to authenticated;
grant select, insert, update, delete on public.progress to authenticated;

drop policy if exists players_select on public.players;
drop policy if exists players_insert on public.players;
drop policy if exists players_update on public.players;
drop policy if exists players_delete on public.players;
create policy players_select on public.players for select to authenticated using (true);
create policy players_insert on public.players for insert to authenticated with check (auth.uid() = user_id);
create policy players_update on public.players for update to authenticated using (auth.uid() = user_id) with check (auth.uid() = user_id);
create policy players_delete on public.players for delete to authenticated using (auth.uid() = user_id);

drop policy if exists progress_select on public.progress;
drop policy if exists progress_insert on public.progress;
drop policy if exists progress_update on public.progress;
drop policy if exists progress_delete on public.progress;
create policy progress_select on public.progress for select to authenticated using (auth.uid() = user_id);
create policy progress_insert on public.progress for insert to authenticated with check (auth.uid() = user_id);
create policy progress_update on public.progress for update to authenticated using (auth.uid() = user_id) with check (auth.uid() = user_id);
create policy progress_delete on public.progress for delete to authenticated using (auth.uid() = user_id);

-- 5) Suppression de son propre compte (bouton dans l'appli)
create or replace function public.delete_my_account()
returns void language sql security definer set search_path = '' as $$
  delete from auth.users where id = auth.uid();
$$;
revoke all on function public.delete_my_account() from public, anon;
grant execute on function public.delete_my_account() to authenticated;
