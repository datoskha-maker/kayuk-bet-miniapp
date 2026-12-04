import { createClient } from '@supabase/supabase-js';
import { verifyTelegramInitData } from './telegram.js';

function send(res, status, body) { return res.status(status).json(body); }
const AVATARS = ['jack-jack','elastica','bob','shastik','frozone','edna','buddy'];
const RANKS = '6789TJQKA';
const SUITS = ['s','h','d','c'];
const cardRank = card => RANKS.indexOf(String(card || '')[0]);
const cardSuit = card => String(card || '').slice(-1);
const validCard = card => /^[6789TJQKA][shdc]$/.test(String(card || ''));
const sameRankOnTable = (card, table) => table.some(row =>
  row.attack_card?.[0] === card[0] || row.defend_card?.[0] === card[0]
);
const beats = (attack, defense, trump) => {
  const as = cardSuit(attack), ds = cardSuit(defense);
  if (as === ds) return cardRank(defense) > cardRank(attack);
  return ds === trump && as !== trump;
};
const handFor = (state, uid) => Array.isArray(state.hands?.[uid]) ? state.hands[uid] : [];
const setHand = (state, uid, hand) => { state.hands[uid] = hand; };
function markOut(state,uid){if(!(state.deck||[]).length&&handFor(state,uid).length===0&&!(state.out_order||[]).includes(uid))state.out_order=[...(state.out_order||[]),uid];}
const playerList = state => [...(state.players || [])].sort((a,b) => Number(a.seat)-Number(b.seat));
function nextSeatPlayer(state, uid, predicate = () => true) {
  const ps = playerList(state);
  if (!ps.length) return null;
  const i = ps.findIndex(p => p.user_id === uid);
  for (let step=1; step<=ps.length; step++) {
    const p = ps[(Math.max(i,0)+step)%ps.length];
    if (predicate(p)) return p.user_id;
  }
  return null;
}
function activeAttackers(state) {
  const out = new Set(state.out_order || []);
  return playerList(state).filter(p => p.user_id !== state.defender && !out.has(p.user_id) && handFor(state,p.user_id).length > 0);
}
function publicState(state, userId) {
  const counts = {};
  for (const p of state.players || []) counts[p.user_id] = handFor(state,p.user_id).length;
  const { hands, deck, ...visible } = state;
  return { ...visible, deck_count: Array.isArray(deck) ? deck.length : 0, hand_counts: counts, my_hand: handFor(state,userId) };
}
function drawCards(state, uid) {
  const hand = handFor(state,uid);
  while (hand.length < 6 && state.deck.length) hand.push(state.deck.shift());
  setHand(state,uid,hand);
}
function finishRound(state, took) {
  const defender = state.defender;
  const attackers = playerList(state).filter(p => p.user_id !== defender);
  const drawOrder = [];
  let cursor = state.attacker;
  for (let i=0; i<attackers.length; i++) {
    const found = attackers.find(p => p.user_id === cursor) || attackers[i];
    if (found && !drawOrder.includes(found.user_id)) drawOrder.push(found.user_id);
    cursor = nextSeatPlayer(state, found?.user_id, p => p.user_id !== defender && !drawOrder.includes(p.user_id));
  }
  if (!drawOrder.includes(defender)) drawOrder.push(defender);
  const cardsOnTable = [];
  for (const row of state.table) {
    cardsOnTable.push(row.attack_card);
    if (row.defend_card) cardsOnTable.push(row.defend_card);
  }
  if (took) {
    const h = handFor(state,defender).concat(cardsOnTable);
    setHand(state,defender,h);
  } else {
    state.discard = [...(state.discard || []), ...cardsOnTable];
  }
  state.table = [];
  state.passers = [];
  for (const uid of drawOrder) drawCards(state,uid);
  const out = new Set(state.out_order || []);
  for (const p of playerList(state)) {
    if (handFor(state,p.user_id).length === 0 && !out.has(p.user_id) && state.deck.length === 0) {
      state.out_order = [...(state.out_order || []),p.user_id];
      out.add(p.user_id);
    }
  }
  const remaining = playerList(state).filter(p => handFor(state,p.user_id).length > 0);
  if (state.deck.length === 0 && remaining.length <= 1) {
    const winner = (state.out_order || []).find(uid => uid !== remaining[0]?.user_id) || (remaining.length === 0 ? state.players?.[0]?.user_id : null);
    if (winner) {
      state.winner = winner;
      state.phase = 'finished';
      state.last_action = 'Партия завершена';
      return { finished:true, winner };
    }
  }
  const nextAttacker = nextSeatPlayer(state,defender,p => p.user_id !== defender && !out.has(p.user_id) && handFor(state,p.user_id).length > 0);
  if (!nextAttacker) {
    const winner = (state.out_order || [])[0];
    if (winner) {
      state.winner = winner; state.phase='finished'; state.last_action='Партия завершена';
      return { finished:true,winner };
    }
  }
  state.attacker = nextAttacker || defender;
  state.defender = nextSeatPlayer(state,state.attacker,p => p.user_id !== state.attacker && !out.has(p.user_id) && handFor(state,p.user_id).length>0) || state.attacker;
  state.turn = state.attacker;
  state.phase = 'attack';
  state.max_cards = handFor(state,state.defender).length;
  state.last_thrower = state.attacker;
  state.last_action = took ? 'Защищающийся взял карты' : 'Атака отбита';
  return { finished:false };
}
function applyAction(original, userId, action, card) {
  const state = JSON.parse(JSON.stringify(original));
  if (state.phase === 'finished' || state.winner) throw new Error('Партия уже завершена');
  if (state.turn !== userId) throw new Error('Сейчас не твой ход');
  if (!['attack','defend','transfer','throw','pass','take'].includes(action)) throw new Error('Неизвестное действие');
  if (action === 'attack') {
    if (state.phase !== 'attack' || state.attacker !== userId || state.table.length) throw new Error('Сейчас нельзя начинать атаку');
    if (!validCard(card) || !handFor(state,userId).includes(card)) throw new Error('Этой карты нет у тебя на руках');
    setHand(state,userId,handFor(state,userId).filter(x=>x!==card));
    markOut(state,userId);
    state.table.push({attack_card:card,defend_card:null,attacker_id:userId});
    state.max_cards = handFor(state,state.defender).length;
    state.phase='defend'; state.turn=state.defender; state.last_thrower=userId;
    state.last_action='Атака: '+card;
    return {state,finished:false};
  }
  if (action === 'transfer') {
    if (state.mode !== 'perevodnoy') throw new Error('Перевод доступен только в переводном режиме');
    if (state.phase !== 'defend' || userId !== state.defender) throw new Error('Сейчас нельзя переводить');
    if (!validCard(card) || !handFor(state,userId).includes(card)) throw new Error('Этой карты нет у тебя на руках');
    if (!sameRankOnTable(card,state.table)) throw new Error('Для перевода нужна карта того же достоинства, что уже лежит на столе');
    const nextDefender = nextSeatPlayer(state,userId,p => p.user_id !== userId && !(state.out_order||[]).includes(p.user_id) && handFor(state,p.user_id).length > 0);
    if (!nextDefender) throw new Error('Некому переводить атаку');
    if (state.table.length + 1 > handFor(state,nextDefender).length) throw new Error('Нельзя перевести: у следующего игрока недостаточно карт');
    setHand(state,userId,handFor(state,userId).filter(x=>x!==card));
    markOut(state,userId);
    state.table.push({attack_card:card,defend_card:null,attacker_id:userId,transferred:true});
    state.defender=nextDefender;
    state.max_cards=handFor(state,nextDefender).length;
    state.last_thrower=userId;
    state.passers=[];
    state.phase='defend';
    state.turn=nextDefender;
    state.last_action='Перевод атаки: '+card;
    return {state,finished:false};
  }
  if (action === 'defend') {
    if (state.phase !== 'defend' || userId !== state.defender) throw new Error('Сейчас нельзя отбиваться');
    if (!validCard(card) || !handFor(state,userId).includes(card)) throw new Error('Этой карты нет у тебя на руках');
    const target = state.table.find(row=>!row.defend_card);
    if (!target) throw new Error('Все карты уже побиты');
    if (!beats(target.attack_card,card,state.trump_suit)) throw new Error('Эта карта не бьёт атакующую');
    setHand(state,userId,handFor(state,userId).filter(x=>x!==card));
    target.defend_card=card;
    if (state.table.every(row=>row.defend_card)) {
      const nextThrower=nextSeatPlayer(state,state.last_thrower,p=>p.user_id!==state.defender && !(state.out_order||[]).includes(p.user_id) && handFor(state,p.user_id).length>0);
      if(nextThrower){state.phase='throw';state.passers=[];state.turn=nextThrower;}
      else {const result=finishRound(state,false);return {state,finished:result.finished,winner:result.winner};}
    } else {
      state.turn=state.defender;
    }
    state.last_action='Отбито: '+card;
    return {state,finished:false};
  }
  if (action === 'take') {
    if (state.phase !== 'defend' || userId !== state.defender || state.table.every(row=>row.defend_card)) throw new Error('Сейчас нельзя брать карты');
    const result=finishRound(state,true);
    return {state,finished:result.finished,winner:result.winner};
  }
  if (action === 'throw') {
    if (state.phase !== 'throw' || userId===state.defender) throw new Error('Сейчас нельзя подкидывать');
    if (!validCard(card) || !handFor(state,userId).includes(card)) throw new Error('Этой карты нет у тебя на руках');
    if (state.table.length >= Number(state.max_cards || 0)) throw new Error('Больше подкидывать нельзя: достигнут лимит карт');
    if (!sameRankOnTable(card,state.table)) throw new Error('Подкинуть можно только карту такого же достоинства, как на столе');
    setHand(state,userId,handFor(state,userId).filter(x=>x!==card));
    markOut(state,userId);
    state.table.push({attack_card:card,defend_card:null,attacker_id:userId});
    state.last_thrower=userId; state.phase='defend'; state.turn=state.defender; state.passers=[];
    state.last_action='Подкинута карта: '+card;
    return {state,finished:false};
  }
  if (action === 'pass') {
    if (state.phase !== 'throw' || userId===state.defender) throw new Error('Сейчас нельзя пасовать');
    const eligible=activeAttackers(state).map(p=>p.user_id);
    if (!(state.passers||[]).includes(userId)) state.passers=[...(state.passers||[]),userId];
    const next=nextSeatPlayer(state,userId,p=>eligible.includes(p.user_id)&&!(state.passers||[]).includes(p.user_id));
    if (next) { state.turn=next; state.last_action='Игрок пасует'; return {state,finished:false}; }
    const result=finishRound(state,false);
    return {state,finished:result.finished,winner:result.winner};
  }
  throw new Error('Некорректный ход');
}

