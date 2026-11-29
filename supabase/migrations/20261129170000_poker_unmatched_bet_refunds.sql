-- Texas Hold'em: refund unmatched contribution layers during showdown settlement.
create or replace function public.poker_settle_showdown(p_room_id uuid)
returns jsonb
language plpgsql
security definer
set search_path=public,pg_temp
as $$
declare
  v_game public.poker_games;
  v_level record;
  v_player record;
  v_winner record;
  v_eligible uuid[];
  v_winners uuid[];
  v_best bigint;
  v_score bigint;
  v_previous bigint:=0;
  v_layer bigint;
  v_paid bigint:=0;
  v_refund bigint:=0;
  v_all_winners uuid[]:=array[]::uuid[];
  v_share bigint;
  v_remainder bigint;
begin
  select * into v_game from public.poker_games
   where room_id=p_room_id and status='showdown'
   order by hand_no desc limit 1 for update;
  if not found then return jsonb_build_object('settled',false); end if;
  if cardinality(v_game.board)<>5 then raise exception 'На столе должно быть 5 общих карт'; end if;

  for v_level in
    select distinct hand_contribution as cap from public.poker_game_players
    where game_id=v_game.id and hand_contribution>0 order by cap
  loop
    select (v_level.cap-v_previous)*count(*) into v_layer
      from public.poker_game_players where game_id=v_game.id and hand_contribution>=v_level.cap;
    select array_agg(user_id) into v_eligible from public.poker_game_players
     where game_id=v_game.id and hand_contribution>=v_level.cap and not folded;
    if coalesce(cardinality(v_eligible),0)=0 then
      -- This contribution slice is unmatched: return it to its contributors.
      update public.poker_game_players
        set stack=stack+(v_level.cap-v_previous)
        where game_id=v_game.id and hand_contribution>=v_level.cap;
      v_refund:=v_refund+v_layer;
      v_previous:=v_level.cap;
      continue;
    end if;
    v_best:=-1; v_winners:=array[]::uuid[];
    for v_player in
      select user_id,seat,hole_cards from public.poker_game_players
      where game_id=v_game.id and user_id=any(v_eligible)
    loop
      v_score:=public.poker_score7(v_player.hole_cards||v_game.board);
      if v_score>v_best then
        v_best:=v_score; v_winners:=array[v_player.user_id];
      elsif v_score=v_best then
        v_winners:=array_append(v_winners,v_player.user_id);
      end if;
    end loop;
    v_share:=v_layer/cardinality(v_winners);
    v_remainder:=v_layer%cardinality(v_winners);
    update public.poker_game_players set stack=stack+v_share
      where game_id=v_game.id and user_id=any(v_winners);
    if v_remainder>0 then
      select user_id into v_winner from public.poker_game_players
       where game_id=v_game.id and user_id=any(v_winners) order by seat limit 1;
      update public.poker_game_players set stack=stack+v_remainder
       where game_id=v_game.id and user_id=v_winner.user_id;
    end if;
    v_paid:=v_paid+v_layer;
    v_all_winners:=v_all_winners||v_winners;
    v_previous:=v_level.cap;
  end loop;

  update public.poker_games set pot=greatest(0,pot-v_refund)
    where id=v_game.id;
  update public.poker_room_players rp set stack=gp.stack
   from public.poker_game_players gp
   where gp.game_id=v_game.id and gp.user_id=rp.user_id and rp.room_id=p_room_id;
  update public.poker_game_players set last_action=case when user_id=any(v_all_winners) then 'winner' else coalesce(last_action,'showdown') end
   where game_id=v_game.id;
  update public.poker_games set status='complete',current_turn_seat=null,action_deadline=null,
    last_action='showdown_complete',updated_at=now() where id=v_game.id;
  return jsonb_build_object('settled',true,'pot',v_game.pot-v_refund,'paid',v_paid,'refund',v_refund,'winners',v_all_winners,'board',v_game.board);
end;
$$;