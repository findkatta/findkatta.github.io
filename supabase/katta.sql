-- Katta: gang links, private needs and anonymous votes
-- Paste this whole file into Supabase → SQL Editor → Run. Safe to run again.
--
-- Security model: the tables are locked (RLS on, no policies), so the website's
-- public key cannot read or write them directly. Everything goes through the
-- functions below, which never return anyone's private needs or individual votes.

create extension if not exists pgcrypto with schema extensions;

-- ---------- tables
create table if not exists public.gangs (
  id          uuid primary key default gen_random_uuid(),
  code        text unique not null,
  admin_hash  text not null,
  name        text not null default 'Our katta',
  plan        text not null default 'combo' check (plan in ('combo','drinks','dinner')),
  status      text not null default 'open' check (status in ('open','voting','decided')),
  options     jsonb not null default '[]'::jsonb,
  winner      smallint,
  created_at  timestamptz not null default now(),
  expires_at  timestamptz not null default now() + interval '30 days'
);

create table if not exists public.members (
  id          uuid primary key default gen_random_uuid(),
  gang_id     uuid not null references public.gangs(id) on delete cascade,
  token_hash  text not null,
  nickname    text not null,
  station     text not null,
  budget      smallint check (budget between 1 and 3),
  drinking    boolean,
  diet        text check (diet in ('none','veggie','vegan','halal')),
  leave_by    text check (leave_by ~ '^[0-2][0-9]:[0-5][0-9]$'),
  step_free   boolean not null default false,
  created_at  timestamptz not null default now(),
  unique (gang_id, token_hash)
);

create table if not exists public.votes (
  gang_id     uuid not null references public.gangs(id) on delete cascade,
  voter_hash  text not null,
  choice      smallint not null check (choice between 0 and 2),
  created_at  timestamptz not null default now(),
  primary key (gang_id, voter_hash)
);

create index if not exists members_gang_idx on public.members(gang_id);

alter table public.gangs   enable row level security;
alter table public.members enable row level security;
alter table public.votes   enable row level security;
revoke all on public.gangs, public.members, public.votes from anon, authenticated;

-- ---------- helpers
create or replace function public.katta_hash(t text) returns text
language sql immutable set search_path = public, extensions as $$
  select encode(extensions.digest(coalesce(t,''), 'sha256'), 'hex')
$$;

create or replace function public.katta_gang(p_code text) returns public.gangs
language sql stable security definer set search_path = public, extensions as $$
  select * from public.gangs where code = upper(p_code) and expires_at > now()
$$;

