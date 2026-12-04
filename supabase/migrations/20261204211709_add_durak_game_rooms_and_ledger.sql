-- Durak rooms, server-side game state, and shared-balance ledger.
alter table public.transactions drop constraint if exists transactions_type_check;
alter table public.transactions add constraint transactions_type_check check (type = any (array[
'deposit','withdrawal','bet','bet_placed','bet_won','bet_lost','refund','admin_adjustment','slice_reward',
'luna_purchase','luna_gift','luna_loan','luna_loan_repayment','luna_food','bank_card_purchase','bank_loan_default',
'luna_daily_reward','luna_lavka_order','luna_status_penalty','poker_buyin','poker_cashout','poker_payout',
'durak_buyin','durak_cashout','durak_payout']::text[]));
create table if not exists public.durak_rooms (
 id uuid primary key default gen_random_uuid(), code text not null unique,
 title text not null default 'Стол друзей', mode text not null default 'podkidnoy' check(mode in ('podkidnoy')),
 capacity smallint not null check(capacity between 2 and 6), buy_in bigint not null check(buy_in between 500 and 50000),
 pot bigint not null default 0 check(pot>=0), host_user_id uuid not null references public.profiles(id),
 status text not null default 'waiting' check(status in ('waiting','playing','finished','cancelled')),
 created_at timestamptz not null default now(), updated_at timestamptz not null default now()
);
create table if not exists public.durak_room_players (
 room_id uuid not null references public.durak_rooms(id) on delete cascade,
 user_id uuid not null references public.profiles(id), seat smallint not null check(seat between 1 and 6),
 avatar_id text not null default 'bob', joined_at timestamptz not null default now(),
 primary key(room_id,user_id), unique(room_id,seat), unique(user_id,room_id)
);
create table if not exists public.durak_games (
 id uuid primary key default gen_random_uuid(), room_id uuid not null references public.durak_rooms(id) on delete cascade,
 hand_no integer not null default 1, status text not null default 'playing' check(status in ('playing','finished')),
 version integer not null default 1, state jsonb not null default '{}'::jsonb,
 created_at timestamptz not null default now(), updated_at timestamptz not null default now(), unique(room_id,hand_no)
);
create index if not exists durak_rooms_status_created_idx on public.durak_rooms(status,created_at desc);
create index if not exists durak_room_players_user_idx on public.durak_room_players(user_id);
create index if not exists durak_games_room_created_idx on public.durak_games(room_id,created_at desc);
alter table public.durak_rooms enable row level security;
alter table public.durak_room_players enable row level security;
alter table public.durak_games enable row level security;
revoke all on public.durak_rooms,public.durak_room_players,public.durak_games from anon,authenticated;
grant all on public.durak_rooms,public.durak_room_players,public.durak_games to service_role;

create or replace function public.durak_create_room(p_user_id uuid,p_title text,p_capacity integer,p_buy_in bigint,p_avatar_id text default 'bob')
returns jsonb language plpgsql security definer set search_path=public,pg_temp as $$
declare v_room public.durak_rooms; v_code text; v_balance bigint;
begin
 perform pg_advisory_xact_lock(hashtextextended(p_user_id::text,0));
 if p_capacity<2 or p_capacity>6 then raise exception 'Количество игроков должно быть от 2 до 6'; end if;
 if p_buy_in<500 or p_buy_in>50000 then raise exception 'Бай-ин должен быть от 500 до 50 000'; end if;
 if not exists(select 1 from public.profiles where id=p_user_id) then raise exception 'Профиль игрока не найден'; end if;
 if exists(select 1 from public.poker_room_players rp join public.poker_rooms r on r.id=rp.room_id where rp.user_id=p_user_id and r.status in ('waiting','starting','playing'))
 or exists(select 1 from public.durak_room_players rp join public.durak_rooms r on r.id=rp.room_id where rp.user_id=p_user_id and r.status in ('waiting','playing')) then raise exception 'Ты уже находишься за другим игровым столом'; end if;
 select balance into v_balance from public.balances where user_id=p_user_id for update;
 if coalesce(v_balance,0)<p_buy_in then raise exception 'Недостаточно средств для бай-ина'; end if;
 update public.balances set balance=balance-p_buy_in,updated_at=now() where user_id=p_user_id;
 insert into public.transactions(user_id,amount,type,note) values(p_user_id,-p_buy_in,'durak_buyin','Бай-ин в Дурак');
 loop v_code:=upper(substr(md5(random()::text||clock_timestamp()::text),1,6)); exit when not exists(select 1 from public.durak_rooms where code=v_code); end loop;
 insert into public.durak_rooms(code,title,capacity,buy_in,pot,host_user_id)
 values(v_code,coalesce(nullif(left(trim(p_title),48),''),'Стол Дурак'),p_capacity,p_buy_in,p_buy_in,p_user_id) returning * into v_room;
 insert into public.durak_room_players(room_id,user_id,seat,avatar_id) values(v_room.id,p_user_id,1,coalesce(nullif(p_avatar_id,''),'bob'));
 return jsonb_build_object('room_id',v_room.id,'code',v_room.code,'status',v_room.status,'capacity',v_room.capacity,'buy_in',v_room.buy_in,'pot',v_room.pot);
