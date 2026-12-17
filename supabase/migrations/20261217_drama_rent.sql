-- MaaDrama: драм бүрийг дангаар нь түрээслэх (үнэ + хоног), багцын эрх хэвээр

-- 1) Драмын үнэ, түрээсийн хоног, он, хугацаа
alter table public.dramas add column if not exists price int check (price is null or price >= 0);
alter table public.dramas add column if not exists rent_days int not null default 3 check (rent_days between 1 and 365);
alter table public.dramas add column if not exists year int;
alter table public.dramas add column if not exists duration text;

-- 2) Эрх: drama_id null = бүх драм (багц), утгатай = зөвхөн тэр драм
alter table public.entitlements add column if not exists drama_id bigint references public.dramas(id) on delete cascade;
create index if not exists entitlements_user_drama_idx on public.entitlements(user_id, drama_id, expires_at desc);

-- Багцын эрх (бүх драм) — зөвхөн drama_id null
create or replace function public.vip_until(_uid uuid default auth.uid()) returns timestamptz
language sql stable security definer set search_path = public as
$$ select max(expires_at) from public.entitlements where user_id = _uid and drama_id is null $$;

-- Тухайн драмын эрх дуусах хугацаа (багц эсвэл драм түрээс)
create or replace function public.drama_until(_drama bigint, _uid uuid default auth.uid()) returns timestamptz
language sql stable security definer set search_path = public as
$$ select max(expires_at) from public.entitlements where user_id = _uid and (drama_id is null or drama_id = _drama) $$;

create or replace function public.has_drama(_drama bigint) returns boolean
language sql stable security definer set search_path = public as
$$ select coalesce(public.drama_until(_drama, auth.uid()) > now(), false) $$;

-- Миний түрээсэлсэн драмууд (сайтад түгжээ тайлахад)
create or replace function public.my_rentals() returns table(drama_id bigint, expires_at timestamptz)
language sql stable security definer set search_path = public as
$$ select e.drama_id, max(e.expires_at) from public.entitlements e
   where e.user_id = auth.uid() and e.drama_id is not null and e.expires_at > now() group by e.drama_id $$;
grant execute on function public.drama_until(bigint, uuid) to authenticated;
grant execute on function public.has_drama(bigint) to anon, authenticated;
grant execute on function public.my_rentals() to authenticated;

-- 3) Видео харах эрх: үнэгүй анги, админ, эсвэл тухайн драмын эрх
drop policy if exists v_sel on public.episode_videos;
create policy v_sel on public.episode_videos for select using (
  public.is_admin() or exists(
    select 1 from public.episodes e join public.dramas d on d.id = e.drama_id
    where e.id = episode_id and d.published and (e.is_free or public.has_drama(e.drama_id))));

-- 4) Төлбөр баталгаажих: "drama" бол тухайн драмыг rent_days хоногоор, бусад нь багцын хоногоор
create or replace function public.grant_payment(p_payment uuid) returns boolean
language plpgsql security definer set search_path = public as $$
declare p record; d int; base timestamptz; dr bigint := null;
begin
  update public.payments set status = 'paid', paid_at = now() where id = p_payment and status <> 'paid' returning * into p;
  if not found then return false; end if;
  if p.plan_code = 'drama' and p.drama_id is not null then
    select rent_days into d from public.dramas where id = p.drama_id;
    dr := p.drama_id;
    base := greatest(now(), coalesce((select max(expires_at) from public.entitlements where user_id = p.user_id and drama_id = dr), now()));
  else
    select days into d from public.plans where code = p.plan_code;
    base := greatest(now(), coalesce(public.vip_until(p.user_id), now()));
  end if;
  insert into public.entitlements(user_id, expires_at, source, drama_id)
  values (p.user_id, base + make_interval(days => coalesce(d, 0)), 'payment:' || p.id, dr);
  return true;
end $$;
revoke execute on function public.grant_payment(uuid) from public, anon, authenticated;
grant execute on function public.grant_payment(uuid) to service_role;

-- 5) Админы төлбөрийн жагсаалтад "Драм түрээс" гэж харагдуулах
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
         (case when p.plan_code = 'drama' then 'Драм түрээс' else coalesce(pl.title, p.plan_code) end)::text, d.title::text,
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
