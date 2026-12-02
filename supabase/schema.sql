-- ═══════════════════════════════════════════════════════════════════════════
-- YSA App Final – Supabase schema (idempotent: safe to run several times)
-- Supabase Dashboard > SQL Editor > paste > Run
--
--   • Users are referenced by uuid everywhere (never by name).
--   • Sign-up goes through Supabase Auth; profiles start "pending" and an admin
--     approves them. No password is ever stored by the app.
--   • "Uluslararası Büro" (station 'intl') is the central office: its Yönetim Kurulu
--     sees every station's tasks and private events, pins messages, assigns positions
--     and moderates content. Its Yürütme Kurulu has ordinary member rights.
--   • Notifications are only written by triggers (never by clients), so nobody
--     can forge one; push delivery reads the same table.
-- ═══════════════════════════════════════════════════════════════════════════

-- ── STATIONS ────────────────────────────────────────────────────────────────
create table if not exists stations (
  id         text primary key,
  name       text not null,
  short      text not null,
  city       text not null,
  color      text not null default '188 57% 48%',
  position   int  not null default 0,
  lat        double precision,   -- map position on the sign-up map
  lng        double precision
);
alter table stations add column if not exists lat double precision;
alter table stations add column if not exists lng double precision;
insert into stations (id, name, short, city, color, position) values
  ('intl',       'Uluslararası Büro',    'INT', 'Uluslararası', '188 57% 48%', 0),
  ('paris',      'Paris İstasyonu',      'PAR', 'Paris',        '221 70% 55%', 1),
  ('caen',       'Caen İstasyonu',       'CAE', 'Caen',         '350 70% 55%', 2),
  ('nancy',      'Nancy İstasyonu',      'NAN', 'Nancy',        '28 85% 55%',  3),
  ('strasbourg', 'Strasbourg İstasyonu', 'STR', 'Strasbourg',   '280 50% 55%', 4),
  ('lyon',       'Lyon İstasyonu',       'LYO', 'Lyon',         '150 55% 45%', 5),
  ('hamburg',    'Hamburg İstasyonu',    'HAM', 'Hamburg',      '200 70% 50%', 6),
  ('bucarest',   'Bükreş İstasyonu',     'BUC', 'Bükreş',       '45 90% 50%',  7)
on conflict (id) do nothing;

-- ── PROFILES ────────────────────────────────────────────────────────────────
create table if not exists profiles (
  id           uuid primary key references auth.users(id) on delete cascade,
  first_name   text not null default '',
  last_name    text not null default '',
  full_name    text generated always as (trim(first_name || ' ' || last_name)) stored,
  email        text not null default '',
  phone        text,
  birthday     date,
  linkedin     text,
  hometown     text,
  station_id   text references stations(id) on delete set null default 'paris',
  position     text,
  app_role     text not null default 'member' check (app_role in ('member', 'admin')),
  status       text not null default 'pending' check (status in ('pending', 'active', 'suspended', 'rejected', 'deleted')),
  photo_url    text,
  igem_trained boolean not null default false,
  igem_date    date,
  points       int not null default 0,          -- grows with every message sent
  notif_prefs  jsonb not null default '{"messages": true, "tasks": true, "events": true, "members": true, "posts": true}',
  last_seen_at timestamptz,
  approved_at  timestamptz,
  created_at   timestamptz not null default now()
);
-- set once the secretariat has been e-mailed about this sign-up (Kabul et / Reddet)
alter table profiles add column if not exists signup_notified_at timestamptz;

do $$ begin
  alter table profiles drop constraint if exists profiles_status_check;
  alter table profiles add constraint profiles_status_check check (status in ('pending', 'active', 'suspended', 'rejected', 'deleted'));
exception when others then null; end $$;

create unique index if not exists profiles_unique_position on profiles(station_id, position)
  where position is not null and status in ('active', 'pending');

-- ── HELPERS (security definer → no RLS recursion) ──────────────────────────
-- ── BLOCAGES (App Store guideline 1.2) ───────────────────────────────────────
-- A member can block another one: the blocked person's posts, comments, stories and
-- messages disappear for them (enforced by RLS, so realtime follows), they stop being
-- notified by that person, and direct messages are closed both ways.
create table if not exists user_blocks (
  blocker_id uuid not null references profiles(id) on delete cascade,
  blocked_id uuid not null references profiles(id) on delete cascade,
  created_at timestamptz not null default now(),
  primary key (blocker_id, blocked_id),
  check (blocker_id <> blocked_id)
);
create index if not exists user_blocks_blocked_idx on user_blocks(blocked_id);
alter table user_blocks enable row level security;
drop policy if exists "blocks read" on user_blocks;
drop policy if exists "blocks insert" on user_blocks;
drop policy if exists "blocks delete" on user_blocks;
create policy "blocks read"   on user_blocks for select to authenticated using (blocker_id = auth.uid());
create policy "blocks insert" on user_blocks for insert to authenticated with check (blocker_id = auth.uid());
create policy "blocks delete" on user_blocks for delete to authenticated using (blocker_id = auth.uid());

create or replace function public.has_blocked(author uuid) returns boolean
language sql stable security definer set search_path = public as $$
  select exists(select 1 from user_blocks where blocker_id = auth.uid() and blocked_id = author)
$$;

create or replace function public.is_active() returns boolean
language sql stable security definer set search_path = public as $$
  select exists(select 1 from profiles where id = auth.uid() and status = 'active')
$$;
create or replace function public.is_admin() returns boolean
language sql stable security definer set search_path = public as $$
  select exists(select 1 from profiles where id = auth.uid() and status = 'active' and app_role = 'admin')
$$;
-- Misafir: signed up without a station and not an admin → read-only on the feed
create or replace function public.is_guest() returns boolean
language sql stable security definer set search_path = public as $$
  select coalesce((select station_id is null and app_role <> 'admin' from profiles where id = auth.uid()), true)
$$;

create or replace function public.my_station() returns text
language sql stable security definer set search_path = public as $$
  select station_id from profiles where id = auth.uid()
$$;

create or replace function public.is_board_position(p text) returns boolean
language sql immutable set search_path = public as $$
  select p in ('Başkan', 'Sekreter', 'Sayman', 'Proje Direktörü', 'Dış İlişkiler Direktörü', 'İç İlişkiler Direktörü',
               'Kurumsal İletişim Direktörü', 'Eğitim Koordinatörü', 'Avrupa Birliği Projeler Sorumlusu')
