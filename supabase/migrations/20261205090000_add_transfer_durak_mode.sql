-- Add the classic transfer variant without changing existing podkidnoy rooms or games.
alter table public.durak_rooms drop constraint if exists durak_rooms_mode_check;
alter table public.durak_rooms add constraint durak_rooms_mode_check check(mode in ('podkidnoy','perevodnoy'));

create or replace function public.durak_create_room(
 p_user_id uuid,
 p_title text,
 p_capacity integer,
 p_buy_in bigint,
 p_avatar_id text default 'bob',
 p_mode text default 'podkidnoy'
)
returns jsonb language plpgsql security definer set search_path=public,pg_temp as $$
declare v_room public.durak_rooms; v_code text; v_balance bigint;
begin
 perform pg_advisory_xact_lock(hashtextextended(p_user_id::text,0));
 if p_capacity<2 or p_capacity>6 then raise exception 'Количество игроков должно быть от 2 до 6'; end if;
 if p_buy_in<500 or p_buy_in>50000 then raise exception 'Бай-ин должен быть от 500 до 50 000'; end if;
 if p_mode not in ('podkidnoy','perevodnoy') then raise exception 'Неизвестный режим Дурака'; end if;
 if not exists(select 1 from public.profiles where id=p_user_id) then raise exception 'Профиль игрока не найден'; end if;
 if exists(select 1 from public.poker_room_players rp join public.poker_rooms r on r.id=rp.room_id where rp.user_id=p_user_id and r.status in ('waiting','starting','playing'))
 or exists(select 1 from public.durak_room_players rp join public.durak_rooms r on r.id=rp.room_id where rp.user_id=p_user_id and r.status in ('waiting','playing')) then raise exception 'Ты уже находишься за другим игровым столом'; end if;
 select balance into v_balance from public.balances where user_id=p_user_id for update;
 if coalesce(v_balance,0)<p_buy_in then raise exception 'Недостаточно средств для бай-ина'; end if;
 update public.balances set balance=balance-p_buy_in,updated_at=now() where user_id=p_user_id;
 insert into public.transactions(user_id,amount,type,note) values(p_user_id,-p_buy_in,'durak_buyin','Бай-ин в Дурак');
 loop v_code:=upper(substr(md5(random()::text||clock_timestamp()::text),1,6)); exit when not exists(select 1 from public.durak_rooms where code=v_code); end loop;
 insert into public.durak_rooms(code,title,mode,capacity,buy_in,pot,host_user_id)
 values(v_code,coalesce(nullif(left(trim(p_title),48),''),'Стол Дурак'),p_mode,p_capacity,p_buy_in,p_buy_in,p_user_id) returning * into v_room;
 insert into public.durak_room_players(room_id,user_id,seat,avatar_id) values(v_room.id,p_user_id,1,coalesce(nullif(p_avatar_id,''),'bob'));
 return jsonb_build_object('room_id',v_room.id,'code',v_room.code,'status',v_room.status,'mode',v_room.mode,'capacity',v_room.capacity,'buy_in',v_room.buy_in,'pot',v_room.pot);
end $$;

-- Existing start_game RPC remains unchanged; attach the room's selected mode to its private game state.
create or replace function public.durak_attach_room_mode()
returns trigger language plpgsql security definer set search_path=public,pg_temp as $$
declare v_mode text;
begin
 select mode into v_mode from public.durak_rooms where id=new.room_id;
 new.state:=jsonb_set(coalesce(new.state,'{}'::jsonb),'{mode}',to_jsonb(coalesce(v_mode,'podkidnoy')),true);
 return new;
end $$;
drop trigger if exists durak_attach_room_mode_before_insert on public.durak_games;
create trigger durak_attach_room_mode_before_insert
before insert on public.durak_games
for each row execute function public.durak_attach_room_mode();

revoke all on function public.durak_create_room(uuid,text,integer,bigint,text,text) from public,anon,authenticated;
grant execute on function public.durak_create_room(uuid,text,integer,bigint,text,text) to service_role;
revoke all on function public.durak_attach_room_mode() from public,anon,authenticated;
