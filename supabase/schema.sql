-- 裏切りの多数決 ONLINE : Supabase の SQL Editor に全文を貼って Run（何度実行してもOK）
create table if not exists public.rooms (
  code text primary key,
  host_id uuid,
  phase text not null default 'lobby',
  round int not null default 0,
  deadline timestamptz,
  last_result jsonb,
  created_at timestamptz not null default now()
);
alter table public.rooms add column if not exists total_rounds int not null default 10;
create table if not exists public.players (
  id uuid primary key default gen_random_uuid(),
  token uuid not null unique default gen_random_uuid(),
  room_code text not null references public.rooms(code) on delete cascade,
  name text not null,
  coins int not null default 300,
  declared text,
  vote text,
  bonus int,
  final int,
  rank int,
  last_seen timestamptz not null default now(),
  joined_at timestamptz not null default clock_timestamp(),
  unique (room_code, name)
);
alter table public.players alter column coins set default 300;
create table if not exists public.messages (
  id bigint generated always as identity primary key,
  room_code text not null references public.rooms(code) on delete cascade,
  name text not null,
  body text not null,
  created_at timestamptz not null default now()
);

-- テーブルは直接さわらせない（投票を秘密にするため）。操作は下の関数だけ。
alter table public.rooms enable row level security;
alter table public.players enable row level security;
alter table public.messages enable row level security;
revoke all on public.rooms, public.players, public.messages from anon, authenticated;

-- 部屋をロックして、その人を返す（内部用）
create or replace function public._me(p_code text, p_token uuid) returns public.players
language plpgsql security definer set search_path = public as $$
declare p players;
begin
  perform 1 from rooms where code = p_code for update;
  select * into p from players where room_code = p_code and token = p_token;
  if p.id is null then raise exception '部屋が見つからないか、参加していません'; end if;
  update players set last_seen = now() where id = p.id;
  return p;
end $$;

-- 時間切れ・全員投票でフェーズを進める（内部用）
create or replace function public._advance(p_code text) returns void
language plpgsql security definer set search_path = public as $$
declare r rooms; a int; b int; t int; res jsonb;
begin
  select * into r from rooms where code = p_code;
  if r.phase = 'talk' and now() >= r.deadline then
    update rooms set phase = 'vote', deadline = now() + interval '32 seconds' where code = p_code;
  elsif r.phase = 'vote' and (now() >= r.deadline or not exists (
      select 1 from players where room_code = p_code and vote is null
        and last_seen > now() - interval '15 seconds')) then
    select count(*) filter (where vote = 'A'), count(*) filter (where vote = 'B'),
           count(*) filter (where vote <> declared)
      into a, b, t from players where room_code = p_code;
    with d as (
      select id, name, declared, vote, coins,
        case when vote is null then -10 else
          -- A=協力 B=裏切り: 全員協力 +30 / 裏切りが半数以下なら裏切り +50・協力 -10 / 半数超は全員 -20
          (case when b = 0 then 30
                when b * 2 <= a + b then (case when vote = 'B' then 50 else -10 end)
                else -20 end)
          + (case when declared is null then 0
                  when vote = declared then 10
                  when t * 2 <= a + b then 15
                  else -20 end)
        end * (case when r.total_rounds > 1 and r.round >= r.total_rounds then 2 else 1 end) as delta  -- 最終ラウンドは2倍
      from players where room_code = p_code
    ), u as (
      update players pl set coins = greatest(0, least(5000, d.coins + d.delta))
      from d where pl.id = d.id
    )
    select jsonb_build_object('a', a, 'b', b, 'betrayers', t, 'rows', jsonb_agg(
      jsonb_build_object('name', name, 'declared', declared, 'vote', vote, 'delta', delta, 'before', coins) order by random()),
      'duration', ceil(10 + 2 * count(*))::int)
      into res from d;
    update rooms set phase = 'result', deadline = now() + make_interval(secs => (res->>'duration')::int), last_result = res where code = p_code;
  elsif r.phase = 'result' and now() >= r.deadline then
    if r.round < r.total_rounds then
      update players set declared = null, vote = null where room_code = p_code;
      update rooms set phase = 'talk', round = round + 1, deadline = now() + interval '62 seconds' where code = p_code;
    else
      with x as (select id, rank() over (order by coins desc) as rk from players where room_code = p_code)
      update players pl set rank = x.rk,
        bonus = case x.rk when 1 then 300 when 2 then 200 when 3 then 100 else 0 end,
        final = least(5000, pl.coins + case x.rk when 1 then 300 when 2 then 200 when 3 then 100 else 0 end)
      from x where pl.id = x.id;
      update rooms set phase = 'finished', deadline = null where code = p_code;
    end if;
  end if;
end $$;

