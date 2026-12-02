-- 02/12/2026 — Görevler : projets (regrouper des missions, ex. « ytb2 ») et rappels à 9 h (heure de Paris).
-- À appliquer AVANT le déploiement : le formulaire de görev écrit la colonne tasks.project.

-- ── Projets ────────────────────────────────────────────────────────────────
-- Un projet est un simple nom partagé par les görev d'une station : il apparaît avec sa première
-- mission et disparaît avec la dernière (pas de table à gérer, mêmes droits que les görev).
alter table tasks add column if not exists project text;
alter table tasks drop constraint if exists tasks_project_len;
alter table tasks add constraint tasks_project_len check (project is null or char_length(project) between 1 and 60);
create index if not exists tasks_project_idx on tasks(station_id, project) where project is not null;

-- ── Rappels ────────────────────────────────────────────────────────────────
-- Appelée chaque matin à 9 h (Paris) par le cron Vercel /api/cron/reminders, qui envoie ensuite les push.
--   • lundi et jeudi : un récapitulatif des görev non terminés, par personne ;
--   • la veille de la date limite d'un görev ;
--   • la veille d'un événement (membres de la station, tout le monde si l'événement est commun).
-- Une seule exécution par jour (reminder_runs), même si le cron est appelé deux fois.
create table if not exists reminder_runs (
  day     date primary key,
  ran_at  timestamptz not null default now(),
  created int not null default 0
);
alter table reminder_runs enable row level security;   -- aucune policy : réservé au service

-- p_today sert aux tests ; le cron l'omet (date du jour à Paris).
create or replace function public.send_reminders(p_today date default null) returns int
language plpgsql security definer set search_path = public as $$
declare
  today    date := coalesce(p_today, (now() at time zone 'Europe/Paris')::date);
  tomorrow date := today + 1;
  n int := 0;
  k int;
begin
  insert into reminder_runs (day) values (today) on conflict do nothing;
  if not found then return 0; end if;

  -- personnes concernées par chaque görev non terminé
  create temp table _todo on commit drop as
    select t.id, t.title, t.project, t.due_date, p.id as user_id
      from tasks t
      join profiles p on p.status = 'active'
                     and (p.id = any(t.assignee_ids) or (t.assign_all and p.station_id = t.station_id))
     where t.status <> 'done' and public.wants(p.id, 'tasks');

  -- veille de la date limite
  insert into notifications (user_id, type, title, body, link)
  select user_id, 'task', 'Yarın son gün ⏰', coalesce(project || ' · ', '') || title, '/gorevler?open=' || id
    from _todo where due_date = tomorrow;
  get diagnostics k = row_count; n := n + k;

  -- lundi (1) et jeudi (4) : récapitulatif
  if extract(isodow from today) in (1, 4) then
    insert into notifications (user_id, type, title, body, link)
    select user_id, 'task', 'Görev hatırlatması',
           case when count(*) = 1 then 'Bekleyen 1 görevin var: ' else 'Bekleyen ' || count(*) || ' görevin var: ' end
             || string_agg(title, ', ' order by due_date nulls last, title),
           '/gorevler'
      from _todo group by user_id;
    get diagnostics k = row_count; n := n + k;
  end if;

  -- veille d'un événement de la station (ou commun à toutes les stations)
  insert into notifications (user_id, type, title, body, link)
  select p.id, 'event', 'Yarın etkinlik var 📅',
         e.title || case when e.all_day then '' else ' · ' || to_char(e.starts_at at time zone 'Europe/Paris', 'HH24:MI') end
           || coalesce(' · ' || e.location, ''),
         '/agenda?event=' || e.id
    from events e
    join profiles p on p.status = 'active' and (e.station_id is null or p.station_id = e.station_id)
   where (e.starts_at at time zone 'Europe/Paris')::date = tomorrow and public.wants(p.id, 'events');
  get diagnostics k = row_count; n := n + k;

  update reminder_runs set created = n where day = today;
  return n;
end $$;
-- service_role garde le droit d'exécution que Supabase lui donne par défaut ; les membres ne l'ont pas.
revoke execute on function public.send_reminders(date) from public, anon, authenticated;
