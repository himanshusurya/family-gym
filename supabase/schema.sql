-- Family Gym: the only table. Plans are NOT stored here (they live in plans/*.json in the repo).
create table if not exists public.set_log (
  cid        uuid primary key,
  profile    text not null check (profile ~ '^[a-z0-9-]{1,32}$'),
  day        date not null,
  session    text not null check (length(session) <= 16),
  ex         text not null check (length(ex) <= 64),
  set_no     smallint not null check (set_no between 1 and 30),
  kg         numeric(6,2) check (kg is null or (kg >= 0 and kg <= 500)),
  reps       smallint not null check (reps between 0 and 999),
  deleted    boolean not null default false,
  logged_at  timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  srv_at     timestamptz not null default clock_timestamp()  -- server write time, used for incremental pulls
);
create index if not exists set_log_profile_day on public.set_log (profile, day desc);
create index if not exists set_log_srv_at on public.set_log (srv_at);

create or replace function public.set_log_touch() returns trigger language plpgsql as $$
begin new.srv_at := clock_timestamp(); return new; end $$;
drop trigger if exists set_log_touch on public.set_log;
create trigger set_log_touch before insert or update on public.set_log for each row execute function public.set_log_touch();

alter table public.set_log enable row level security;
revoke all on public.set_log from anon;
grant select, insert, update on public.set_log to authenticated;

-- keep-alive target for the GitHub Action (free projects pause after 7 days idle)
create or replace function public.ping() returns int language sql stable as $$ select 1 $$;
grant execute on function public.ping() to anon;

-- Profile photos (v0.3.0): one small square JPEG data URL per profile. Empty img = removed.
create table if not exists public.avatar (
  profile    text primary key check (profile ~ '^[a-z0-9-]{1,32}$'),
  img        text not null default '' check (length(img) < 150000),
  updated_at timestamptz not null default now(),
  srv_at     timestamptz not null default clock_timestamp()
);
-- Only image data URLs may be stored; the app renders this value into an <img src>.
alter table public.avatar drop constraint if exists avatar_img_is_image;
alter table public.avatar add constraint avatar_img_is_image
  check (img = '' or img ~ '^data:image/(jpeg|png|webp);base64,[A-Za-z0-9+/=]+$');
drop trigger if exists avatar_touch on public.avatar;
create trigger avatar_touch before insert or update on public.avatar for each row execute function public.set_log_touch();
alter table public.avatar enable row level security;
revoke all on public.avatar from anon;
grant select, insert, update on public.avatar to authenticated;
-- Per-person sign-in (v0.5.0): each account carries app_metadata.profile (only the service role can set it).
-- Everyone in the family can read everything (leaderboard), but you can only write your own sets and photo.
create or replace function public.my_profile() returns text language sql stable set search_path = '' as
$$ select coalesce(auth.jwt() -> 'app_metadata' ->> 'profile', '') $$;
revoke all on function public.my_profile() from public, anon;
grant execute on function public.my_profile() to authenticated;
do $$ declare t text; begin
  foreach t in array array['set_log', 'avatar'] loop
    execute format('drop policy if exists family_all on public.%I', t);
    execute format('drop policy if exists family_read on public.%I', t);
    execute format('drop policy if exists own_insert on public.%I', t);
    execute format('drop policy if exists own_update on public.%I', t);
    -- Only gym accounts (with a profile) can read; other accounts in this project (Home Security) see nothing.
    execute format('create policy family_read on public.%I for select to authenticated using (public.my_profile() <> %L)', t, '');
    execute format('create policy own_insert on public.%I for insert to authenticated with check (profile = public.my_profile())', t);
    execute format('create policy own_update on public.%I for update to authenticated using (profile = public.my_profile()) with check (profile = public.my_profile())', t);
  end loop;
end $$;