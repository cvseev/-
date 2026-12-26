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
alter table public.rooms add column if not exists powers boolean not null default true;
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
-- 約束（1人1ゲーム1回。成立したら全員に公開）
create table if not exists public.promises (
  id bigint generated always as identity primary key,
  room_code text not null references public.rooms(code) on delete cascade,
  round int not null,
  from_id uuid not null references public.players(id) on delete cascade,
  to_id uuid not null references public.players(id) on delete cascade,
  choice text not null,
  accepted boolean not null default false
);
-- 告発(accuse)と便乗(ride)（それぞれ1人1ゲーム1回。開票まで秘密）
create table if not exists public.items (
  room_code text not null references public.rooms(code) on delete cascade,
  round int not null,
  player_id uuid not null references public.players(id) on delete cascade,
  target_id uuid not null references public.players(id) on delete cascade,
  kind text not null,
  primary key (player_id, kind)
);
-- ゲームマスター（部屋を作った人）はプレイヤーに数えない
alter table public.players add column if not exists is_gm boolean not null default false;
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
alter table public.promises enable row level security;
alter table public.items enable row level security;
revoke all on public.rooms, public.players, public.messages, public.promises, public.items from anon, authenticated;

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
declare r rooms; a int; b int; t int; m int; res jsonb;
begin
  select * into r from rooms where code = p_code;
  m := case when r.total_rounds > 1 and r.round >= r.total_rounds then 2 else 1 end; -- 最終ラウンドは2倍
  if r.phase = 'talk' and now() >= r.deadline then
    delete from promises where room_code = p_code and not accepted;
    update rooms set phase = 'vote', deadline = now() + interval '32 seconds' where code = p_code;
  elsif r.phase = 'vote' and (now() >= r.deadline or not exists (
      select 1 from players where room_code = p_code and vote is null and not is_gm
        and last_seen > now() - interval '15 seconds')) then
    select count(*) filter (where vote = 'A'), count(*) filter (where vote = 'B'),
           count(*) filter (where vote <> declared)
      into a, b, t from players where room_code = p_code;
    with v as (
      -- vp は投票そのものの点数（便乗で写し取る分）
      select id, name, declared, vote, coins, m *
        case when vote is null then -20
          -- A=協力 B=裏切り: 全員協力 +20 / 裏切りが半数以下なら裏切り +30・協力 -20 / 半数超は裏切り -50・協力 -20
             when b = 0 then 20
             when b * 2 <= a + b then (case when vote = 'B' then 30 else -20 end)
             else (case when vote = 'B' then -50 else -20 end) end as vp
      from players where room_code = p_code and not is_gm
    ), base as (
      select id, name, declared, vote, coins, vp + m *
        case when vote is null or declared is null then 0
             when vote = declared then 5
             when t * 2 <= a + b then 10
             else -20 end as delta
      from v
    ), used as (
      -- 有効な告発・便乗。投票していない人がいるものは無効
      select i.kind, me.id as me_id, me.name as me_name, tg.id as tg_id, tg.name as tg_name,
        tg.vote <> tg.declared as hit, tg.vp as tg_vp
      from items i join v me on me.id = i.player_id join v tg on tg.id = i.target_id
      where i.room_code = p_code and i.round = r.round and me.vote is not null and tg.vote is not null
        and (i.kind = 'ride' or tg.declared is not null)
    ), fx as (
      select me_id as id, m * (case when hit then 20 else -20 end) as pts,
        jsonb_build_object('type', 'accuse', 'who', tg_name, 'hit', hit) as note from used where kind = 'accuse'
      union all
      select tg_id, m * (case when hit then -20 else 10 end),
        jsonb_build_object('type', 'accused', 'who', me_name, 'hit', hit) from used where kind = 'accuse'
      union all
      select me_id, tg_vp, jsonb_build_object('type', 'ride', 'who', tg_name) from used where kind = 'ride'
    ), extra as (
      select id, sum(pts)::int as pts, jsonb_agg(note || jsonb_build_object('pts', pts)) as notes from fx group by id
    ), pr as (
      -- 約束した2人を1行ずつにする。どちらかが未投票なら約束は無効
      select me.id, other.name as partner, x.choice, me.vote = x.choice as kept,
        (case when me.vote = x.choice and other.vote = x.choice then 15
              when me.vote = x.choice then -20
              when other.vote = x.choice then 20
              else -30 end) * (case when r.total_rounds > 1 and r.round >= r.total_rounds then 2 else 1 end) as pts
      from promises x
      join players me on me.id in (x.from_id, x.to_id)
      join players other on other.id in (x.from_id, x.to_id) and other.id <> me.id
      where x.room_code = p_code and x.round = r.round and x.accepted
        and me.vote is not null and other.vote is not null
    ), d as (
      select base.id, name, declared, vote, coins, delta + coalesce(pr.pts, 0) + coalesce(extra.pts, 0) as delta, extra.notes as items,
        case when pr.id is not null then jsonb_build_object('partner', pr.partner, 'choice', pr.choice, 'kept', pr.kept, 'pts', pr.pts) end as promise
      from base left join pr on pr.id = base.id left join extra on extra.id = base.id
    ), u as (
      update players pl set coins = greatest(0, least(5000, d.coins + d.delta))
      from d where pl.id = d.id
    )
    select jsonb_build_object('a', a, 'b', b, 'betrayers', t, 'rows', jsonb_agg(
      jsonb_build_object('name', name, 'declared', declared, 'vote', vote, 'delta', delta, 'before', coins, 'promise', promise, 'items', items) order by random()),
      'duration', ceil(10 + 2 * count(*))::int)
      into res from d;
    -- 無効になった権利は返す
    delete from items i using players me, players tg
      where i.room_code = p_code and i.round = r.round and me.id = i.player_id and tg.id = i.target_id
        and (me.vote is null or tg.vote is null or (i.kind = 'accuse' and tg.declared is null));
    update rooms set phase = 'result', deadline = now() + make_interval(secs => (res->>'duration')::int), last_result = res where code = p_code;
  elsif r.phase = 'result' and now() >= r.deadline then
    if r.round < r.total_rounds then
      update players set declared = null, vote = null where room_code = p_code;
      update rooms set phase = 'talk', round = round + 1, deadline = now() + interval '62 seconds' where code = p_code;
    else
      with x as (select id, rank() over (order by coins desc) as rk from players where room_code = p_code and not is_gm)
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
  if (select count(*) from players where room_code = r.code and not is_gm) >= 20 then raise exception '満員です（最大20人）'; end if;
  if exists (select 1 from players where room_code = r.code and name = n) then raise exception 'その名前は使われています'; end if;
  insert into players (room_code, name) values (r.code, n) returning * into p;
  update rooms set host_id = p.id where code = r.code and host_id is null;
  return jsonb_build_object('code', r.code, 'token', p.token);
