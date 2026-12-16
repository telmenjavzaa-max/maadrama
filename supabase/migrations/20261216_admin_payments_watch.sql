-- MaaDrama: төлбөрийн жагсаалтад утас/багц/драм, үзэлтийн бүртгэл (буцаалтын шийдвэрт)

-- 1) Төлбөрт аль драмаас авсан, худалдан авагчийн утас/имэйл
alter table public.payments add column if not exists drama_id bigint references public.dramas(id) on delete set null;
alter table public.payments add column if not exists buyer text;
create index if not exists payments_created_idx on public.payments(created_at desc);

-- 2) Үзэлтийн бүртгэл (анги бүрээр нийт секунд)
create table if not exists public.watch_log(
  user_id uuid not null references auth.users on delete cascade,
  episode_id bigint not null references public.episodes(id) on delete cascade,
  drama_id bigint not null references public.dramas(id) on delete cascade,
  seconds int not null default 0,
  first_at timestamptz not null default now(),
  last_at timestamptz not null default now(),
  primary key (user_id, episode_id));
create index if not exists watch_log_user_idx on public.watch_log(user_id, last_at desc);
alter table public.watch_log enable row level security;
drop policy if exists wl_sel on public.watch_log;
create policy wl_sel on public.watch_log for select using (user_id = auth.uid() or public.is_admin());
grant select on public.watch_log to authenticated;
grant all on public.watch_log to service_role;

-- Сайт 30 сек тутам дуудна (нэг дуудлагад ≤60 сек)
create or replace function public.log_watch(_ep bigint, _sec int default 0) returns void
language plpgsql security definer set search_path = public as $$
declare d bigint; s int := least(greatest(coalesce(_sec, 0), 0), 60);
begin
  if auth.uid() is null then return; end if;
  select drama_id into d from public.episodes where id = _ep;
  if d is null then return; end if;
  insert into public.watch_log(user_id, episode_id, drama_id, seconds) values (auth.uid(), _ep, d, s)
  on conflict (user_id, episode_id) do update set seconds = public.watch_log.seconds + s, last_at = now();
end $$;
revoke execute on function public.log_watch(bigint, int) from public, anon;
grant execute on function public.log_watch(bigint, int) to authenticated;

-- 3) Админ: төлбөрийн жагсаалт (утсаар хайна) + үзэлтийн тойм
drop function if exists public.admin_payments(text, int);
create or replace function public.admin_payments(_q text default '', _lim int default 300)
returns table(id uuid, created_at timestamptz, paid_at timestamptz, status text, amount int,
              plan_title text, drama_title text, buyer text, user_id uuid, vip_until timestamptz,
              dramas_watched int, eps_watched int, minutes int, dramas_after int, eps_after int, minutes_after int)
language plpgsql stable security definer set search_path = public as $$
declare q text := lower(trim(coalesce(_q, ''))); qd text := regexp_replace(coalesce(_q, ''), '\D', '', 'g');
begin
  if not public.is_admin() then raise exception 'forbidden'; end if;
  return query
  select p.id, p.created_at, p.paid_at, p.status, p.amount,
         coalesce(pl.title, p.plan_code)::text, d.title::text,
         coalesce(nullif(right(u.phone, 8), ''), u.email, p.buyer)::text,
         p.user_id, public.vip_until(p.user_id),
         w.dr, w.ep, w.mi, w.dra, w.epa, w.mia
  from public.payments p
  left join public.plans pl on pl.code = p.plan_code
  left join public.dramas d on d.id = p.drama_id
  left join auth.users u on u.id = p.user_id
  left join lateral (
    select count(distinct x.drama_id)::int dr, count(*)::int ep, (coalesce(sum(x.seconds), 0) / 60)::int mi,
           count(distinct x.drama_id) filter (where x.last_at >= coalesce(p.paid_at, p.created_at))::int dra,
           count(*) filter (where x.last_at >= coalesce(p.paid_at, p.created_at))::int epa,
           (coalesce(sum(x.seconds) filter (where x.last_at >= coalesce(p.paid_at, p.created_at)), 0) / 60)::int mia
    from public.watch_log x where x.user_id = p.user_id) w on true
  where q = ''
     or (length(qd) >= 3 and coalesce(u.phone, '') like '%' || qd || '%')
     or lower(coalesce(u.email, '')) like '%' || q || '%'
     or lower(coalesce(p.buyer, '')) like '%' || q || '%'
  order by p.created_at desc
  limit greatest(1, least(coalesce(_lim, 300), 1000));
end $$;
revoke execute on function public.admin_payments(text, int) from public, anon;
grant execute on function public.admin_payments(text, int) to authenticated;

-- 4) Админ: нэг хэрэглэгчийн үзсэн ангиуд
drop function if exists public.admin_user_watch(uuid);
create or replace function public.admin_user_watch(_uid uuid)
returns table(drama_title text, episode_num int, minutes int, first_at timestamptz, last_at timestamptz)
language plpgsql stable security definer set search_path = public as $$
begin
  if not public.is_admin() then raise exception 'forbidden'; end if;
  return query
  select d.title::text, e.num::int, ceil(w.seconds / 60.0)::int, w.first_at, w.last_at
  from public.watch_log w join public.episodes e on e.id = w.episode_id join public.dramas d on d.id = w.drama_id
  where w.user_id = _uid order by w.last_at desc limit 500;
end $$;
revoke execute on function public.admin_user_watch(uuid) from public, anon;
grant execute on function public.admin_user_watch(uuid) to authenticated;