end $$;

create or replace function public.durak_join_room(p_user_id uuid,p_code text,p_avatar_id text default 'bob')
returns jsonb language plpgsql security definer set search_path=public,pg_temp as $$
declare v_room public.durak_rooms; v_count integer; v_seat integer; v_balance bigint;
begin
 perform pg_advisory_xact_lock(hashtextextended(p_user_id::text,0));
 select * into v_room from public.durak_rooms where code=upper(trim(p_code)) for update;
 if not found then raise exception 'Комната не найдена'; end if;
 if v_room.status<>'waiting' then raise exception 'Игра уже началась'; end if;
 if exists(select 1 from public.poker_room_players rp join public.poker_rooms r on r.id=rp.room_id where rp.user_id=p_user_id and r.status in ('waiting','starting','playing'))
 or exists(select 1 from public.durak_room_players rp join public.durak_rooms r on r.id=rp.room_id where rp.user_id=p_user_id and r.status in ('waiting','playing') and rp.room_id<>v_room.id) then raise exception 'Ты уже находишься за другим игровым столом'; end if;
 if exists(select 1 from public.durak_room_players where room_id=v_room.id and user_id=p_user_id) then
  select count(*) into v_count from public.durak_room_players where room_id=v_room.id;
  return jsonb_build_object('room_id',v_room.id,'code',v_room.code,'players',v_count,'capacity',v_room.capacity,'buy_in',v_room.buy_in);
 end if;
 select count(*) into v_count from public.durak_room_players where room_id=v_room.id;
 if v_count>=v_room.capacity then raise exception 'В комнате уже нет свободных мест'; end if;
 select balance into v_balance from public.balances where user_id=p_user_id for update;
 if coalesce(v_balance,0)<v_room.buy_in then raise exception 'Недостаточно средств для бай-ина'; end if;
 update public.balances set balance=balance-v_room.buy_in,updated_at=now() where user_id=p_user_id;
 insert into public.transactions(user_id,amount,type,note) values(p_user_id,-v_room.buy_in,'durak_buyin','Бай-ин в Дурак: '||v_room.code);
 select s into v_seat from generate_series(1,v_room.capacity) s where not exists(select 1 from public.durak_room_players rp where rp.room_id=v_room.id and rp.seat=s) order by s limit 1;
 insert into public.durak_room_players(room_id,user_id,seat,avatar_id) values(v_room.id,p_user_id,v_seat,coalesce(nullif(p_avatar_id,''),'bob'));
 update public.durak_rooms set pot=pot+v_room.buy_in,updated_at=now() where id=v_room.id;
 select count(*) into v_count from public.durak_room_players where room_id=v_room.id;
 return jsonb_build_object('room_id',v_room.id,'code',v_room.code,'players',v_count,'capacity',v_room.capacity,'buy_in',v_room.buy_in,'pot',v_room.pot+v_room.buy_in);
end $$;