end $$;

create or replace function public.create_room(p_name text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare c text; res jsonb; chars text := 'ABCDEFGHJKMNPQRSTUVWXYZ23456789';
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
  res := join_room(c, p_name);
  update players set is_gm = true where token = (res->>'token')::uuid;
  return res;
end $$;

drop function if exists public.start_game(text, uuid);
drop function if exists public.start_game(text, uuid, int);
create or replace function public.start_game(p_code text, p_token uuid, p_rounds int, p_powers boolean default true) returns void
language plpgsql security definer set search_path = public as $$
declare p players := _me(p_code, p_token);
begin
  if not exists (select 1 from rooms where code = p_code and host_id = p.id and phase = 'lobby') then raise exception 'ホストだけが開始できます'; end if;
  if (select count(*) from players where room_code = p_code and not is_gm) < 2 then raise exception '2人以上必要です'; end if;
  if p_rounds is null or p_rounds not between 1 and 10 then raise exception 'ラウンド数は1〜10です'; end if;
  update rooms set phase = 'talk', round = 1, total_rounds = p_rounds, powers = coalesce(p_powers, true), deadline = now() + interval '62 seconds' where code = p_code;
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
  if p.is_gm then raise exception 'ゲームマスターは投票できません'; end if;
  perform _advance(p_code);
  select phase into ph from rooms where code = p_code;
  if ph = 'talk' then update players set declared = p_choice where id = p.id;
  elsif ph = 'vote' then update players set vote = p_choice where id = p.id; perform _advance(p_code);
  end if;
end $$;

create or replace function public.propose_promise(p_code text, p_token uuid, p_to text, p_choice text) returns void
language plpgsql security definer set search_path = public as $$
declare p players := _me(p_code, p_token); r rooms; other players;
begin
  perform _advance(p_code);
  select * into r from rooms where code = p_code;
  if not r.powers then raise exception 'このゲームは権利なしです'; end if;
  if r.phase <> 'talk' then raise exception '約束は宣言フェーズだけ申し込めます'; end if;
  if p_choice is null or p_choice not in ('A', 'B') then raise exception '約束の内容を選んでください'; end if;
  select * into other from players where room_code = p_code and name = p_to;
  if p.is_gm or other.id is null or other.id = p.id or other.is_gm then raise exception '相手を選んでください'; end if;
  if exists (select 1 from promises where room_code = p_code and accepted and p.id in (from_id, to_id)) then raise exception '約束は1ゲームに1回です'; end if;
  if exists (select 1 from promises where room_code = p_code and accepted and other.id in (from_id, to_id)) then raise exception 'その人はもう約束を使いました'; end if;
  delete from promises where room_code = p_code and from_id = p.id and not accepted;
  insert into promises (room_code, round, from_id, to_id, choice) values (p_code, r.round, p.id, other.id, p_choice);
end $$;

create or replace function public.answer_promise(p_code text, p_token uuid, p_id bigint, p_accept boolean) returns void
language plpgsql security definer set search_path = public as $$
declare p players := _me(p_code, p_token); x promises;
begin
  perform _advance(p_code);
  select * into x from promises where id = p_id and room_code = p_code and to_id = p.id and not accepted;
  if x.id is null or (select phase from rooms where code = p_code) <> 'talk' then raise exception 'この申し込みはもう無効です'; end if;
  if not coalesce(p_accept, false) then delete from promises where id = x.id; return; end if;
  if exists (select 1 from promises where room_code = p_code and accepted
      and (p.id in (from_id, to_id) or x.from_id in (from_id, to_id))) then raise exception '約束は1ゲームに1回です'; end if;
  update promises set accepted = true where id = x.id;
  delete from promises where room_code = p_code and not accepted
    and (from_id in (p.id, x.from_id) or to_id in (p.id, x.from_id));
end $$;

create or replace function public.use_item(p_code text, p_token uuid, p_kind text, p_to text) returns void
language plpgsql security definer set search_path = public as $$
declare p players := _me(p_code, p_token); r rooms; other players;
begin
  perform _advance(p_code);
  select * into r from rooms where code = p_code;
  if not r.powers then raise exception 'このゲームは権利なしです'; end if;
  if r.phase <> 'vote' then raise exception '選択フェーズだけ使えます'; end if;
  if p_kind is null or p_kind not in ('accuse', 'ride') then raise exception '不明な権利です'; end if;
  if exists (select 1 from items where player_id = p.id and kind = p_kind and round <> r.round) then raise exception 'この権利はもう使いました'; end if;
  delete from items where player_id = p.id and kind = p_kind;
  if p_to is null then return; end if; -- 取り消し
  if exists (select 1 from items where player_id = p.id and round = r.round)
     or exists (select 1 from promises where room_code = p_code and accepted and round = r.round and p.id in (from_id, to_id))
    then raise exception '権利は1ラウンドに1つまでです'; end if;
  select * into other from players where room_code = p_code and name = p_to;
  if p.is_gm or other.id is null or other.id = p.id or other.is_gm then raise exception '相手を選んでください'; end if;
  if p_kind = 'accuse' and other.declared is null then raise exception '宣言していない人は告発できません'; end if;
  insert into items (room_code, round, player_id, target_id, kind) values (p_code, r.round, p.id, other.id, p_kind);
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
  delete from promises where room_code = p_code;
  delete from items where room_code = p_code;
  update players set coins = 300, declared = null, vote = null, bonus = null, final = null, rank = null where room_code = p_code;
  update rooms set phase = 'lobby', round = 0, last_result = null where code = p_code;
end $$;

create or replace function public.leave_room(p_code text, p_token uuid) returns void
language plpgsql security definer set search_path = public as $$
declare p players := _me(p_code, p_token);
begin
  delete from players where id = p.id and exists (select 1 from rooms where code = p_code and phase = 'lobby');
end $$;

create or replace function public.kick_player(p_code text, p_token uuid, p_name text) returns void
language plpgsql security definer set search_path = public as $$
declare p players := _me(p_code, p_token);
begin
  if not p.is_gm then raise exception 'ゲームマスターだけが退出させられます'; end if;
  delete from players where room_code = p_code and name = p_name and not is_gm;
  perform _advance(p_code);
end $$;

create or replace function public.get_state(p_code text, p_token uuid) returns jsonb
language plpgsql security definer set search_path = public as $$
declare p players := _me(p_code, p_token); r rooms;
begin
  -- ホストが30秒以上いなければ交代
  update rooms set host_id = p.id where code = p_code and (p.is_gm or not exists (
    select 1 from players where id = rooms.host_id and last_seen > now() - interval '30 seconds'));
  perform _advance(p_code);
  select * into r from rooms where code = p_code;
  select * into p from players where id = p.id;
  return jsonb_build_object(
    'phase', r.phase, 'round', r.round, 'total', r.total_rounds, 'powers', r.powers,
    'seconds_left', greatest(0, extract(epoch from r.deadline - now())),
    'me', jsonb_build_object('name', p.name, 'declared', p.declared, 'vote', p.vote, 'is_host', r.host_id = p.id, 'is_gm', p.is_gm),
    'gm', (select name from players where room_code = p_code and is_gm),
    'players', (select coalesce(jsonb_agg(jsonb_build_object(
        'name', name, 'coins', coins, 'declared', declared, 'voted', vote is not null,
        'online', last_seen > now() - interval '15 seconds', 'is_host', id = r.host_id,
        'bonus', bonus, 'final', final, 'rank', rank) order by rank, joined_at), '[]'::jsonb)
      from players where room_code = p_code and not is_gm),
    'promise', jsonb_build_object(
      'used', exists (select 1 from promises where room_code = p_code and accepted and p.id in (from_id, to_id)),
      'list', coalesce((select jsonb_agg(jsonb_build_object('from', f.name, 'to', t.name, 'choice', x.choice) order by x.id)
        from promises x join players f on f.id = x.from_id join players t on t.id = x.to_id
        where x.room_code = p_code and x.accepted and x.round = r.round), '[]'::jsonb),
      'incoming', coalesce((select jsonb_agg(jsonb_build_object('id', x.id, 'from', f.name, 'choice', x.choice) order by x.id)
        from promises x join players f on f.id = x.from_id
        where x.room_code = p_code and x.to_id = p.id and not x.accepted), '[]'::jsonb),
      'outgoing', (select jsonb_build_object('to', t.name, 'choice', x.choice) from promises x join players t on t.id = x.to_id
        where x.room_code = p_code and x.from_id = p.id and not x.accepted),
      'taken', coalesce((select jsonb_agg(pl.name) from players pl where pl.room_code = p_code and exists (
        select 1 from promises x where x.room_code = p_code and x.accepted and pl.id in (x.from_id, x.to_id))), '[]'::jsonb)),
    'items', (select jsonb_object_agg(k, jsonb_build_object(
        'target', (select tg.name from items i join players tg on tg.id = i.target_id
          where i.player_id = p.id and i.kind = k and i.round = r.round and r.phase = 'vote'),
        'used', exists (select 1 from items i where i.player_id = p.id and i.kind = k
          and not (i.round = r.round and r.phase = 'vote'))))
      from unnest(array['accuse', 'ride']) k),
    'result', case when r.phase in ('result', 'finished') then r.last_result end,
    'messages', coalesce((select jsonb_agg(jsonb_build_object('name', name, 'body', body) order by id)
      from (select * from messages where room_code = p_code order by id desc limit 30) m), '[]'::jsonb));
end $$;

revoke execute on function public._me(text, uuid), public._advance(text) from public, anon, authenticated;
grant execute on function
  public.create_room(text), public.join_room(text, text), public.start_game(text, uuid, int, boolean),
  public.skip_talk(text, uuid), public.choose(text, uuid, text), public.send_message(text, uuid, text),
  public.play_again(text, uuid), public.leave_room(text, uuid),
  public.propose_promise(text, uuid, text, text), public.answer_promise(text, uuid, bigint, boolean),
  public.use_item(text, uuid, text, text),
  public.kick_player(text, uuid, text), public.get_state(text, uuid)
to anon, authenticated;

notify pgrst, 'reload schema';
