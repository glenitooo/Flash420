-- Courbes420 : sauvegarde de « Mes fonctions » par compte (partage les comptes Flash420)
-- À coller dans Supabase > SQL Editor > Run (une seule fois, sans risque si relancé).

create table if not exists public.user_curves (
  user_id    uuid primary key references auth.users(id) on delete cascade,
  data       jsonb not null default '{}'::jsonb,
  updated_at timestamptz not null default now(),
  constraint user_curves_obj  check (jsonb_typeof(data) = 'object'),
  constraint user_curves_size check (pg_column_size(data) < 500000)
);

drop trigger if exists user_curves_touch on public.user_curves;
create trigger user_curves_touch
  before insert or update on public.user_curves
  for each row execute function public.touch_updated_at();

alter table public.user_curves enable row level security;

revoke all on public.user_curves from anon, authenticated;
grant select, insert, update, delete on public.user_curves to authenticated;

drop policy if exists user_curves_select on public.user_curves;
drop policy if exists user_curves_insert on public.user_curves;
drop policy if exists user_curves_update on public.user_curves;
drop policy if exists user_curves_delete on public.user_curves;

create policy user_curves_select on public.user_curves for select to authenticated using (auth.uid() = user_id);
create policy user_curves_insert on public.user_curves for insert to authenticated with check (auth.uid() = user_id);
create policy user_curves_update on public.user_curves for update to authenticated using (auth.uid() = user_id) with check (auth.uid() = user_id);
create policy user_curves_delete on public.user_curves for delete to authenticated using (auth.uid() = user_id);