create or replace function public.durak_leave_room(p_user_id uuid,p_room_id uuid)
returns jsonb language plpgsql security definer set search_path=public,pg_temp as $$
declare v_room public.durak_rooms; v_player record;
begin
 select * into v_room from public.durak_rooms where id=p_room_id for update;
 if not found then raise exception 'Комната не найдена'; end if;
 if v_room.status='waiting' then
  if v_room.host_user_id=p_user_id then
   for v_player in select user_id from public.durak_room_players where room_id=p_room_id loop
    insert into public.balances(user_id,balance) values(v_player.user_id,v_room.buy_in) on conflict(user_id) do update set balance=public.balances.balance+excluded.balance,updated_at=now();
    insert into public.transactions(user_id,amount,type,note) values(v_player.user_id,v_room.buy_in,'durak_cashout','Возврат бай-ина: комната отменена');
   end loop;
   delete from public.durak_room_players where room_id=p_room_id;
   update public.durak_rooms set status='cancelled',pot=0,updated_at=now() where id=p_room_id;
   return jsonb_build_object('ok',true,'status','cancelled','cashout_all',true);
  end if;
  if not exists(select 1 from public.durak_room_players where room_id=p_room_id and user_id=p_user_id) then raise exception 'Ты не участник этой комнаты'; end if;
  insert into public.balances(user_id,balance) values(p_user_id,v_room.buy_in) on conflict(user_id) do update set balance=public.balances.balance+excluded.balance,updated_at=now();
  insert into public.transactions(user_id,amount,type,note) values(p_user_id,v_room.buy_in,'durak_cashout','Возврат бай-ина из комнаты ожидания');
  delete from public.durak_room_players where room_id=p_room_id and user_id=p_user_id;
  update public.durak_rooms set pot=greatest(0,pot-v_room.buy_in),updated_at=now() where id=p_room_id;
  return jsonb_build_object('ok',true,'status','waiting','cashout',v_room.buy_in);
 end if;
 if v_room.status='playing' then raise exception 'Нельзя покинуть стол во время партии'; end if;
 raise exception 'Этот стол уже закрыт';
end $$;

create or replace function public.durak_start_game(p_room_id uuid,p_user_id uuid)
returns jsonb language plpgsql security definer set search_path=public,pg_temp as $$
declare
 v_room public.durak_rooms; v_count integer; v_deck text[]; v_ranks text[]:=array['6','7','8','9','T','J','Q','K','A'];
 v_hands jsonb:='{}'::jsonb; v_uid uuid; v_seat integer; v_i integer; v_card text; v_trump text; v_trump_suit text;
 v_attacker uuid; v_best_rank integer:=999; v_rank integer; v_next uuid; v_players jsonb:='[]'::jsonb; v_player record; v_game_id uuid; v_state jsonb;
