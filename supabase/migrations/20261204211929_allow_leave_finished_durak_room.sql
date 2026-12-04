-- Let players close the finished table without touching the already-settled prize.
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
 if v_room.status='finished' then
  delete from public.durak_room_players where room_id=p_room_id and user_id=p_user_id;
  return jsonb_build_object('ok',true,'status','finished');
 end if;
 if v_room.status='playing' then raise exception 'Нельзя покинуть стол во время партии'; end if;
 raise exception 'Этот стол уже закрыт';
end $$;
revoke all on function public.durak_leave_room(uuid,uuid) from public,anon,authenticated;
grant execute on function public.durak_leave_room(uuid,uuid) to service_role;