-- ---------- create a gang (returns the code and the organiser's secret)
create or replace function public.create_gang(p_name text default null, p_plan text default 'combo')
returns json language plpgsql volatile security definer set search_path = public, extensions as $$
declare
  alphabet constant text := 'ABCDEFGHJKMNPQRSTUVWXYZ23456789';
  v_code text; v_admin text; i int; b bytea;
begin
  delete from public.gangs where expires_at < now();               -- tidy up old gangs
  if p_plan not in ('combo','drinks','dinner') then p_plan := 'combo'; end if;
  loop
    b := extensions.gen_random_bytes(8); v_code := '';
    for i in 0..7 loop v_code := v_code || substr(alphabet, 1 + get_byte(b, i) % length(alphabet), 1); end loop;
    exit when not exists (select 1 from public.gangs where code = v_code);
  end loop;
  v_admin := encode(extensions.gen_random_bytes(24), 'hex');
  insert into public.gangs(code, admin_hash, name, plan)
  values (v_code, public.katta_hash(v_admin), left(coalesce(nullif(trim(p_name),''),'Our katta'), 60), p_plan);
  return json_build_object('code', v_code, 'admin', v_admin);
end $$;

-- ---------- join or update your entry (token is a secret kept on your phone)
create or replace function public.join_gang(
  p_code text, p_token text, p_nickname text, p_station text,
  p_budget smallint default null, p_drinking boolean default null, p_diet text default 'none',
  p_leave_by text default null, p_step_free boolean default false)
returns json language plpgsql volatile security definer set search_path = public, extensions as $$
declare g public.gangs; v_hash text;
begin
  g := public.katta_gang(p_code);
  if g.id is null then raise exception 'Gang not found'; end if;
  if length(coalesce(p_token,'')) < 16 then raise exception 'Bad token'; end if;
  if length(trim(coalesce(p_nickname,''))) = 0 or length(trim(coalesce(p_station,''))) = 0 then raise exception 'Name and station needed'; end if;
  v_hash := public.katta_hash(p_token);
  if not exists (select 1 from public.members where gang_id = g.id and token_hash = v_hash)
     and (select count(*) from public.members where gang_id = g.id) >= 12 then
    raise exception 'This katta is full (12 max)';
  end if;
  insert into public.members(gang_id, token_hash, nickname, station, budget, drinking, diet, leave_by, step_free)
  values (g.id, v_hash, left(trim(p_nickname), 24), left(trim(p_station), 80), p_budget, p_drinking,
          coalesce(nullif(p_diet,''),'none'), nullif(p_leave_by,''), coalesce(p_step_free,false))
  on conflict (gang_id, token_hash) do update set
    nickname = excluded.nickname, station = excluded.station, budget = excluded.budget,
    drinking = excluded.drinking, diet = excluded.diet, leave_by = excluded.leave_by, step_free = excluded.step_free;
  return public.get_gang(p_code, p_token, null);
end $$;

create or replace function public.leave_gang(p_code text, p_token text)
returns void language plpgsql volatile security definer set search_path = public, extensions as $$
declare g public.gangs;
begin
  g := public.katta_gang(p_code);
  if g.id is null then return; end if;
  delete from public.votes   where gang_id = g.id and voter_hash = public.katta_hash(p_token);
  delete from public.members where gang_id = g.id and token_hash = public.katta_hash(p_token);
end $$;

-- ---------- read the gang: names and stations, combined needs, vote totals.
-- Never returns anyone else's budget, drinking, diet, leave-by or vote.
-- Combined needs only appear once 3+ people have answered, so nobody can be singled out.
create or replace function public.get_gang(p_code text, p_token text default null, p_admin text default null)
returns json language plpgsql stable security definer set search_path = public, extensions as $$
declare g public.gangs; v_hash text := public.katta_hash(p_token); r json;
begin
  g := public.katta_gang(p_code);
  if g.id is null then raise exception 'Gang not found'; end if;
  select json_build_object(
    'code', g.code, 'name', g.name, 'plan', g.plan, 'status', g.status,
    'options', g.options, 'winner', g.winner, 'expires_at', g.expires_at,
    'is_admin', (p_admin is not null and public.katta_hash(p_admin) = g.admin_hash),
    'members', coalesce((select json_agg(json_build_object('nickname', m.nickname, 'station', m.station,
                         'me', m.token_hash = v_hash) order by m.created_at)
                         from public.members m where m.gang_id = g.id), '[]'::json),
    'me', (select json_build_object('nickname', m.nickname, 'station', m.station, 'budget', m.budget,
                  'drinking', m.drinking, 'diet', m.diet, 'leave_by', m.leave_by, 'step_free', m.step_free)
           from public.members m where m.gang_id = g.id and m.token_hash = v_hash),
    'needs', (select case when count(*) filter (where m.budget is not null or m.drinking is not null or m.diet <> 'none' or m.leave_by is not null or m.step_free) < 3
                then json_build_object('hidden', true, 'answered', count(*) filter (where m.budget is not null or m.drinking is not null or m.diet <> 'none' or m.leave_by is not null or m.step_free))
                else json_build_object(
                'budget',      min(m.budget),
                'not_drinking', coalesce(bool_or(m.drinking = false), false),
                'vegan',       coalesce(bool_or(m.diet = 'vegan'), false),
                'veggie',      coalesce(bool_or(m.diet in ('veggie','vegan')), false),
                'halal',       coalesce(bool_or(m.diet = 'halal'), false),
                'leave_by',    min(case when m.leave_by < '06:00' then '9' || m.leave_by else m.leave_by end),
                'step_free',   coalesce(bool_or(m.step_free), false),
                'answered',    count(*) filter (where m.budget is not null or m.drinking is not null or m.diet <> 'none' or m.leave_by is not null or m.step_free))
                end
              from public.members m where m.gang_id = g.id),
    'tally', (select coalesce(json_agg(c order by i), '[]'::json) from (
                select i, (select count(*) from public.votes v where v.gang_id = g.id and v.choice = i) c
                from generate_series(0, greatest(json_array_length(g.options::json) - 1, -1)) i) t),
    'voted', (select count(*) from public.votes v where v.gang_id = g.id),
    'my_vote', (select v.choice from public.votes v where v.gang_id = g.id and v.voter_hash = v_hash)
  ) into r;
  return r;
end $$;

-- ---------- organiser: put up to 3 plans to the vote
create or replace function public.set_options(p_code text, p_admin text, p_options jsonb)
returns json language plpgsql volatile security definer set search_path = public, extensions as $$
declare g public.gangs;
begin
  g := public.katta_gang(p_code);
  if g.id is null or public.katta_hash(p_admin) <> g.admin_hash then raise exception 'Only the organiser can do that'; end if;
  if jsonb_typeof(p_options) <> 'array' or jsonb_array_length(p_options) not between 1 and 3 then raise exception 'Pick 1 to 3 plans'; end if;
  if length(p_options::text) > 8000 then raise exception 'Too much data'; end if;
  delete from public.votes where gang_id = g.id;
  update public.gangs set options = p_options, status = 'voting', winner = null where id = g.id;
  return public.get_gang(p_code, null, p_admin);
end $$;

-- ---------- vote (members only, one vote each, can change it)
create or replace function public.cast_vote(p_code text, p_token text, p_choice smallint)
returns json language plpgsql volatile security definer set search_path = public, extensions as $$
declare g public.gangs; v_hash text := public.katta_hash(p_token);
begin
  g := public.katta_gang(p_code);
  if g.id is null or g.status <> 'voting' then raise exception 'Voting is not open'; end if;
  if not exists (select 1 from public.members where gang_id = g.id and token_hash = v_hash) then raise exception 'Join the katta to vote'; end if;
  if p_choice < 0 or p_choice >= jsonb_array_length(g.options) then raise exception 'No such option'; end if;
  insert into public.votes(gang_id, voter_hash, choice) values (g.id, v_hash, p_choice)
  on conflict (gang_id, voter_hash) do update set choice = excluded.choice, created_at = now();
  return public.get_gang(p_code, p_token, null);
end $$;

-- ---------- organiser: close the vote (ties go to the earlier option)
create or replace function public.close_vote(p_code text, p_admin text)
returns json language plpgsql volatile security definer set search_path = public, extensions as $$
declare g public.gangs; w smallint;
begin
  g := public.katta_gang(p_code);
  if g.id is null or public.katta_hash(p_admin) <> g.admin_hash then raise exception 'Only the organiser can do that'; end if;
  select i into w from (select i, (select count(*) from public.votes v where v.gang_id = g.id and v.choice = i) c
                        from generate_series(0, jsonb_array_length(g.options) - 1) i) t
  order by c desc, i asc limit 1;
  update public.gangs set status = 'decided', winner = w where id = g.id;
  return public.get_gang(p_code, null, p_admin);
end $$;

-- organiser can reopen to change the plans
create or replace function public.reopen_gang(p_code text, p_admin text)
returns json language plpgsql volatile security definer set search_path = public, extensions as $$
declare g public.gangs;
begin
  g := public.katta_gang(p_code);
  if g.id is null or public.katta_hash(p_admin) <> g.admin_hash then raise exception 'Only the organiser can do that'; end if;
  delete from public.votes where gang_id = g.id;
  update public.gangs set status = 'open', options = '[]'::jsonb, winner = null where id = g.id;
  return public.get_gang(p_code, null, p_admin);
end $$;

-- ---------- who may call what
revoke all on function public.katta_hash(text), public.katta_gang(text) from public, anon, authenticated;
revoke all on function public.create_gang(text,text), public.join_gang(text,text,text,text,smallint,boolean,text,text,boolean),
  public.leave_gang(text,text), public.get_gang(text,text,text), public.set_options(text,text,jsonb),
  public.cast_vote(text,text,smallint), public.close_vote(text,text), public.reopen_gang(text,text) from public;
grant execute on function public.create_gang(text,text), public.join_gang(text,text,text,text,smallint,boolean,text,text,boolean),
  public.leave_gang(text,text), public.get_gang(text,text,text), public.set_options(text,text,jsonb),
  public.cast_vote(text,text,smallint), public.close_vote(text,text), public.reopen_gang(text,text) to anon, authenticated;