begin
 select * into v_room from public.durak_rooms where id=p_room_id for update;
 if not found then raise exception 'Комната не найдена'; end if;
 if v_room.host_user_id<>p_user_id then raise exception 'Начать партию может только создатель комнаты'; end if;
 if v_room.status<>'waiting' then raise exception 'Эта комната уже запущена'; end if;
 select count(*) into v_count from public.durak_room_players where room_id=p_room_id;
 if v_count<2 then raise exception 'Для игры нужны минимум два игрока'; end if;
 select array_agg(r||s order by random()) into v_deck from unnest(v_ranks) r cross join unnest(array['s','h','d','c']) s;
 v_trump:=v_deck[36]; v_trump_suit:=right(v_trump,1);
 for v_player in select user_id,seat from public.durak_room_players where room_id=p_room_id order by seat loop
  v_uid:=v_player.user_id; v_seat:=v_player.seat;
  for v_i in 1..6 loop
   v_card:=v_deck[((v_seat-1)*6)+v_i];
   v_hands:=jsonb_set(v_hands,array[v_uid::text],coalesce(v_hands->v_uid::text,'[]'::jsonb)||jsonb_build_array(v_card),true);
  end loop;
  v_players:=v_players||jsonb_build_array(jsonb_build_object('user_id',v_uid,'seat',v_seat));
 end loop;
 v_deck:=v_deck[(v_count*6)+1:36];
 for v_player in select user_id,seat from public.durak_room_players where room_id=p_room_id order by seat loop
  for v_card in select jsonb_array_elements_text(v_hands->v_player.user_id::text) loop
   if right(v_card,1)=v_trump_suit then v_rank:=array_position(v_ranks,left(v_card,1)); if v_rank<v_best_rank then v_best_rank:=v_rank; v_attacker:=v_player.user_id; end if; end if;
  end loop;
 end loop;
 if v_attacker is null then select user_id into v_attacker from public.durak_room_players where room_id=p_room_id order by seat limit 1; end if;
 select user_id into v_next from public.durak_room_players where room_id=p_room_id and seat>(select seat from public.durak_room_players where room_id=p_room_id and user_id=v_attacker) order by seat limit 1;
 if v_next is null then select user_id into v_next from public.durak_room_players where room_id=p_room_id order by seat limit 1; end if;
 v_state:=jsonb_build_object('hands',v_hands,'deck',to_jsonb(coalesce(v_deck,array[]::text[])),'discard','[]'::jsonb,'trump_card',v_trump,'trump_suit',v_trump_suit,'players',v_players,'attacker',v_attacker,'defender',v_next,'turn',v_attacker,'phase','attack','table','[]'::jsonb,'passers','[]'::jsonb,'out_order','[]'::jsonb,'max_cards',6,'last_thrower',v_attacker,'last_action','Карты розданы','winner',null);
 insert into public.durak_games(room_id,hand_no,status,state) values(p_room_id,1,'playing',v_state) returning id into v_game_id;
 update public.durak_rooms set status='playing',updated_at=now() where id=p_room_id;
 return jsonb_build_object('game_id',v_game_id,'room_id',p_room_id,'status','playing');
end $$;

create or replace function public.durak_save_state(p_game_id uuid,p_expected_version integer,p_state jsonb,p_status text default 'playing',p_winner_id uuid default null)
returns jsonb language plpgsql security definer set search_path=public,pg_temp as $$
declare v_game public.durak_games; v_room public.durak_rooms;
begin
 select * into v_game from public.durak_games where id=p_game_id for update;
 if not found then raise exception 'Партия не найдена'; end if;
 if v_game.status<>'playing' or v_game.version<>p_expected_version then raise exception 'Состояние игры уже изменилось, обнови стол'; end if;
 if p_status not in ('playing','finished') then raise exception 'Некорректный статус партии'; end if;
 update public.durak_games set state=p_state,status=p_status,version=version+1,updated_at=now() where id=p_game_id;
 if p_status='finished' then
  select * into v_room from public.durak_rooms where id=v_game.room_id for update;
  if p_winner_id is null or not exists(select 1 from public.durak_room_players where room_id=v_room.id and user_id=p_winner_id) then raise exception 'Не удалось определить победителя'; end if;
  insert into public.balances(user_id,balance) values(p_winner_id,v_room.pot) on conflict(user_id) do update set balance=public.balances.balance+excluded.balance,updated_at=now();
  insert into public.transactions(user_id,amount,type,note) values(p_winner_id,v_room.pot,'durak_payout','Выигрыш партии Дурак · стол '||v_room.code);
  update public.durak_rooms set status='finished',updated_at=now() where id=v_room.id;
 end if;
 return jsonb_build_object('ok',true,'version',p_expected_version+1,'status',p_status);
end $$;
revoke all on function public.durak_create_room(uuid,text,integer,bigint,text) from public,anon,authenticated;
revoke all on function public.durak_join_room(uuid,text,text) from public,anon,authenticated;
revoke all on function public.durak_leave_room(uuid,uuid) from public,anon,authenticated;
revoke all on function public.durak_start_game(uuid,uuid) from public,anon,authenticated;
revoke all on function public.durak_save_state(uuid,integer,jsonb,text,uuid) from public,anon,authenticated;
grant execute on function public.durak_create_room(uuid,text,integer,bigint,text) to service_role;
grant execute on function public.durak_join_room(uuid,text,text) to service_role;
grant execute on function public.durak_leave_room(uuid,uuid) to service_role;
grant execute on function public.durak_start_game(uuid,uuid) to service_role;
grant execute on function public.durak_save_state(uuid,integer,jsonb,text,uuid) to service_role;
