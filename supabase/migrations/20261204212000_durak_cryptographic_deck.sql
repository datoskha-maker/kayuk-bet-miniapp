-- Use the same cryptographic random source as the Texas Hold'em deck.

create or replace function public.durak_start_game(p_room_id uuid,p_user_id uuid)
returns jsonb language plpgsql security definer set search_path=public,pg_temp as $$
declare
 v_room public.durak_rooms; v_count integer; v_deck text[]; v_ranks text[]:=array['6','7','8','9','T','J','Q','K','A'];
 v_hands jsonb:='{}'::jsonb; v_uid uuid; v_i integer; v_card text; v_trump text; v_trump_suit text;
 v_attacker uuid; v_best_rank integer:=999; v_rank integer; v_next uuid; v_players jsonb:='[]'::jsonb; v_player record; v_game_id uuid; v_state jsonb; v_order integer:=0;
begin
 select * into v_room from public.durak_rooms where id=p_room_id for update;
 if not found then raise exception 'Комната не найдена'; end if;
 if v_room.host_user_id<>p_user_id then raise exception 'Начать партию может только создатель комнаты'; end if;
 if v_room.status<>'waiting' then raise exception 'Эта комната уже запущена'; end if;
 select count(*) into v_count from public.durak_room_players where room_id=p_room_id;
 if v_count<2 then raise exception 'Для игры нужны минимум два игрока'; end if;
 select array_agg(r||s order by encode(extensions.gen_random_bytes(16),'hex')) into v_deck
 from unnest(v_ranks) r cross join unnest(array['s','h','d','c']) s;
 v_trump:=v_deck[36]; v_trump_suit:=right(v_trump,1);
 for v_player in select user_id,seat from public.durak_room_players where room_id=p_room_id order by seat loop
  v_order:=v_order+1; v_uid:=v_player.user_id;
  for v_i in 1..6 loop
   v_card:=v_deck[((v_order-1)*6)+v_i];
   v_hands:=jsonb_set(v_hands,array[v_uid::text],coalesce(v_hands->v_uid::text,'[]'::jsonb)||jsonb_build_array(v_card),true);
  end loop;
  v_players:=v_players||jsonb_build_array(jsonb_build_object('user_id',v_uid,'seat',v_player.seat));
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
revoke all on function public.durak_start_game(uuid,uuid) from public,anon,authenticated;
grant execute on function public.durak_start_game(uuid,uuid) to service_role;
