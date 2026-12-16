-- MaaDrama schema v1
create table if not exists public.admins(user_id uuid primary key references auth.users on delete cascade, email text, created_at timestamptz default now());
create table if not exists public.admin_invites(email text primary key);

create or replace function public.is_admin() returns boolean language sql stable security definer set search_path=public as
$$ select exists(select 1 from public.admins where user_id = auth.uid()) $$;

create table if not exists public.dramas(
  id bigint generated always as identity primary key,
  title text not null,
  synopsis text,
  poster_url text,
  genres text[] not null default '{}',
  badge text,
  featured boolean not null default false,
  dubbed boolean not null default false,
  published boolean not null default false,
  views int not null default 0,
  sort int not null default 0,
  created_at timestamptz not null default now());

create table if not exists public.episodes(
  id bigint generated always as identity primary key,
  drama_id bigint not null references public.dramas on delete cascade,
  num int not null,
  is_free boolean not null default false,
  created_at timestamptz not null default now(),
  unique(drama_id, num));

create table if not exists public.episode_videos(
  episode_id bigint primary key references public.episodes on delete cascade,
  video_url text not null);

create table if not exists public.plans(
  id bigint generated always as identity primary key,
  code text unique not null, title text not null, amount int not null, days int not null,
  sort int not null default 0, active boolean not null default true);
insert into public.plans(code,title,amount,days,sort) values ('week','7 хоног',8900,7,1),('month','1 сар',15900,30,2) on conflict (code) do nothing;

create table if not exists public.entitlements(
  id bigint generated always as identity primary key,
  user_id uuid not null references auth.users on delete cascade,
  expires_at timestamptz not null,
  source text,
  created_at timestamptz not null default now());

create table if not exists public.payments(
  id uuid primary key default gen_random_uuid(),
  user_id uuid references auth.users on delete set null,
  plan_code text, amount int, status text not null default 'pending',
  ref text, created_at timestamptz not null default now(), paid_at timestamptz);

create or replace function public.vip_until(_uid uuid default auth.uid()) returns timestamptz language sql stable security definer set search_path=public as
$$ select max(expires_at) from public.entitlements where user_id = _uid $$;

create or replace function public.has_vip() returns boolean language sql stable security definer set search_path=public as
$$ select coalesce(public.vip_until(auth.uid()) > now(), false) $$;

alter table public.admins enable row level security;
alter table public.admin_invites enable row level security;
alter table public.dramas enable row level security;
alter table public.episodes enable row level security;
alter table public.episode_videos enable row level security;
alter table public.plans enable row level security;
alter table public.entitlements enable row level security;
alter table public.payments enable row level security;

drop policy if exists a_sel on public.admins; create policy a_sel on public.admins for select using (user_id = auth.uid() or public.is_admin());
drop policy if exists ai_all on public.admin_invites; create policy ai_all on public.admin_invites for all using (public.is_admin()) with check (public.is_admin());
drop policy if exists d_sel on public.dramas; create policy d_sel on public.dramas for select using (published or public.is_admin());
drop policy if exists d_adm on public.dramas; create policy d_adm on public.dramas for all using (public.is_admin()) with check (public.is_admin());
drop policy if exists e_sel on public.episodes; create policy e_sel on public.episodes for select using (public.is_admin() or exists(select 1 from public.dramas d where d.id = drama_id and d.published));
drop policy if exists e_adm on public.episodes; create policy e_adm on public.episodes for all using (public.is_admin()) with check (public.is_admin());
drop policy if exists v_sel on public.episode_videos; create policy v_sel on public.episode_videos for select using (public.is_admin() or exists(select 1 from public.episodes e join public.dramas d on d.id = e.drama_id where e.id = episode_id and d.published and (e.is_free or public.has_vip())));
drop policy if exists v_adm on public.episode_videos; create policy v_adm on public.episode_videos for all using (public.is_admin()) with check (public.is_admin());
drop policy if exists p_sel on public.plans; create policy p_sel on public.plans for select using (active or public.is_admin());
drop policy if exists p_adm on public.plans; create policy p_adm on public.plans for all using (public.is_admin()) with check (public.is_admin());
drop policy if exists en_sel on public.entitlements; create policy en_sel on public.entitlements for select using (user_id = auth.uid() or public.is_admin());
drop policy if exists en_adm on public.entitlements; create policy en_adm on public.entitlements for all using (public.is_admin()) with check (public.is_admin());
drop policy if exists pay_sel on public.payments; create policy pay_sel on public.payments for select using (user_id = auth.uid() or public.is_admin());
drop policy if exists pay_adm on public.payments; create policy pay_adm on public.payments for all using (public.is_admin()) with check (public.is_admin());

-- admin invite -> admin on sign-in
create or replace function public.claim_admin_invite() returns trigger language plpgsql security definer set search_path=public as $$
begin
  if new.email is not null and exists(select 1 from public.admin_invites where email = lower(new.email)) then
    insert into public.admins(user_id, email) values (new.id, lower(new.email)) on conflict do nothing;
  end if;
  return new;
end $$;
drop trigger if exists claim_admin_on_auth on auth.users;
create trigger claim_admin_on_auth after insert or update of email on auth.users for each row execute function public.claim_admin_invite();

-- admin: grant VIP days by email
create or replace function public.admin_grant_vip(_email text, _days int) returns timestamptz language plpgsql security definer set search_path=public as $$
declare u uuid; base timestamptz; newexp timestamptz;
begin
  if not public.is_admin() then raise exception 'not admin'; end if;
  select id into u from auth.users where lower(email) = lower(trim(_email)) limit 1;
  if u is null then raise exception 'Энэ имэйлтэй хэрэглэгч олдсонгүй'; end if;
  base := greatest(now(), coalesce(public.vip_until(u), now()));
  newexp := base + make_interval(days => _days);
  insert into public.entitlements(user_id, expires_at, source) values (u, newexp, 'admin');
  return newexp;
end $$;

-- admin: list users
create or replace function public.admin_users(_q text default '') returns table(id uuid, email text, created_at timestamptz, last_sign_in_at timestamptz, vip_until timestamptz) language plpgsql stable security definer set search_path=public as $$
begin
  if not public.is_admin() then raise exception 'not admin'; end if;
  return query select u.id, u.email::text, u.created_at, u.last_sign_in_at, public.vip_until(u.id)
    from auth.users u where _q = '' or u.email ilike '%'||_q||'%' order by u.created_at desc limit 200;
end $$;

revoke execute on function public.admin_grant_vip(text,int) from anon;
revoke execute on function public.admin_users(text) from anon;

-- posters bucket
insert into storage.buckets(id, name, public) values ('posters','posters',true) on conflict (id) do nothing;
drop policy if exists posters_read on storage.objects; create policy posters_read on storage.objects for select using (bucket_id = 'posters');
drop policy if exists posters_ins on storage.objects; create policy posters_ins on storage.objects for insert with check (bucket_id = 'posters' and public.is_admin());
drop policy if exists posters_upd on storage.objects; create policy posters_upd on storage.objects for update using (bucket_id = 'posters' and public.is_admin());
drop policy if exists posters_del on storage.objects; create policy posters_del on storage.objects for delete using (bucket_id = 'posters' and public.is_admin());

-- first admin
insert into public.admin_invites(email) values ('telmenjavzaa@gmail.com') on conflict do nothing;
insert into public.admins(user_id, email) select id, lower(email) from auth.users where lower(email) in (select email from public.admin_invites) on conflict do nothing;

select (select count(*) from public.plans) plans, (select count(*) from public.admin_invites) invites, (select count(*) from public.admins) admins;