create or replace function public.join_room(p_code text, p_name text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare r rooms; p players; n text := btrim(p_name);
begin
  if n is null or char_length(n) not between 1 and 12 then raise exception '名前は1〜12文字で入力してください'; end if;
  select * into r from rooms where code = upper(btrim(p_code)) for update;
  if r.code is null then raise exception '部屋が見つかりません'; end if;
  if r.phase <> 'lobby' then raise exception 'ゲームが始まっているため参加できません'; end if;
  if (select count(*) from players where room_code = r.code) >= 20 then raise exception '満員です（最大20人）'; end if;
  if exists (select 1 from players where room_code = r.code and name = n) then raise exception 'その名前は使われています'; end if;
  insert into players (room_code, name) values (r.code, n) returning * into p;
  update rooms set host_id = p.id where code = r.code and host_id is null;
  return jsonb_build_object('code', r.code, 'token', p.token);
end $$;

create or replace function public.create_room(p_name text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare c text; chars text := 'ABCDEFGHJKMNPQRSTUVWXYZ23456789';
begin
  delete from rooms where created_at < now() - interval '1 day';
  loop
    select string_agg(substr(chars, 1 + floor(random() * length(chars))::int, 1), '') into c from generate_series(1, 5);
    begin
      insert into rooms (code) values (c);
      exit;
    exception when unique_violation then null;
    end;
  end loop;
  return join_room(c, p_name);
end $$;

drop function if exists public.start_game(text, uuid);
create or replace function public.start_game(p_code text, p_token uuid, p_rounds int) returns void
language plpgsql security definer set search_path = public as $$
declare p players := _me(p_code, p_token);
begin
  if not exists (select 1 from rooms where code = p_code and host_id = p.id and phase = 'lobby') then raise exception 'ホストだけが開始できます'; end if;
  if (select count(*) from players where room_code = p_code) < 2 then raise exception '2人以上必要です'; end if;
  if p_rounds is null or p_rounds not between 1 and 10 then raise exception 'ラウンド数は1〜10です'; end if;
  update rooms set phase = 'talk', round = 1, total_rounds = p_rounds, deadline = now() + interval '62 seconds' where code = p_code;
end $$;

create or replace function public.skip_talk(p_code text, p_token uuid) returns void
language plpgsql security definer set search_path = public as $$
declare p players := _me(p_code, p_token);
begin
  update rooms set deadline = now() where code = p_code and host_id = p.id and phase = 'talk';
  perform _advance(p_code);
end $$;

create or replace function public.choose(p_code text, p_token uuid, p_choice text) returns void
language plpgsql security definer set search_path = public as $$
declare p players := _me(p_code, p_token); ph text;
begin
  if p_choice is null or p_choice not in ('A', 'B') then raise exception 'AかBを選んでください'; end if;
  perform _advance(p_code);
  select phase into ph from rooms where code = p_code;
  if ph = 'talk' then update players set declared = p_choice where id = p.id;
  elsif ph = 'vote' then update players set vote = p_choice where id = p.id; perform _advance(p_code);
  end if;
end $$;

create or replace function public.send_message(p_code text, p_token uuid, p_body text) returns void
language plpgsql security definer set search_path = public as $$
declare p players := _me(p_code, p_token); m text := btrim(p_body);
begin
  if m is null or char_length(m) not between 1 and 100 then raise exception 'メッセージは1〜100文字です'; end if;
  if (select phase from rooms where code = p_code) = 'vote' then raise exception '投票中は発言できません'; end if;
  insert into messages (room_code, name, body) values (p_code, p.name, m);
end $$;

create or replace function public.play_again(p_code text, p_token uuid) returns void
language plpgsql security definer set search_path = public as $$
declare p players := _me(p_code, p_token);
begin
  if not exists (select 1 from rooms where code = p_code and host_id = p.id and phase = 'finished') then return; end if;
  update players set coins = 300, declared = null, vote = null, bonus = null, final = null, rank = null where room_code = p_code;
  update rooms set phase = 'lobby', round = 0, last_result = null where code = p_code;
end $$;

create or replace function public.leave_room(p_code text, p_token uuid) returns void
language plpgsql security definer set search_path = public as $$
declare p players := _me(p_code, p_token);
begin
  delete from players where id = p.id and exists (select 1 from rooms where code = p_code and phase = 'lobby');
end $$;

create or replace function public.get_state(p_code text, p_token uuid) returns jsonb
language plpgsql security definer set search_path = public as $$
declare p players := _me(p_code, p_token); r rooms;
begin
  -- ホストが30秒以上いなければ交代
  update rooms set host_id = p.id where code = p_code and not exists (
    select 1 from players where id = rooms.host_id and last_seen > now() - interval '30 seconds');
  perform _advance(p_code);
  select * into r from rooms where code = p_code;
  select * into p from players where id = p.id;
  return jsonb_build_object(
    'phase', r.phase, 'round', r.round, 'total', r.total_rounds,
    'seconds_left', greatest(0, extract(epoch from r.deadline - now())),
    'me', jsonb_build_object('name', p.name, 'declared', p.declared, 'vote', p.vote, 'is_host', r.host_id = p.id),
    'players', (select jsonb_agg(jsonb_build_object(
        'name', name, 'coins', coins, 'declared', declared, 'voted', vote is not null,
        'online', last_seen > now() - interval '15 seconds', 'is_host', id = r.host_id,
        'bonus', bonus, 'final', final, 'rank', rank) order by rank, joined_at)
      from players where room_code = p_code),
    'result', case when r.phase in ('result', 'finished') then r.last_result end,
    'messages', coalesce((select jsonb_agg(jsonb_build_object('name', name, 'body', body) order by id)
      from (select * from messages where room_code = p_code order by id desc limit 30) m), '[]'::jsonb));
end $$;

revoke execute on function public._me(text, uuid), public._advance(text) from public, anon, authenticated;
grant execute on function
  public.create_room(text), public.join_room(text, text), public.start_game(text, uuid, int),
  public.skip_talk(text, uuid), public.choose(text, uuid, text), public.send_message(text, uuid, text),
  public.play_again(text, uuid), public.leave_room(text, uuid), public.get_state(text, uuid)
to anon, authenticated;

notify pgrst, 'reload schema';