export default async function handler(req,res) {
  res.setHeader('Cache-Control','no-store');
  const {TELEGRAM_BOT_TOKEN:botToken,SUPABASE_URL:url,SUPABASE_SERVICE_ROLE_KEY:key}=process.env;
  if(!botToken||!url||!key)return send(res,500,{error:'Server configuration missing'});
  const telegramUser=verifyTelegramInitData(req.headers['x-telegram-init-data'],botToken);
  if(!telegramUser?.id)return send(res,401,{error:'Telegram authentication failed. Reopen the Mini App.'});
  const supabase=createClient(url,key,{auth:{persistSession:false}});
  const {data:profile,error:profileError}=await supabase.from('profiles').select('id,telegram_id,username,display_name,telegram_photo_url').eq('telegram_id',telegramUser.id).maybeSingle();
  if(profileError)return send(res,500,{error:'Не удалось загрузить профиль игрока'});
  if(!profile)return send(res,404,{error:'Профиль не найден. Открой КАЮК BET и повтори вход.'});
  const avatarId=AVATARS.includes(String(req.body?.avatar_id||''))?String(req.body.avatar_id):'bob';

  if(req.method==='GET'){
    const roomId=String(req.query?.room_id||'');
    if(roomId){
      const {data:membership,error:memberError}=await supabase.from('durak_room_players').select('user_id').eq('room_id',roomId).eq('user_id',profile.id).maybeSingle();
      if(memberError)return send(res,500,{error:'Не удалось проверить участие в комнате'});
      if(!membership)return send(res,403,{error:'Ты не участник этой комнаты'});
      const {data:room,error}=await supabase.from('durak_rooms').select('*').eq('id',roomId).maybeSingle();
      if(error||!room)return send(res,404,{error:'Комната не найдена'});
      const {data:seats,error:seatError}=await supabase.from('durak_room_players').select('room_id,user_id,seat,avatar_id,joined_at').eq('room_id',roomId).order('seat');
      if(seatError)return send(res,500,{error:'Не удалось загрузить игроков'});
      const ids=(seats||[]).map(x=>x.user_id);
      const {data:profiles,error:playersError}=ids.length?await supabase.from('profiles').select('id,username,display_name,telegram_photo_url').in('id',ids):{data:[],error:null};
      if(playersError)return send(res,500,{error:'Не удалось загрузить профили игроков'});
      const {data:game,error:gameError}=await supabase.from('durak_games').select('id,hand_no,status,version,state,created_at').eq('room_id',roomId).order('hand_no',{ascending:false}).limit(1).maybeSingle();
      if(gameError)return send(res,500,{error:'Не удалось загрузить партию'});
      const players=(seats||[]).map(s=>{const p=(profiles||[]).find(x=>x.id===s.user_id);return {...s,name:p?.display_name||p?.username||'Игрок',photo_url:p?.telegram_photo_url||null,is_me:s.user_id===profile.id};});
      const {data:balanceRow}=await supabase.from('balances').select('balance').eq('user_id',profile.id).maybeSingle();
      return send(res,200,{room,players,game:game?{id:game.id,hand_no:game.hand_no,status:game.status,version:game.version,state:publicState(game.state,profile.id)}:null,balance:balanceRow?.balance??0,me:profile.id});
    }
    const {data:rooms,error}=await supabase.from('durak_rooms').select('id,code,title,mode,capacity,buy_in,pot,status,host_user_id,created_at').eq('status','waiting').order('created_at',{ascending:false}).limit(40);
    if(error)return send(res,500,{error:'Не удалось загрузить комнаты'});
    const ids=(rooms||[]).map(x=>x.id);
    const {data:seats,error:seatsError}=ids.length?await supabase.from('durak_room_players').select('room_id,user_id,seat').in('room_id',ids).order('seat'):{data:[],error:null};
    if(seatsError)return send(res,500,{error:'Не удалось загрузить участников'});
    const userIds=[...new Set((seats||[]).map(x=>x.user_id))];
    const {data:profiles,error:profilesError}=userIds.length?await supabase.from('profiles').select('id,username,display_name').in('id',userIds):{data:[],error:null};
    if(profilesError)return send(res,500,{error:'Не удалось загрузить профили'});
    const {data:membership,error:membershipError}=await supabase.from('durak_room_players').select('room_id,seat,joined_at').eq('user_id',profile.id).order('joined_at',{ascending:false}).limit(1).maybeSingle();
    if(membershipError)return send(res,500,{error:'Не удалось проверить текущую комнату'});
    let activeRoom=null;
    if(membership?.room_id){
      const {data:candidate}=await supabase.from('durak_rooms').select('id,code,title,status,capacity,buy_in,pot,host_user_id').eq('id',membership.room_id).maybeSingle();
      if(candidate&&['waiting','playing'].includes(candidate.status))activeRoom={...candidate,seat:membership.seat};
    }
    return send(res,200,{active_room:activeRoom,rooms:(rooms||[]).map(room=>({...room,players:(seats||[]).filter(s=>s.room_id===room.id).map(s=>{const p=(profiles||[]).find(x=>x.id===s.user_id);return {id:s.user_id,seat:s.seat,name:p?.display_name||p?.username||'Игрок'};})})),me:profile.id});
  }
  if(req.method!=='POST'){res.setHeader('Allow','GET, POST');return send(res,405,{error:'Method not allowed'});}
  let body=req.body;if(typeof body==='string'){try{body=JSON.parse(body)}catch{body=null}}
  if(!body||typeof body!=='object')return send(res,400,{error:'Некорректный запрос'});
  let result;
  if(body.action==='create'){
    const capacity=Number(body.capacity),buyIn=Number(body.buy_in);
    if(!Number.isInteger(capacity)||capacity<2||capacity>6)return send(res,400,{error:'Выбери от 2 до 6 игроков'});
    if(!Number.isSafeInteger(buyIn)||buyIn<500||buyIn>50000)return send(res,400,{error:'Бай-ин должен быть от 500 до 50 000'});
    const mode=body.mode==='perevodnoy'?'perevodnoy':'podkidnoy';
    result=await supabase.rpc('durak_create_room',{p_user_id:profile.id,p_title:String(body.title||'Стол друзей'),p_capacity:capacity,p_buy_in:buyIn,p_avatar_id:avatarId,p_mode:mode});
  }else if(body.action==='join'){
    result=await supabase.rpc('durak_join_room',{p_user_id:profile.id,p_code:String(body.code||''),p_avatar_id:avatarId});
  }else if(body.action==='start'){
    const roomId=String(body.room_id||'');
    if(!/^[0-9a-f-]{36}$/i.test(roomId))return send(res,400,{error:'Некорректная комната'});
    result=await supabase.rpc('durak_start_game',{p_room_id:roomId,p_user_id:profile.id});
  }else if(body.action==='leave'){
    const roomId=String(body.room_id||'');
    if(!/^[0-9a-f-]{36}$/i.test(roomId))return send(res,400,{error:'Некорректная комната'});
    result=await supabase.rpc('durak_leave_room',{p_room_id:roomId,p_user_id:profile.id});
  }else if(body.action==='move'){
    const roomId=String(body.room_id||''),action=String(body.move||''),card=String(body.card||'');
    if(!/^[0-9a-f-]{36}$/i.test(roomId))return send(res,400,{error:'Некорректная комната'});
    const {data:membership}=await supabase.from('durak_room_players').select('user_id').eq('room_id',roomId).eq('user_id',profile.id).maybeSingle();
    if(!membership)return send(res,403,{error:'Ты не участник этой комнаты'});
    const {data:game,error:gameError}=await supabase.from('durak_games').select('id,version,status,state').eq('room_id',roomId).order('hand_no',{ascending:false}).limit(1).maybeSingle();
    if(gameError||!game)return send(res,404,{error:'Партия не найдена'});
    if(game.status!=='playing')return send(res,409,{error:'Партия уже завершена'});
    let next;
    try{next=applyAction(game.state,profile.id,action,card)}catch(e){return send(res,409,{error:e.message||'Недопустимый ход'});}
    const saved=await supabase.rpc('durak_save_state',{p_game_id:game.id,p_expected_version:game.version,p_state:next.state,p_status:next.finished?'finished':'playing',p_winner_id:next.winner||null});
    if(saved.error){const message=String(saved.error.message||'Не удалось сохранить ход');return send(res,409,{error:message});}
    return send(res,200,{ok:true,version:saved.data?.version,finished:next.finished||false,winner:next.winner||null});
  }else{
    return send(res,400,{error:'Неизвестное действие'});
  }
  if(result?.error){
    const message=String(result.error.message||'Durak action failed');
    console.warn('[durak]',result.error.code,message);
    return send(res,/недостаточно|уже находишься|нет свободных мест|не найден|не участник|уже началась|только создатель|минимум два|не можешь/i.test(message)?409:500,{error:message});
  }
  return send(res,200,{ok:true,...(result?.data||{})});
}