$$;
-- Yönetim Kurulu of Uluslararası Büro (or platform admin): the moderation powers
-- (deleting other people's posts, comments, events and tasks, editing their events)
create or replace function public.is_board() returns boolean
language sql stable security definer set search_path = public as $$
  select exists(select 1 from profiles where id = auth.uid() and status = 'active'
    and (app_role = 'admin' or (station_id = 'intl' and public.is_board_position(position))))
$$;
-- The central office powers (every station's tasks and private events, pins, positions)
-- belong to the Yönetim Kurulu of Uluslararası Büro only: its Yürütme Kurulu has the
-- rights of an ordinary station member.
create or replace function public.is_intl() returns boolean
language sql stable security definer set search_path = public as $$
  select public.is_board()
$$;

-- 🔐 VIP accounts: the only ones allowed into the Yönetici panel (gold lock in Ayarlar).
create table if not exists vip_emails (email text primary key);
insert into vip_emails values ('secretaire@youthstation.org'), ('president@youthstation.org') on conflict do nothing;
alter table vip_emails enable row level security;   -- no policy: invisible to clients

create or replace function public.is_vip_email(mail text) returns boolean
language sql stable security definer set search_path = public as $$
  select exists(select 1 from vip_emails where email = lower(coalesce(mail, '')))
$$;


create or replace function public.handle_new_user() returns trigger
language plpgsql security definer set search_path = public as $$
declare
  meta jsonb := coalesce(new.raw_user_meta_data, '{}'::jsonb);
  boss boolean := public.is_vip_email(new.email);
  photo text := nullif(meta->>'photo_url', '');
  -- "Misafir giriş": a guest has no station and the position "Misafir"
  guest boolean := coalesce((meta->>'guest')::boolean, false);
begin
  -- only accept sign-up photos uploaded through /api/signup-photo
  if photo is not null and photo not like '%/storage/v1/object/public/media/signup/%' then photo := null; end if;
  insert into profiles (id, email, first_name, last_name, phone, birthday, linkedin, hometown, station_id, position,
                        igem_trained, igem_date, app_role, status, approved_at, photo_url)
  values (
    new.id, new.email,
    coalesce(meta->>'first_name', ''), coalesce(meta->>'last_name', ''),
    nullif(meta->>'phone', ''), nullif(meta->>'birthday', '')::date, nullif(meta->>'linkedin', ''),
    nullif(meta->>'hometown', ''),
    case when guest then null else coalesce(nullif(meta->>'station_id', ''), 'paris') end,
    case when guest then 'Misafir' else nullif(meta->>'position', '') end,
    coalesce((meta->>'igem_trained')::boolean, false), nullif(meta->>'igem_date', '')::date,
    case when boss then 'admin' else 'member' end,
    -- the address is not proven at sign-up: a VIP waits for approval like everyone else
    'pending',
    null,
    photo
  )
  on conflict (id) do nothing;
  return new;
end $$;
drop trigger if exists on_auth_user_created on auth.users;
create trigger on_auth_user_created after insert on auth.users for each row execute function public.handle_new_user();

-- "NOM", "nom" → "Nom" for first and last names, whatever is typed.
-- Same rules as formatName() in lib/names.ts (I/İ inside a word → i;
-- first letter: i/İ → İ, I/ı → I).
create or replace function public.format_name(raw text) returns text
language plpgsql immutable set search_path = public as $$
declare
  s text := regexp_replace(trim(coalesce(raw, '')), '\s+', ' ', 'g');
  out text := '';
  c text;
  cap boolean := true;
begin
  for i in 1..char_length(s) loop
    c := substr(s, i, 1);
    if cap and c ~ '[[:alpha:]]' then
      out := out || case c when 'i' then 'İ' when 'İ' then 'İ' when 'I' then 'I' when 'ı' then 'I' else upper(c) end;
      cap := false;
    else
      out := out || case c when 'I' then 'i' when 'İ' then 'i' else lower(c) end;
      if c in (' ', '-', '''', '’', '.') then cap := true; end if;
    end if;
  end loop;
  return out;
end $$;

create or replace function public.format_profile_names() returns trigger
language plpgsql set search_path = public as $$
begin
  new.first_name := public.format_name(new.first_name);
  new.last_name := public.format_name(new.last_name);
  return new;
end $$;

drop trigger if exists format_profile_names on profiles;
create trigger format_profile_names before insert or update of first_name, last_name on profiles
  for each row execute function public.format_profile_names();

-- Members cannot change their own role/status/points; station/position are
-- frozen once active (intl may reassign positions, admins anything).
create or replace function public.protect_profile() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  -- trusted database triggers (points for messages) set this flag for one statement
  -- the admin role is reserved to VIP e-mails, whoever edits the row
  if new.app_role = 'admin' and not public.is_vip_email(new.email) then new.app_role := 'member'; end if;
  if auth.uid() is null or public.is_admin() or current_setting('ysa.trusted', true) = 'on' then return new; end if;
  new.points := old.points;
  new.app_role := old.app_role;
  new.email := old.email;   -- the address password resets go to: never editable from the app
  new.first_name := old.first_name;   -- names are set at sign-up; only admins can correct them
  new.last_name := old.last_name;
  -- validating, suspending and deleting accounts: VIP admins only (Yönetici panel)
  new.status := old.status;
  new.approved_at := old.approved_at;
  -- pending accounts too: picking 'intl' before approval would grant its powers once approved
  if not public.is_intl() or new.id = auth.uid() then
    new.station_id := old.station_id;
    new.position := old.position;
  end if;
  -- only the board hands out (or takes back) a Yönetim Kurulu seat in Uluslararası Büro
  if not public.is_board()
     and ((new.station_id = 'intl' and public.is_board_position(new.position))
          or (old.station_id = 'intl' and public.is_board_position(old.position)))
     and (new.station_id, new.position) is distinct from (old.station_id, old.position) then
    new.station_id := old.station_id;
    new.position := old.position;
  end if;
  return new;
end $$;
drop trigger if exists protect_profile on profiles;
create trigger protect_profile before update on profiles for each row execute function public.protect_profile();

-- The Yürütme Kurulu, the Eğitim Koordinatörü and the AB Projeler Sorumlusu only exist in
-- Uluslararası Büro: other stations have the rest of the Yönetim Kurulu only.
-- Checked only when the station or the position changes, so existing rows stay editable.
create or replace function public.guard_executive_position() returns trigger
language plpgsql set search_path = public as $$
begin
  if new.position in ('Eğitim Koordinatörü', 'Avrupa Birliği Projeler Sorumlusu',
                      'İnovasyon ve Girişimcilik Proje Direktörü', 'Kültür ve Sanat Proje Direktörü', 'Gençlik ve Çevre Proje Direktörü',
                      'Dezavantajlı Gruplar ve Sosyal Dahil Etme Proje Direktörü', 'Demokratik Katılım Proje Direktörü', 'Gençlik Sağlığı Proje Direktörü')
     and new.station_id is distinct from 'intl'
     and (tg_op = 'INSERT' or (new.station_id, new.position) is distinct from (old.station_id, old.position)) then
    raise exception 'executive_intl_only: the Yürütme Kurulu only exists in Uluslararası Büro';
  end if;
  return new;
end $$;
drop trigger if exists guard_executive_position on profiles;
create trigger guard_executive_position before insert or update of station_id, position on profiles
  for each row execute function public.guard_executive_position();

alter table stations enable row level security;
alter table profiles enable row level security;
drop policy if exists "stations read" on stations;
drop policy if exists "stations admin" on stations;
create policy "stations read" on stations for select using (true);
create policy "stations admin" on stations for all to authenticated using (public.is_admin()) with check (public.is_admin());

-- Deletes a station in one go: its members become Misafir (they keep their account),
-- its tasks and its agenda events are deleted (an event without a station would show
-- in every station), posts and stories stay in the feed without a station.
-- Uluslararası Büro cannot be deleted.
create or replace function public.delete_station(p_id text) returns void
language plpgsql security definer set search_path = public as $$
begin
  if not public.is_admin() then raise exception 'not allowed'; end if;
  if p_id = 'intl' then raise exception 'Uluslararası Büro cannot be deleted'; end if;
  perform set_config('ysa.trusted', 'on', true);
  update profiles set station_id = null, position = 'Misafir' where station_id = p_id;
  perform set_config('ysa.trusted', 'off', true);
  delete from events where station_id = p_id;
  delete from tasks where station_id = p_id;
  delete from stations where id = p_id;
end $$;

revoke all on function public.delete_station(text) from public, anon;
grant execute on function public.delete_station(text) to authenticated;


drop policy if exists "profiles read" on profiles;
drop policy if exists "profiles self" on profiles;
drop policy if exists "profiles intl" on profiles;
drop policy if exists "profiles admin delete" on profiles;
create policy "profiles read" on profiles for select to authenticated
  using (id = auth.uid() or public.is_intl() or (public.is_active() and status in ('active', 'deleted')));
create policy "profiles self" on profiles for update to authenticated using (id = auth.uid()) with check (id = auth.uid());
create policy "profiles intl" on profiles for update to authenticated using (public.is_intl()) with check (public.is_intl());
create policy "profiles admin delete" on profiles for delete to authenticated using (public.is_admin());

create or replace function public.taken_positions() returns table(station_id text, "position" text)
language sql stable security definer set search_path = public as $$
  select station_id, position from profiles where position is not null and status in ('active', 'pending')
$$;
grant execute on function public.taken_positions() to anon, authenticated;

create or replace function public.add_points(uid uuid, n int) returns void
language plpgsql security definer set search_path = public as $$
begin
  if uid is null or n = 0 then return; end if;
  perform set_config('ysa.trusted', 'on', true);
  update profiles set points = greatest(0, points + n) where id = uid;
  perform set_config('ysa.trusted', 'off', true);
end $$;

-- ── PASSWORD RESET CODES (sent by the app through Brevo) ───────────────────
-- Server only (RLS on, no policy). The 6-digit code is stored hashed, expires
-- after 15 minutes and allows 5 attempts.
create table if not exists password_resets (
  email      text primary key,
  code_hash  text not null,
  expires_at timestamptz not null,
  attempts   int not null default 0,
  created_at timestamptz not null default now()
);
alter table password_resets enable row level security;

-- ── NOTIFICATIONS (bell + push) ─────────────────────────────────────────────
create table if not exists notifications (
  id         uuid primary key default gen_random_uuid(),
  user_id    uuid not null references profiles(id) on delete cascade,
  type       text not null,                 -- message | mention | task | event | member | comment
  title      text not null,
  body       text,
  link       text,
  actor_id   uuid references profiles(id) on delete set null,
  group_key  text,                          -- one live row per conversation for chat messages
  count      int not null default 1,
  read_at    timestamptz,
  pushed_at  timestamptz,
  created_at timestamptz not null default now()
);
create index if not exists notifications_user_idx on notifications(user_id, created_at desc);
create unique index if not exists notifications_group_idx on notifications(user_id, group_key) where group_key is not null;
alter table notifications enable row level security;
drop policy if exists "notif read own" on notifications;
drop policy if exists "notif update own" on notifications;
drop policy if exists "notif delete own" on notifications;
create policy "notif read own"   on notifications for select to authenticated using (user_id = auth.uid());
create policy "notif update own" on notifications for update to authenticated using (user_id = auth.uid()) with check (user_id = auth.uid());
create policy "notif delete own" on notifications for delete to authenticated using (user_id = auth.uid());

-- Respect each member's notification preferences (settings screen).
create or replace function public.wants(uid uuid, pref text) returns boolean
language sql stable security definer set search_path = public as $$
  select coalesce((select (notif_prefs->>pref)::boolean from profiles where id = uid and status = 'active'), false)
$$;

create table if not exists push_subscriptions (
  id         uuid primary key default gen_random_uuid(),
  user_id    uuid not null references profiles(id) on delete cascade,
  endpoint   text not null,
  p256dh     text not null,
  auth       text not null,
  created_at timestamptz not null default now(),
  unique (user_id, endpoint)
);
alter table push_subscriptions enable row level security;
drop policy if exists "push own" on push_subscriptions;
create policy "push own" on push_subscriptions for all to authenticated using (user_id = auth.uid()) with check (user_id = auth.uid());

-- iOS app: APNs device tokens. Only the server touches them (service role), so a phone
-- handed to another member moves to that member instead of notifying both.
create table if not exists device_tokens (
  token      text primary key,
  user_id    uuid not null references profiles(id) on delete cascade,
  created_at timestamptz not null default now()
);
create index if not exists device_tokens_user_idx on device_tokens(user_id);
alter table device_tokens enable row level security;

-- ── FEED ────────────────────────────────────────────────────────────────────
create table if not exists posts (
  id          uuid primary key default gen_random_uuid(),
  author_id   uuid references profiles(id) on delete cascade,     -- null for app-generated welcome posts
  station_id  text references stations(id) on delete set null,
  kind        text not null default 'post' check (kind in ('post', 'welcome', 'igem')),
  content     text not null,
  image_url   text,
  file_path   text,                -- PDF / document in the private "files" bucket
  file_name   text,
  file_size   bigint,
  pinned      boolean not null default false,
  created_at  timestamptz not null default now()
);
create index if not exists posts_created_idx on posts(created_at desc);
alter table posts add column if not exists mentions uuid[] not null default '{}';
alter table posts add column if not exists mention_stations text[] not null default '{}';
alter table posts add column if not exists mention_groups text[] not null default '{}';

create table if not exists post_likes (
  post_id uuid not null references posts(id) on delete cascade,
  user_id uuid not null references profiles(id) on delete cascade,
  primary key (post_id, user_id)
);
create table if not exists post_comments (
  id         uuid primary key default gen_random_uuid(),
  post_id    uuid not null references posts(id) on delete cascade,
  author_id  uuid not null references profiles(id) on delete cascade,
  content    text not null,
  created_at timestamptz not null default now()
);

alter table posts enable row level security;
alter table post_likes enable row level security;
alter table post_comments enable row level security;
drop policy if exists "posts read" on posts;
drop policy if exists "posts insert" on posts;
drop policy if exists "posts update" on posts;
drop policy if exists "posts delete" on posts;
create policy "posts read"   on posts for select to authenticated using (public.is_active() and not public.has_blocked(author_id));
create policy "posts insert" on posts for insert to authenticated
  with check (author_id = auth.uid() and public.is_active() and not public.is_guest() and kind in ('post', 'igem') and (not pinned or public.is_intl()));
create policy "posts update" on posts for update to authenticated using (author_id = auth.uid() or public.is_intl());
create policy "posts delete" on posts for delete to authenticated using (author_id = auth.uid() or public.is_board());

-- Feed posts are kept 30 days, then deleted for good (pinned ones stay).
-- Called opportunistically by the app on every feed load, and nightly if pg_cron exists.
create or replace function public.purge_old_posts() returns void
language sql security definer set search_path = public as $$
  delete from posts where not pinned and kind <> 'welcome' and created_at < now() - interval '30 days';
$$;
do $$
begin
  perform 1 from pg_extension where extname = 'pg_cron';
  if found then
    perform cron.schedule('purge-old-posts', '0 3 * * *', 'select public.purge_old_posts()');
  end if;
exception when others then null;
end $$;

-- Only Uluslararası Büro may (un)pin, whoever edits the post; only the author or the
-- board may change anything else in it.
create or replace function public.posts_guard_pin() returns trigger
language plpgsql security definer set search_path = public as $$
declare keep_pin boolean;
begin
  if auth.uid() is null then return new; end if;
  if new.pinned is distinct from old.pinned and not public.is_intl() then
    new.pinned := old.pinned;
  end if;
  if old.author_id is distinct from auth.uid() and not public.is_board() then
    keep_pin := new.pinned;
    new := old;
    new.pinned := keep_pin;
  end if;
  return new;
end $$;
drop trigger if exists posts_guard_pin on posts;
create trigger posts_guard_pin before update on posts for each row execute function public.posts_guard_pin();

drop policy if exists "likes read" on post_likes;
drop policy if exists "likes own" on post_likes;
create policy "likes read" on post_likes for select to authenticated using (public.is_active());
create policy "likes own"  on post_likes for all to authenticated using (user_id = auth.uid()) with check (user_id = auth.uid() and public.is_active());

drop policy if exists "pcomments read" on post_comments;
drop policy if exists "pcomments insert" on post_comments;
drop policy if exists "pcomments delete" on post_comments;
create policy "pcomments read"   on post_comments for select to authenticated using (public.is_active() and not public.has_blocked(author_id));
create policy "pcomments insert" on post_comments for insert to authenticated with check (author_id = auth.uid() and public.is_active());
create policy "pcomments delete" on post_comments for delete to authenticated using (author_id = auth.uid() or public.is_board());

-- ── STORIES (24 h, with editor + music) ─────────────────────────────────────
create table if not exists stories (
  id                uuid primary key default gen_random_uuid(),
  author_id         uuid not null references profiles(id) on delete cascade,
  station_id        text references stations(id) on delete set null,
  image_url         text not null,
  fit_mode          text not null default 'cover' check (fit_mode in ('cover', 'contain')),
  music_preview_url text,
  music_label       text,
  created_at        timestamptz not null default now(),
  expires_at        timestamptz not null default now() + interval '24 hours'
);
create table if not exists story_views (
  story_id  uuid not null references stories(id) on delete cascade,
  user_id   uuid not null references profiles(id) on delete cascade,
  liked     boolean not null default false,
  viewed_at timestamptz not null default now(),
  primary key (story_id, user_id)
);
alter table stories enable row level security;
alter table story_views enable row level security;
drop policy if exists "stories read" on stories;
drop policy if exists "stories insert" on stories;
drop policy if exists "stories delete" on stories;
create policy "stories read"   on stories for select to authenticated using (public.is_active() and expires_at > now() and not public.has_blocked(author_id));
create policy "stories insert" on stories for insert to authenticated with check (author_id = auth.uid() and public.is_active() and not public.is_guest());
create policy "stories delete" on stories for delete to authenticated using (author_id = auth.uid() or public.is_admin());
drop policy if exists "sviews read" on story_views;
drop policy if exists "sviews own" on story_views;
create policy "sviews read" on story_views for select to authenticated
  using (user_id = auth.uid() or exists(select 1 from stories s where s.id = story_id and s.author_id = auth.uid()));
create policy "sviews own" on story_views for all to authenticated using (user_id = auth.uid()) with check (user_id = auth.uid());

-- ── EVENTS (takvim) ─────────────────────────────────────────────────────────
create table if not exists events (
  id          uuid primary key default gen_random_uuid(),
  title       text not null,
  description text,
  starts_at   timestamptz not null,
  ends_at     timestamptz,                 -- set for multi-day ("Bir dönem") events
  all_day     boolean not null default false,
  location    text,
  link        text,
  station_id  text references stations(id) on delete set null,     -- null = every station
  is_private  boolean not null default false,                      -- 🔒 station only (+ Uluslararası Büro)
  created_by  uuid references profiles(id) on delete set null,
  created_at  timestamptz not null default now()
);
create index if not exists events_starts_idx on events(starts_at);
alter table events enable row level security;

create or replace function public.can_see_event(st text, priv boolean, owner uuid) returns boolean
language sql stable security definer set search_path = public as $$
  select public.is_active() and (not priv or public.is_intl() or owner = auth.uid() or st is null or st = public.my_station())
$$;

drop policy if exists "events read" on events;
drop policy if exists "events insert" on events;
drop policy if exists "events update" on events;
drop policy if exists "events delete" on events;
create policy "events read"   on events for select to authenticated using (public.can_see_event(station_id, is_private, created_by));
-- members create events for their own station; Uluslararası Büro for any station
create policy "events insert" on events for insert to authenticated
  with check (created_by = auth.uid() and public.is_active() and (public.is_intl() or station_id = public.my_station()));
create policy "events update" on events for update to authenticated
  using (created_by = auth.uid() or public.is_board())
  with check (public.is_intl() or station_id = public.my_station());
create policy "events delete" on events for delete to authenticated using (created_by = auth.uid() or public.is_board());

-- Private events of other stations: only the time slot is shared, shown as 🔒 without any content.
create or replace function public.locked_events()
returns table(id uuid, starts_at timestamptz, ends_at timestamptz, all_day boolean, station_id text)
language sql stable security definer set search_path = public as $$
  select e.id, e.starts_at, e.ends_at, e.all_day, e.station_id from events e
   where public.is_active() and e.is_private and not public.can_see_event(e.station_id, e.is_private, e.created_by)
     and e.starts_at > now() - interval '6 months'
$$;

-- ── TASKS (görevler) ────────────────────────────────────────────────────────
create table if not exists tasks (
  id           uuid primary key default gen_random_uuid(),
  title        text not null,
  description  text,
  status       text not null default 'todo' check (status in ('todo', 'in_progress', 'done')),
  priority     text not null default 'normal' check (priority in ('low', 'normal', 'urgent')),
  station_id   text not null references stations(id) on delete cascade,
  assignee_id  uuid references profiles(id) on delete set null,
  assign_all   boolean not null default false,    -- "Tüm ekip": the whole station
  assignee_ids uuid[] not null default '{}',      -- several assignees; assignee_id = assignee_ids[1]
  created_by   uuid references profiles(id) on delete set null,
  due_date     date,
  completed_at timestamptz,
  created_at   timestamptz not null default now()
);
alter table tasks add column if not exists assignee_ids uuid[] not null default '{}';
create table if not exists task_comments (
  id         uuid primary key default gen_random_uuid(),
  task_id    uuid not null references tasks(id) on delete cascade,
  author_id  uuid not null references profiles(id) on delete cascade,
  content    text not null,
  created_at timestamptz not null default now()
);
alter table tasks enable row level security;
alter table task_comments enable row level security;

-- Stations only see their own tasks; Uluslararası Büro sees all (as in v1).
create or replace function public.can_see_task(st text, assignee uuid, creator uuid) returns boolean
language sql stable security definer set search_path = public as $$
  select public.is_active() and (public.is_intl() or st = public.my_station())
$$;
drop policy if exists "tasks read" on tasks;
drop policy if exists "tasks insert" on tasks;
drop policy if exists "tasks update" on tasks;
drop policy if exists "tasks delete" on tasks;
create policy "tasks read"   on tasks for select to authenticated using (public.can_see_task(station_id, assignee_id, created_by));
create policy "tasks insert" on tasks for insert to authenticated
  with check (created_by = auth.uid() and public.is_active() and (public.is_intl() or station_id = public.my_station()));
create policy "tasks update" on tasks for update to authenticated using (public.can_see_task(station_id, assignee_id, created_by));
create policy "tasks delete" on tasks for delete to authenticated using (created_by = auth.uid() or public.is_board());

drop policy if exists "tcomments read" on task_comments;
drop policy if exists "tcomments insert" on task_comments;
drop policy if exists "tcomments delete" on task_comments;
create policy "tcomments read" on task_comments for select to authenticated
  using (not public.has_blocked(author_id) and exists(select 1 from tasks t where t.id = task_id and public.can_see_task(t.station_id, t.assignee_id, t.created_by)));
create policy "tcomments insert" on task_comments for insert to authenticated
  with check (author_id = auth.uid() and exists(select 1 from tasks t where t.id = task_id and public.can_see_task(t.station_id, t.assignee_id, t.created_by)));
create policy "tcomments delete" on task_comments for delete to authenticated using (author_id = auth.uid() or public.is_admin());

create or replace function public.tasks_before() returns trigger language plpgsql as $$
begin
  new.completed_at := case when new.status = 'done' then coalesce(new.completed_at, now()) else null end;
  if new.assign_all then
    new.assignee_ids := '{}';
  elsif tg_op = 'INSERT' then
    if cardinality(new.assignee_ids) = 0 and new.assignee_id is not null then new.assignee_ids := array[new.assignee_id]; end if;
  elsif new.assignee_ids is not distinct from old.assignee_ids and new.assignee_id is distinct from old.assignee_id then
    -- an older client writing assignee_id only, or a deleted profile (on delete set null)
    new.assignee_ids := case when new.assignee_id is null then array_remove(old.assignee_ids, old.assignee_id) else array[new.assignee_id] end;
  end if;
  new.assignee_ids := array(select u from unnest(new.assignee_ids) with ordinality as x(u, n) where u is not null group by u order by min(n));
  new.assignee_id := new.assignee_ids[1];
  return new;
end $$;
drop trigger if exists tasks_before on tasks;
create trigger tasks_before before insert or update on tasks for each row execute function public.tasks_before();

-- a deleted account leaves the assignee lists
create or replace function public.tasks_drop_assignee() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  update tasks set assignee_ids = array_remove(assignee_ids, old.id) where old.id = any(assignee_ids);
  return null;
end $$;
drop trigger if exists tasks_drop_assignee on profiles;
create trigger tasks_drop_assignee after delete on profiles for each row execute function public.tasks_drop_assignee();


-- ── MESSAGING ───────────────────────────────────────────────────────────────
create table if not exists conversations (
  id                uuid primary key default gen_random_uuid(),
  type              text not null check (type in ('group', 'dm')),
  name              text,
  avatar_url        text,
  created_by        uuid references profiles(id) on delete set null,
  pinned_message_id uuid,           -- 📌 set by Uluslararası Büro only (see pin_message)
  pinned_by         uuid references profiles(id) on delete set null,
  last_message_at   timestamptz not null default now(),
  created_at        timestamptz not null default now()
);
create table if not exists conversation_members (
  conversation_id uuid not null references conversations(id) on delete cascade,
  user_id         uuid not null references profiles(id) on delete cascade,
  is_admin        boolean not null default false,
  muted           boolean not null default false,
  last_read_at    timestamptz not null default now(),
  joined_at       timestamptz not null default now(),
  primary key (conversation_id, user_id)
);
create index if not exists conv_members_user_idx on conversation_members(user_id);

create table if not exists messages (
  id              uuid primary key default gen_random_uuid(),
  conversation_id uuid not null references conversations(id) on delete cascade,
  sender_id       uuid references profiles(id) on delete set null,
  kind            text not null default 'text' check (kind in ('text', 'image', 'file', 'audio', 'gif', 'poll', 'system')),
  content         text,
  attachment_url  text,             -- public URL (image, gif, audio) or storage path (file)
  attachment_name text,
  attachment_size bigint,
  mentions        uuid[] not null default '{}',
  reply_to        uuid references messages(id) on delete set null,
  deleted_at      timestamptz,
  created_at      timestamptz not null default now()
);
alter table messages add column if not exists forwarded boolean not null default false;
create index if not exists messages_conv_idx on messages(conversation_id, created_at desc);
do $$ begin
  alter table conversations add constraint conversations_pinned_fk foreign key (pinned_message_id) references messages(id) on delete set null;
exception when duplicate_object then null; end $$;

alter table conversations enable row level security;
alter table conversation_members enable row level security;
alter table messages enable row level security;

create or replace function public.is_member_of(cid uuid) returns boolean
language sql stable security definer set search_path = public as $$
  select exists(select 1 from conversation_members where conversation_id = cid and user_id = auth.uid())
$$;
create or replace function public.is_conv_admin(cid uuid) returns boolean
language sql stable security definer set search_path = public as $$
  select exists(select 1 from conversation_members where conversation_id = cid and user_id = auth.uid() and is_admin)
$$;

-- ── SIGNALEMENTS (reports) ───────────────────────────────────────────────────
-- Any active member can report a post, comment, message, event, task or user.
-- Reports land in the Yönetici panel of the admins (président & secrétaire): they
-- are notified, see every report and — for a reported message — can open that one
-- conversation read-only while the report is open.
create table if not exists reports (
  id              uuid primary key default gen_random_uuid(),
  reporter_id     uuid references profiles(id) on delete set null,
  kind            text not null check (kind in ('message', 'post', 'comment', 'user', 'event', 'task')),
  target_id       uuid not null,
  conversation_id uuid references conversations(id) on delete cascade,  -- set for message reports
  reason          text,
  status          text not null default 'open' check (status in ('open', 'resolved', 'dismissed')),
  resolved_by     uuid references profiles(id) on delete set null,
  resolved_at     timestamptz,
  created_at      timestamptz not null default now()
);
create index if not exists reports_status_idx on reports(status, created_at desc);
create index if not exists reports_conv_idx on reports(conversation_id);
alter table reports enable row level security;
drop policy if exists "reports insert" on reports;
drop policy if exists "reports read" on reports;
drop policy if exists "reports manage" on reports;
create policy "reports insert" on reports for insert to authenticated with check (reporter_id = auth.uid() and public.is_active());
create policy "reports read"   on reports for select to authenticated using (reporter_id = auth.uid() or public.is_admin());
create policy "reports manage" on reports for update to authenticated using (public.is_admin()) with check (public.is_admin());

-- Admins may read a conversation only while it has an open report on one of its messages.
create or replace function public.can_review_conversation(cid uuid) returns boolean
language sql stable security definer set search_path = public as $$
  select public.is_admin() and exists(
    select 1 from reports r where r.conversation_id = cid and r.status = 'open'
  )
$$;

-- File a report (any active member). Notifies the admins (président & secrétaire).
create or replace function public.report_content(p_kind text, p_target uuid, p_conversation uuid, p_reason text)
returns uuid language plpgsql security definer set search_path = public as $$
declare rid uuid; who text;
begin
  if not public.is_active() then raise exception 'not allowed'; end if;
  insert into reports (reporter_id, kind, target_id, conversation_id, reason)
  values (auth.uid(), p_kind, p_target, p_conversation, nullif(p_reason, ''))
  returning id into rid;
  select full_name into who from profiles where id = auth.uid();
  insert into notifications (user_id, type, title, body, link, actor_id)
  select pr.id, 'report', 'Yeni şikayet',
         coalesce(who, 'Bir üye') || ' bir ' || p_kind || ' bildirdi' || coalesce(' · ' || nullif(p_reason, ''), ''),
         '/yonetici?tab=reports', auth.uid()
    from profiles pr where pr.app_role = 'admin' and pr.status = 'active' and pr.id <> auth.uid();
  return rid;
end $$;

-- Resolve / dismiss a report (admins only).
create or replace function public.resolve_report(rid uuid, p_status text)
returns void language plpgsql security definer set search_path = public as $$
begin
  if not public.is_admin() then raise exception 'not allowed'; end if;
  if p_status not in ('resolved', 'dismissed') then raise exception 'bad status'; end if;
  update reports set status = p_status, resolved_by = auth.uid(), resolved_at = now() where id = rid;
end $$;

drop policy if exists "conv read" on conversations;
drop policy if exists "conv insert" on conversations;
drop policy if exists "conv update" on conversations;
drop policy if exists "conv delete" on conversations;
create policy "conv read"   on conversations for select to authenticated using (public.is_member_of(id) or created_by = auth.uid() or public.can_review_conversation(id));
create policy "conv insert" on conversations for insert to authenticated with check (created_by = auth.uid() and public.is_active());
create policy "conv update" on conversations for update to authenticated using (public.is_conv_admin(id) or public.is_admin());
create policy "conv delete" on conversations for delete to authenticated using (public.is_conv_admin(id) or public.is_admin());

-- Pinning keeps the rest of the row read-only for group admins too.
create or replace function public.conv_guard_pin() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is not null and (new.pinned_message_id is distinct from old.pinned_message_id) and not public.is_intl() then
    new.pinned_message_id := old.pinned_message_id;
    new.pinned_by := old.pinned_by;
  end if;
  return new;
end $$;
drop trigger if exists conv_guard_pin on conversations;
create trigger conv_guard_pin before update on conversations for each row execute function public.conv_guard_pin();

drop policy if exists "cm read" on conversation_members;
drop policy if exists "cm insert" on conversation_members;
drop policy if exists "cm update self" on conversation_members;
drop policy if exists "cm update admin" on conversation_members;
drop policy if exists "cm delete" on conversation_members;
create policy "cm read"   on conversation_members for select to authenticated using (public.is_member_of(conversation_id) or public.can_review_conversation(conversation_id));
create policy "cm insert" on conversation_members for insert to authenticated with check (
  public.is_conv_admin(conversation_id) or exists(select 1 from conversations c where c.id = conversation_id and c.created_by = auth.uid())
);
create policy "cm update self"  on conversation_members for update to authenticated using (user_id = auth.uid()) with check (user_id = auth.uid());
create policy "cm update admin" on conversation_members for update to authenticated using (public.is_conv_admin(conversation_id));

-- "cm update self" exists for muted/last_read_at: only a group admin may grant admin.
create or replace function public.guard_conv_admin() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is not null and new.is_admin is distinct from old.is_admin
     and not public.is_conv_admin(old.conversation_id) and not public.is_admin() then
    new.is_admin := old.is_admin;
  end if;
  return new;
end $$;
drop trigger if exists guard_conv_admin on conversation_members;
create trigger guard_conv_admin before update on conversation_members for each row execute function public.guard_conv_admin();
create policy "cm delete" on conversation_members for delete to authenticated using (user_id = auth.uid() or public.is_conv_admin(conversation_id));

-- True when the two people of a direct conversation have blocked each other, either way.
create or replace function public.dm_blocked(cid uuid) returns boolean
language sql stable security definer set search_path = public as $$
  select exists(
    select 1 from conversations c
      join conversation_members o on o.conversation_id = c.id and o.user_id <> auth.uid()
      join user_blocks u on (u.blocker_id = auth.uid() and u.blocked_id = o.user_id)
                         or (u.blocker_id = o.user_id and u.blocked_id = auth.uid())
     where c.id = cid and c.type = 'dm')
$$;

drop policy if exists "msg read" on messages;
drop policy if exists "msg insert" on messages;
drop policy if exists "msg update" on messages;
create policy "msg read"   on messages for select to authenticated using ((public.is_member_of(conversation_id) and not public.has_blocked(sender_id)) or public.can_review_conversation(conversation_id));
create policy "msg insert" on messages for insert to authenticated with check (sender_id = auth.uid() and public.is_member_of(conversation_id) and not public.dm_blocked(conversation_id));
create policy "msg update" on messages for update to authenticated using (sender_id = auth.uid());
drop policy if exists "msg delete" on messages;
create policy "msg delete" on messages for delete to authenticated using (sender_id = auth.uid() or public.is_admin());

-- ❤️ Message reactions (a simple like). Visible to the conversation's members.
create table if not exists message_likes (
  message_id uuid not null references messages(id) on delete cascade,
  user_id    uuid not null references profiles(id) on delete cascade,
  created_at timestamptz not null default now(),
  primary key (message_id, user_id)
);
create index if not exists message_likes_msg_idx on message_likes(message_id);
alter table message_likes enable row level security;
drop policy if exists "mlikes read" on message_likes;
drop policy if exists "mlikes insert" on message_likes;
drop policy if exists "mlikes delete" on message_likes;
create policy "mlikes read"   on message_likes for select to authenticated
  using (exists(select 1 from messages m where m.id = message_id and public.is_member_of(m.conversation_id)));
create policy "mlikes insert" on message_likes for insert to authenticated
  with check (user_id = auth.uid() and exists(select 1 from messages m where m.id = message_id and public.is_member_of(m.conversation_id)));
create policy "mlikes delete" on message_likes for delete to authenticated using (user_id = auth.uid());
-- Reactions: 5 emojis to choose from, one per member and message (27/11/2026).
alter table message_likes add column if not exists emoji text not null default '❤️';
do $$ begin
  alter table message_likes add constraint message_likes_emoji_check check (emoji in ('❤️', '👍', '😂', '😮', '🙏'));
exception when duplicate_object then null; end $$;
drop policy if exists "mlikes update" on message_likes;
create policy "mlikes update" on message_likes for update to authenticated
  using (user_id = auth.uid()) with check (user_id = auth.uid());

create or replace function public.pin_message(cid uuid, mid uuid) returns void
language plpgsql security definer set search_path = public as $$
begin
  if not public.is_intl() or not public.is_member_of(cid) then raise exception 'only Uluslararası Büro can pin'; end if;
  if mid is not null and not exists(select 1 from messages where id = mid and conversation_id = cid) then raise exception 'bad message'; end if;
  update conversations set pinned_message_id = mid, pinned_by = case when mid is null then null else auth.uid() end where id = cid;
end $$;

create or replace function public.open_dm(other uuid) returns uuid
language plpgsql security definer set search_path = public as $$
declare cid uuid;
begin
  if not public.is_active() then raise exception 'inactive'; end if;
  if exists(select 1 from user_blocks where (blocker_id = auth.uid() and blocked_id = other) or (blocker_id = other and blocked_id = auth.uid())) then
    raise exception 'blocked';
  end if;
  select c.id into cid from conversations c
   where c.type = 'dm'
     and exists(select 1 from conversation_members m where m.conversation_id = c.id and m.user_id = auth.uid())
     and exists(select 1 from conversation_members m where m.conversation_id = c.id and m.user_id = other)
   limit 1;
  if cid is null then
    insert into conversations (type, created_by) values ('dm', auth.uid()) returning id into cid;
    insert into conversation_members (conversation_id, user_id) values (cid, auth.uid()), (cid, other);
  end if;
  return cid;
end $$;

create or replace function public.my_conversations()
returns table(id uuid, type text, name text, avatar_url text, last_message_at timestamptz, unread bigint, mentioned boolean,
              muted boolean, last_content text, last_kind text, last_sender uuid, other_id uuid, other_last_read timestamptz)
language sql stable security definer set search_path = public as $$
  select c.id, c.type, c.name, c.avatar_url, c.last_message_at,
         (select count(*) from messages x where x.conversation_id = c.id and x.created_at > me.last_read_at
            and x.sender_id is distinct from auth.uid() and x.kind <> 'system' and x.deleted_at is null
            and not public.has_blocked(x.sender_id)),
         exists(select 1 from messages x where x.conversation_id = c.id and x.created_at > me.last_read_at and auth.uid() = any(x.mentions)),
         me.muted, lm.content, lm.kind, lm.sender_id,
         o.user_id, o.last_read_at
    from conversations c
    join conversation_members me on me.conversation_id = c.id and me.user_id = auth.uid()
    left join lateral (select user_id, last_read_at from conversation_members m2
                        where m2.conversation_id = c.id and m2.user_id <> auth.uid() order by joined_at limit 1) o on c.type = 'dm'
    left join lateral (select content, kind, sender_id from messages m where m.conversation_id = c.id and m.deleted_at is null
                          and not public.has_blocked(m.sender_id)
                        order by created_at desc limit 1) lm on true
   order by c.last_message_at desc
$$;

-- Mark a conversation read and clear its bell entry in one call.
create or replace function public.mark_read(cid uuid) returns void
language sql security definer set search_path = public as $$
  update conversation_members set last_read_at = now() where conversation_id = cid and user_id = auth.uid();
  update notifications set read_at = now() where user_id = auth.uid() and group_key = 'conv:' || cid and read_at is null;
$$;

-- On every message: bump the conversation, give the sender a point, notify members.
create or replace function public.messages_after_insert() returns trigger
language plpgsql security definer set search_path = public as $$
declare
  conv conversations;
  sender_name text;
  preview text;
begin
  select * into conv from conversations where id = new.conversation_id;
  update conversations set last_message_at = new.created_at where id = new.conversation_id;
  update conversation_members set last_read_at = new.created_at where conversation_id = new.conversation_id and user_id = new.sender_id;
  if new.kind = 'system' or new.sender_id is null then return null; end if;

  perform public.add_points(new.sender_id, 1);

  select full_name into sender_name from profiles where id = new.sender_id;
  preview := case new.kind
    when 'image' then '📷 Fotoğraf' when 'file' then '📎 ' || coalesce(new.attachment_name, 'Dosya')
    when 'audio' then '🎤 Sesli mesaj' when 'gif' then 'GIF' when 'poll' then '📊 ' || coalesce(new.content, 'Anket')
    else left(coalesce(new.content, ''), 140) end;

  -- one grouped bell entry per conversation and member (count = unread messages)
  insert into notifications (user_id, type, title, body, link, actor_id, group_key)
  select m.user_id, 'message',
         case when conv.type = 'group' then coalesce(conv.name, 'Grup') else sender_name end,
         case when conv.type = 'group' then sender_name || ': ' || preview else preview end,
         '/messages/' || conv.id, new.sender_id, 'conv:' || conv.id
    from conversation_members m
   where m.conversation_id = conv.id and m.user_id <> new.sender_id and not m.muted
     and public.wants(m.user_id, 'messages')
  on conflict (user_id, group_key) where group_key is not null do update
     set title = excluded.title, body = excluded.body, actor_id = excluded.actor_id, created_at = now(), pushed_at = null,
         count = case when notifications.read_at is null then notifications.count + 1 else 1 end, read_at = null;

  -- @mentions get their own entry (even in muted groups)
  insert into notifications (user_id, type, title, body, link, actor_id)
  select m.user_id, 'mention', sender_name || ' seni etiketledi', left(coalesce(new.content, ''), 140), '/messages/' || conv.id, new.sender_id
    from conversation_members m
   where m.conversation_id = conv.id and m.user_id = any(new.mentions) and m.user_id <> new.sender_id;
  return null;
end $$;
drop trigger if exists messages_after_insert on messages;
create trigger messages_after_insert after insert on messages for each row execute function public.messages_after_insert();

-- ── POLLS (feed posts and chat messages share the same tables) ─────────────
create table if not exists polls (
  id         uuid primary key default gen_random_uuid(),
  post_id    uuid unique references posts(id) on delete cascade,
  message_id uuid unique references messages(id) on delete cascade,
  question   text not null,
  multiple   boolean not null default false,
  check ((post_id is null) <> (message_id is null))
);
create table if not exists poll_options (
  id       uuid primary key default gen_random_uuid(),
  poll_id  uuid not null references polls(id) on delete cascade,
  label    text not null,
  position int not null default 0
);
create table if not exists poll_votes (
  poll_id   uuid not null references polls(id) on delete cascade,
  option_id uuid not null references poll_options(id) on delete cascade,
  user_id   uuid not null references profiles(id) on delete cascade,
  primary key (option_id, user_id)
);
alter table polls enable row level security;
alter table poll_options enable row level security;
alter table poll_votes enable row level security;

create or replace function public.can_see_poll(pid uuid) returns boolean
language sql stable security definer set search_path = public as $$
  select exists(select 1 from polls p where p.id = pid and (
    (p.post_id is not null and public.is_active())
    or (p.message_id is not null and exists(select 1 from messages m where m.id = p.message_id and public.is_member_of(m.conversation_id)))))
$$;
-- Uses the row's own columns: during INSERT … RETURNING the new poll is not yet visible to a sub-query.
create or replace function public.can_see_poll_parent(post uuid, msg uuid) returns boolean
language sql stable security definer set search_path = public as $$
  select (post is not null and public.is_active())
      or exists(select 1 from messages m where m.id = msg and public.is_member_of(m.conversation_id))
$$;
create or replace function public.owns_poll_parent(post uuid, msg uuid) returns boolean
language sql stable security definer set search_path = public as $$
  select exists(select 1 from posts where id = post and author_id = auth.uid())
      or exists(select 1 from messages where id = msg and sender_id = auth.uid())
$$;
drop policy if exists "polls read" on polls;
drop policy if exists "polls insert" on polls;
drop policy if exists "options read" on poll_options;
drop policy if exists "options insert" on poll_options;
drop policy if exists "votes read" on poll_votes;
drop policy if exists "votes own" on poll_votes;
create policy "polls read"     on polls for select to authenticated using (public.can_see_poll_parent(post_id, message_id));
create policy "polls insert"   on polls for insert to authenticated with check (public.owns_poll_parent(post_id, message_id));
create policy "options read"   on poll_options for select to authenticated using (public.can_see_poll(poll_id));
create policy "options insert" on poll_options for insert to authenticated
  with check (exists(select 1 from polls p where p.id = poll_id and public.owns_poll_parent(p.post_id, p.message_id)));
create policy "votes read" on poll_votes for select to authenticated using (public.can_see_poll(poll_id));
create policy "votes own"  on poll_votes for all to authenticated using (user_id = auth.uid())
  with check (user_id = auth.uid() and public.can_see_poll(poll_id));

-- ── NOTIFICATION TRIGGERS ───────────────────────────────────────────────────
-- Görev: every newly added assignee, or the whole station for "Tüm ekip".
create or replace function public.tasks_notify() returns trigger
language plpgsql security definer set search_path = public as $$
declare actor text;
begin
  if not (tg_op = 'INSERT' or new.assignee_ids is distinct from old.assignee_ids or new.assign_all is distinct from old.assign_all) then
    return null;
  end if;
  select full_name into actor from profiles where id = new.created_by;
  insert into notifications (user_id, type, title, body, link, actor_id)
  select p.id, 'task', 'Yeni görev', new.title || coalesce(' · ' || actor, ''), '/gorevler?open=' || new.id, new.created_by
    from profiles p
   where p.status = 'active' and p.id is distinct from auth.uid() and public.wants(p.id, 'tasks')
     and ((new.assign_all and p.station_id = new.station_id and (tg_op = 'INSERT' or not old.assign_all))
       or (p.id = any(new.assignee_ids) and (tg_op = 'INSERT' or not p.id = any(old.assignee_ids))));
  return null;
end $$;
drop trigger if exists tasks_notify on tasks;
create trigger tasks_notify after insert or update on tasks for each row execute function public.tasks_notify();

-- Etkinlik: members of the event's station (everyone when station is null).
create or replace function public.events_notify() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  insert into notifications (user_id, type, title, body, link, actor_id)
  select p.id, 'event', case when new.is_private then '🔒 Yeni etkinlik' else 'Yeni etkinlik' end,
         new.title || ' · ' || to_char(new.starts_at at time zone 'Europe/Paris', 'DD.MM HH24:MI'),
         '/agenda?event=' || new.id, new.created_by
    from profiles p
   where p.status = 'active' and p.id is distinct from new.created_by and public.wants(p.id, 'events')
     and (new.station_id is null or p.station_id = new.station_id);
  return null;
end $$;
drop trigger if exists events_notify on events;
create trigger events_notify after insert on events for each row execute function public.events_notify();

-- Yeni üye: everybody hears when a member is approved.
create or replace function public.members_notify() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if old.status <> 'active' and new.status = 'active' then
    insert into notifications (user_id, type, title, body, link, actor_id)
    select p.id, 'member', 'Yeni üye', new.full_name || ' aramıza katıldı 👋', '/annuaire?member=' || new.id, new.id
      from profiles p where p.status = 'active' and p.id <> new.id and public.wants(p.id, 'members');
  end if;
  return null;
end $$;
drop trigger if exists members_notify on profiles;
create trigger members_notify after update of status on profiles for each row execute function public.members_notify();

create or replace function public.comments_notify() returns trigger
language plpgsql security definer set search_path = public as $$
declare owner uuid; who text;
begin
  select author_id into owner from posts where id = new.post_id;
  select full_name into who from profiles where id = new.author_id;
  if owner is not null and owner <> new.author_id then
    insert into notifications (user_id, type, title, body, link, actor_id)
    values (owner, 'comment', who || ' yorum yaptı', left(new.content, 140), '/feed?post=' || new.post_id, new.author_id);
  end if;
  return null;
end $$;
drop trigger if exists comments_notify on post_comments;
create trigger comments_notify after insert on post_comments for each row execute function public.comments_notify();

-- Same list as MENTION_GROUPS in lib/constants.ts.
create or replace function public.mention_group_positions(g text) returns text[]
language sql immutable set search_path = public as $$
  select case g
    when 'board' then array['Başkan', 'Sekreter', 'Sayman', 'Proje Direktörü', 'Dış İlişkiler Direktörü', 'İç İlişkiler Direktörü',
                            'Kurumsal İletişim Direktörü', 'Eğitim Koordinatörü', 'Avrupa Birliği Projeler Sorumlusu']
    when 'exec' then array['İnovasyon ve Girişimcilik Proje Direktörü', 'Kültür ve Sanat Proje Direktörü', 'Gençlik ve Çevre Proje Direktörü',
                           'Dezavantajlı Gruplar ve Sosyal Dahil Etme Proje Direktörü', 'Demokratik Katılım Proje Direktörü', 'Gençlik Sağlığı Proje Direktörü']
    else array[g]
  end
$$;

-- Feed "@": the post text is resolved at publish time (lib/mentions.ts, same rules).
create or replace function public.mention_norm(t text) returns text
language sql immutable set search_path = public as $$
  select lower(translate(coalesce(t, ''), 'İIıŞşĞğÇçÖöÜüÂâÎîÛû', 'iiissggccoouuaaiiuu'))
$$;

-- Same list as MENTION_GROUPS in lib/constants.ts.
create or replace function public.mention_group_labels() returns table(id text, label text)
language sql immutable set search_path = public as $$
  values ('board', 'Yönetim Kurulu'), ('exec', 'Yürütme Kurulu'), ('Başkan', 'Başkanlar'), ('Sekreter', 'Sekreterler'),
         ('Sayman', 'Saymanlar'), ('Proje Direktörü', 'Proje Direktörleri'), ('Dış İlişkiler Direktörü', 'Dış İlişkiler Direktörleri'),
         ('İç İlişkiler Direktörü', 'İç İlişkiler Direktörleri'), ('Kurumsal İletişim Direktörü', 'Kurumsal İletişim Direktörleri')
$$;

-- true when the text holds "@label" as a whole tag
create or replace function public.has_mention(normed text, label text) returns boolean
language sql immutable set search_path = public as $$
  select normed ~ ('(^|[^[:alnum:]])@' || regexp_replace(public.mention_norm(label), '([.*+?^${}()|\[\]\\-])', '\\\1', 'g') || '($|[^[:alnum:]])')
$$;

create or replace function public.posts_resolve_mentions() returns trigger
language plpgsql security definer set search_path = public as $$
declare n text := public.mention_norm(new.content);
begin
  if position('@' in n) = 0 then
    new.mentions := '{}'; new.mention_stations := '{}'; new.mention_groups := '{}';
    return new;
  end if;
  new.mentions := array(select p.id from profiles p where p.status = 'active' and p.full_name <> '' and public.has_mention(n, p.full_name));
  new.mention_stations := array(select s.id from stations s where public.has_mention(n, s.name));
  new.mention_groups := array(select g.id from public.mention_group_labels() g where public.has_mention(n, g.label));
  return new;
end $$;
drop trigger if exists posts_resolve_mentions on posts;
create trigger posts_resolve_mentions before insert or update of content on posts for each row execute function public.posts_resolve_mentions();

-- Everyone pinged gets one "mention" notification (like chat @mentions, regardless of preferences).
create or replace function public.posts_mention_notify() returns trigger
language plpgsql security definer set search_path = public as $$
declare who text; positions text[];
begin
  if cardinality(new.mentions) + cardinality(new.mention_stations) + cardinality(new.mention_groups) = 0 then return null; end if;
  select full_name into who from profiles where id = new.author_id;
  select coalesce(array_agg(x), '{}') into positions from unnest(new.mention_groups) g, unnest(public.mention_group_positions(g)) x;
  insert into notifications (user_id, type, title, body, link, actor_id)
  select p.id, 'mention', coalesce(who, 'YouthStation') || ' seni etiketledi', left(new.content, 140), '/feed?post=' || new.id, new.author_id
    from profiles p
   where p.status = 'active' and p.id is distinct from new.author_id
     and (p.id = any(new.mentions) or p.station_id = any(new.mention_stations) or p.position = any(positions));
  return null;
end $$;
drop trigger if exists posts_mention_notify on posts;
create trigger posts_mention_notify after insert on posts for each row execute function public.posts_mention_notify();

-- Keep at most 5 notifications per member: a new one pushes the oldest out.
create or replace function public.cap_notifications() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  -- chat entries (one per conversation) stay out of the count: they never show in the bell
  delete from notifications n
   where n.user_id = new.user_id
     and n.type <> 'message'
     and n.id not in (
       select id from notifications where user_id = new.user_id and type <> 'message' order by created_at desc limit 5
     );
  return null;
end $$;
drop trigger if exists cap_notifications on notifications;
create trigger cap_notifications after insert on notifications for each row execute function public.cap_notifications();

-- Nobody is notified by someone they blocked.
create or replace function public.skip_blocked_notification() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if new.actor_id is not null and exists(select 1 from user_blocks where blocker_id = new.user_id and blocked_id = new.actor_id) then
    return null;
  end if;
  return new;
end $$;
drop trigger if exists skip_blocked_notification on notifications;
create trigger skip_blocked_notification before insert on notifications for each row execute function public.skip_blocked_notification();

-- ── POINTS & GRADES ─────────────────────────────────────────────────────────
-- The more active a member is, the higher they climb:
--   görev completed +10 · event created +5 · post +3 · story +2 · comment +2
--   like +1 · poll vote +1 · task comment +1 · message +1
-- Every rule works both ways (unlike, deleted post, reopened task…) so points cannot be farmed.
create or replace function public.points_for_post() returns trigger language plpgsql security definer set search_path = public as $$
declare r posts := case when tg_op = 'DELETE' then old else new end;
begin
  perform public.add_points(r.author_id, (case when r.kind = 'welcome' then 0 else 3 end) * (case when tg_op = 'DELETE' then -1 else 1 end));
  return null;
end $$;
drop trigger if exists points_post on posts;
create trigger points_post after insert or delete on posts for each row execute function public.points_for_post();

create or replace function public.points_simple() returns trigger language plpgsql security definer set search_path = public as $$
declare row jsonb := to_jsonb(case when tg_op = 'DELETE' then old else new end);
begin
  perform public.add_points(
    coalesce(row->>'author_id', row->>'created_by', row->>'user_id')::uuid,
    (case tg_table_name when 'post_comments' then 2 when 'stories' then 2 when 'events' then 5 else 1 end)
      * (case when tg_op = 'DELETE' then -1 else 1 end));
  return null;
end $$;
drop trigger if exists points_comment on post_comments;
drop trigger if exists points_like on post_likes;
drop trigger if exists points_story on stories;
drop trigger if exists points_event on events;
drop trigger if exists points_vote on poll_votes;
drop trigger if exists points_tcomment on task_comments;
create trigger points_comment after insert or delete on post_comments for each row execute function public.points_simple();
create trigger points_like after insert or delete on post_likes    for each row execute function public.points_simple();
create trigger points_story after insert or delete on stories       for each row execute function public.points_simple();
create trigger points_event after insert or delete on events        for each row execute function public.points_simple();
create trigger points_vote after insert or delete on poll_votes    for each row execute function public.points_simple();
create trigger points_tcomment after insert or delete on task_comments for each row execute function public.points_simple();

-- A finished görev rewards each assignee ("Tüm ekip" tasks: shared, no individual points).
create or replace function public.points_task_done() returns trigger language plpgsql security definer set search_path = public as $$
declare u uuid;
begin
  if new.status = 'done' and old.status <> 'done' then
    foreach u in array new.assignee_ids loop perform public.add_points(u, 10); end loop;
  elsif old.status = 'done' and new.status <> 'done' then
    foreach u in array old.assignee_ids loop perform public.add_points(u, -10); end loop;
  end if;
  return null;
end $$;
drop trigger if exists points_task on tasks;
create trigger points_task after update of status on tasks for each row execute function public.points_task_done();

-- Recomputes everyone's score from the data (run at the end of this script).
create or replace function public.recompute_points() returns void language plpgsql security definer set search_path = public as $$
begin
  perform set_config('ysa.trusted', 'on', true);
  update profiles p set points =
      (select count(*) from messages m where m.sender_id = p.id and m.kind <> 'system')
    + (select count(*) * 3 from posts x where x.author_id = p.id and x.kind <> 'welcome')
    + (select count(*) * 2 from post_comments x where x.author_id = p.id)
    + (select count(*) from post_likes x where x.user_id = p.id)
    + (select count(*) * 2 from stories x where x.author_id = p.id)
    + (select count(*) * 5 from events x where x.created_by = p.id)
    + (select count(*) from poll_votes x where x.user_id = p.id)
    + (select count(*) from task_comments x where x.author_id = p.id)
    + (select count(*) * 10 from tasks x where x.status = 'done' and p.id = any(x.assignee_ids))
  where true;   -- Supabase's safeupdate refuses an UPDATE without WHERE
  perform set_config('ysa.trusted', 'off', true);
end $$;
create or replace function public.member_rank(uid uuid) returns table(points int, rank bigint, total bigint)
language sql stable security definer set search_path = public as $$
  select p.points,
         (select count(*) + 1 from profiles q where q.status = 'active' and q.points > p.points),
         (select count(*) from profiles q where q.status = 'active')
    from profiles p where p.id = uid and public.is_active()
$$;

-- ── STORAGE ─────────────────────────────────────────────────────────────────
-- media: public (avatars, images, stories, voice notes, group pictures)
-- files: private PDFs & documents — "<conversation id>/…" for chats, "feed/…" for posts.
insert into storage.buckets (id, name, public) values ('media', 'media', true) on conflict (id) do nothing;
insert into storage.buckets (id, name, public, file_size_limit) values ('files', 'files', false, 26214400) on conflict (id) do nothing;

drop policy if exists "media read" on storage.objects;
drop policy if exists "media write" on storage.objects;
drop policy if exists "media delete" on storage.objects;
drop policy if exists "files read" on storage.objects;
drop policy if exists "files write" on storage.objects;
drop policy if exists "files delete" on storage.objects;
-- Files stay reachable through their public URL (public bucket), but only active members
-- can list the bucket: without this anyone could enumerate members' photos and voice notes.
create policy "media read"   on storage.objects for select to authenticated using (bucket_id = 'media' and public.is_active());
create policy "media write"  on storage.objects for insert to authenticated
  with check (bucket_id = 'media' and (storage.foldername(name))[1] = auth.uid()::text);
create policy "media delete" on storage.objects for delete to authenticated
  using (bucket_id = 'media' and ((storage.foldername(name))[1] = auth.uid()::text or public.is_admin()));

create or replace function public.can_access_file(path text) returns boolean
language plpgsql stable security definer set search_path = public as $$
declare top text := split_part(path, '/', 1);
begin
  if not public.is_active() then return false; end if;
  if top = 'feed' then return true; end if;
  return top ~ '^[0-9a-f-]{36}$' and public.is_member_of(top::uuid);
end $$;
create policy "files read"   on storage.objects for select to authenticated using (bucket_id = 'files' and public.can_access_file(name));
create policy "files write"  on storage.objects for insert to authenticated with check (bucket_id = 'files' and public.can_access_file(name));
create policy "files delete" on storage.objects for delete to authenticated using (bucket_id = 'files' and (owner = auth.uid() or public.is_admin()));

-- ── CLEANUP: remove the former "moderator" feature (now handled by admins) ────
-- Safe to run on a database that never had it. Drop the objects that depended on
-- the old moderator functions FIRST, then the functions themselves.
drop policy if exists "reports moderate" on reports;           -- old name (now "reports manage")
drop table if exists public.moderation_log;                   -- also drops its "modlog read" policy
drop table if exists public.moderator_emails;
drop function if exists public.moderator_open_conversation(uuid);
drop function if exists public.log_moderation(text, jsonb);
drop function if exists public.can_moderate_conversation(uuid);
drop function if exists public.can_moderate();
drop function if exists public.is_moderator();
drop function if exists public.is_moderator_email(text);

-- ── 27/11/2026: edits, ⭐ messages, shared notes, feed post alerts ─────────────

-- ── 1. Messages et posts modifiables (« düzenlendi ») ─────────────────────────
alter table messages add column if not exists edited_at timestamptz;
alter table posts    add column if not exists edited_at timestamptz;

-- A sender may only change the text of a text message (or delete it): every other
-- column stays as it was, whatever the client sends.
create or replace function public.messages_guard_update() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is null then return new; end if;
  new.conversation_id := old.conversation_id;
  new.sender_id       := old.sender_id;
  new.kind            := old.kind;
  new.created_at      := old.created_at;
  new.reply_to        := old.reply_to;
  new.forwarded       := old.forwarded;
  if old.deleted_at is not null then return old; end if;
  if new.deleted_at is not null then
    -- deletion: the client clears content and attachment
    new.edited_at := old.edited_at;
    return new;
  end if;
  new.attachment_url  := old.attachment_url;
  new.attachment_name := old.attachment_name;
  new.attachment_size := old.attachment_size;
  if new.content is distinct from old.content then
    if old.kind <> 'text' or coalesce(btrim(new.content), '') = '' then
      new.content := old.content;
      new.mentions := old.mentions;
    else
      new.edited_at := now();
    end if;
  else
    new.mentions := old.mentions;
    new.edited_at := old.edited_at;
  end if;
  return new;
end $$;
drop trigger if exists messages_guard_update on messages;
create trigger messages_guard_update before update on messages for each row execute function public.messages_guard_update();

create or replace function public.posts_mark_edited() returns trigger
language plpgsql set search_path = public as $$
begin
  if new.content is distinct from old.content then new.edited_at := now(); else new.edited_at := old.edited_at; end if;
  return new;
end $$;
drop trigger if exists posts_mark_edited on posts;
create trigger posts_mark_edited before update on posts for each row execute function public.posts_mark_edited();

-- ── 2. Messages importants (⭐ Yıldızlı mesajlar), propres à chaque membre ─────
create table if not exists message_stars (
  user_id    uuid not null references profiles(id) on delete cascade,
  message_id uuid not null references messages(id) on delete cascade,
  created_at timestamptz not null default now(),
  primary key (user_id, message_id)
);
create index if not exists message_stars_msg_idx on message_stars(message_id);
alter table message_stars enable row level security;
drop policy if exists "stars own" on message_stars;
create policy "stars own" on message_stars for all to authenticated
  using (user_id = auth.uid())
  with check (user_id = auth.uid() and exists(select 1 from messages m where m.id = message_id and public.is_member_of(m.conversation_id)));

-- ── 3. Notes partagées entre stations ─────────────────────────────────────────
-- A note belongs to a station; its members, the stations it is shared with and
-- the Uluslararası Yönetim Kurulu can read and edit it. Misafir accounts cannot.
create table if not exists notes (
  id              uuid primary key default gen_random_uuid(),
  station_id      text not null references stations(id) on delete cascade,
  shared_stations text[] not null default '{}',
  title           text not null default '',
  content         text not null default '',
  color           text,
  pinned          boolean not null default false,
  created_by      uuid references profiles(id) on delete set null,
  updated_by      uuid references profiles(id) on delete set null,
  created_at      timestamptz not null default now(),
  updated_at      timestamptz not null default now()
);
create index if not exists notes_station_idx on notes(station_id, updated_at desc);
alter table notes enable row level security;

create or replace function public.can_see_note(st text, shared text[]) returns boolean
language sql stable security definer set search_path = public as $$
  select public.is_active() and not public.is_guest()
     and (public.is_intl() or st = public.my_station() or public.my_station() = any(shared))
$$;
drop policy if exists "notes read" on notes;
drop policy if exists "notes insert" on notes;
drop policy if exists "notes update" on notes;
drop policy if exists "notes delete" on notes;
create policy "notes read"   on notes for select to authenticated using (public.can_see_note(station_id, shared_stations));
create policy "notes insert" on notes for insert to authenticated
  with check (created_by = auth.uid() and public.is_active() and not public.is_guest() and (public.is_intl() or station_id = public.my_station()));
create policy "notes update" on notes for update to authenticated using (public.can_see_note(station_id, shared_stations));
create policy "notes delete" on notes for delete to authenticated using (created_by = auth.uid() or public.is_board());

-- The owner station and the sharing list only change by the owner station (or intl).
create or replace function public.notes_before() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if tg_op = 'UPDATE' then
    new.created_by := old.created_by;
    new.created_at := old.created_at;
    if auth.uid() is not null and not public.is_intl() and old.station_id is distinct from public.my_station() then
      new.station_id := old.station_id;
      new.shared_stations := old.shared_stations;
    end if;
  end if;
  new.shared_stations := array(select distinct s from unnest(new.shared_stations) s where s is not null and s <> new.station_id);
  new.updated_at := now();
  new.updated_by := coalesce(auth.uid(), new.updated_by);
  return new;
end $$;
drop trigger if exists notes_before on notes;
create trigger notes_before before insert or update on notes for each row execute function public.notes_before();

-- Stations a note is newly shared with are told about it.
create or replace function public.notes_notify() returns trigger
language plpgsql security definer set search_path = public as $$
declare who text; fresh text[];
begin
  fresh := array(select s from unnest(new.shared_stations) s
                  where tg_op = 'INSERT' or not (s = any(old.shared_stations)));
  if cardinality(fresh) = 0 then return null; end if;
  select full_name into who from profiles where id = auth.uid();
  insert into notifications (user_id, type, title, body, link, actor_id)
  select p.id, 'note', coalesce(who, 'YouthStation') || ' bir not paylaştı', left(coalesce(nullif(new.title, ''), new.content), 140),
         '/gorevler?tab=notes&note=' || new.id, auth.uid()
    from profiles p
   where p.status = 'active' and p.station_id = any(fresh) and p.id is distinct from auth.uid()
     and public.wants(p.id, 'tasks');
  return null;
end $$;
drop trigger if exists notes_notify on notes;
create trigger notes_notify after insert or update of shared_stations on notes for each row execute function public.notes_notify();

-- ── 4. Notifications : tout activé pour tous, et alerte à chaque nouveau post ──
alter table profiles alter column notif_prefs set default '{"messages": true, "tasks": true, "events": true, "members": true, "posts": true}';

create or replace function public.posts_notify() returns trigger
language plpgsql security definer set search_path = public as $$
declare who text;
begin
  if new.kind not in ('post', 'igem') or new.author_id is null then return null; end if;
  select full_name into who from profiles where id = new.author_id;
  insert into notifications (user_id, type, title, body, link, actor_id)
  select p.id, 'post', coalesce(who, 'YouthStation') || ' yeni bir gönderi paylaştı', left(new.content, 140), '/feed?post=' || new.id, new.author_id
    from profiles p
   where p.status = 'active' and p.id <> new.author_id
     and not (p.id = any(new.mentions))            -- the mentioned get their own "mention" alert
     and public.wants(p.id, 'posts');
  return null;
end $$;
drop trigger if exists posts_notify on posts;
create trigger posts_notify after insert on posts for each row execute function public.posts_notify();


-- ── REALTIME ────────────────────────────────────────────────────────────────
do $$
declare t text;
begin
  foreach t in array array['profiles', 'notifications', 'posts', 'post_likes', 'post_comments', 'poll_votes', 'stories',
                           'events', 'tasks', 'task_comments', 'conversations', 'conversation_members', 'messages', 'message_likes', 'reports', 'notes', 'message_stars']
  loop
    begin execute format('alter publication supabase_realtime add table %I', t);
    exception when duplicate_object then null; end;
  end loop;
end $$;

-- Keep scores consistent with the data every time this script runs.
select public.recompute_points();

-- Internal helpers: PostgREST exposes every public function, so close these to clients.
-- Triggers still reach them: they run as the owner (security definer).
revoke execute on function public.add_points(uuid, int) from public, anon, authenticated;
revoke execute on function public.recompute_points() from public, anon, authenticated;
revoke execute on function public.wants(uuid, text) from public, anon, authenticated;
revoke execute on function public.is_vip_email(text) from public, anon, authenticated;
-- The app runs the 30-day clean-up for signed-in members; visitors have no reason to.
revoke execute on function public.purge_old_posts() from public, anon;
grant execute on function public.purge_old_posts() to authenticated;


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
