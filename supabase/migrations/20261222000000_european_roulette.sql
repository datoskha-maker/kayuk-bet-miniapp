-- KAYUK BET: secure European roulette ledger and atomic round settlement.
create table if not exists public.roulette_rounds (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null references public.profiles(id) on delete restrict,
  idempotency_key uuid not null unique,
  result_number integer not null check (result_number between 0 and 36),
  result_color text not null check (result_color in ('green','red','black')),
  total_stake bigint not null check (total_stake > 0),
  total_payout bigint not null default 0 check (total_payout >= 0),
  balance_after bigint not null check (balance_after >= 0),
  created_at timestamptz not null default now()
);
create table if not exists public.roulette_bets (
  id uuid primary key default gen_random_uuid(),
  round_id uuid not null references public.roulette_rounds(id) on delete cascade,
  user_id uuid not null references public.profiles(id) on delete restrict,
  bet_type text not null,
  selection jsonb not null,
  stake bigint not null check (stake > 0),
  payout bigint not null default 0 check (payout >= 0),
  created_at timestamptz not null default now()
);
create index if not exists roulette_rounds_user_created_idx on public.roulette_rounds(user_id, created_at desc);
create index if not exists roulette_bets_round_idx on public.roulette_bets(round_id);
alter table public.roulette_rounds enable row level security;
alter table public.roulette_bets enable row level security;
revoke all on public.roulette_rounds, public.roulette_bets from anon, authenticated;
grant select on public.roulette_rounds, public.roulette_bets to service_role;

alter table public.transactions drop constraint if exists transactions_type_check;
alter table public.transactions add constraint transactions_type_check check (
  type = any (array[
    'deposit','withdrawal','bet','bet_placed','bet_won','bet_lost','refund','admin_adjustment',
    'slice_reward','luna_purchase','luna_gift','luna_loan','luna_loan_repayment','luna_food',
    'bank_card_purchase','bank_loan_default','luna_daily_reward','luna_lavka_order','luna_status_penalty',
    'poker_buyin','poker_cashout','poker_payout','durak_buyin','durak_cashout','durak_payout',
    'roulette_bet','roulette_payout'
  ])
);

create or replace function public.roulette_play(
  p_user_id uuid,
  p_bets jsonb,
  p_idempotency_key uuid
) returns table (
  round_id uuid,
  result_number integer,
  result_color text,
  total_stake bigint,
  total_payout bigint,
  balance_after bigint,
  created_at timestamptz
)
language plpgsql
security definer
set search_path = public, extensions, pg_temp
as $$
declare
  v_round_id uuid;
  v_number integer;
  v_color text;
  v_balance bigint;
  v_total_stake bigint := 0;
  v_total_payout bigint := 0;
  v_bet jsonb;
  v_type text;
  v_selection jsonb;
  v_stake bigint;
  v_odds integer;
  v_hit boolean;
  v_payout bigint;
  v_raw bigint;
  v_bytes bytea;
begin
  if p_user_id is null or p_idempotency_key is null then raise exception 'Некорректный запрос'; end if;
  if jsonb_typeof(p_bets) <> 'array' or jsonb_array_length(p_bets) < 1 or jsonb_array_length(p_bets) > 100 then
    raise exception 'На столе должно быть от 1 до 100 ставок';
  end if;

  select r.id into v_round_id from public.roulette_rounds r where r.idempotency_key = p_idempotency_key;
  if v_round_id is not null then
    return query select r.id,r.result_number,r.result_color,r.total_stake,r.total_payout,r.balance_after,r.created_at
      from public.roulette_rounds r where r.id = v_round_id and r.user_id = p_user_id;
    if not found then raise exception 'Ключ раунда уже использован'; end if;
    return;
  end if;

  for v_bet in select value from jsonb_array_elements(p_bets) loop
    v_type := v_bet->>'type';
    v_selection := v_bet->'selection';
    if v_type is null or v_type not in ('straight','split','street','corner','sixline','dozen','column','red','black','even','odd','low','high') then
      raise exception 'Неизвестный тип ставки';
    end if;
    if jsonb_typeof(v_bet->'stake') is distinct from 'number' or (v_bet->>'stake')::numeric <> trunc((v_bet->>'stake')::numeric) then raise exception 'Некорректная ставка'; end if;
    v_stake := (v_bet->>'stake')::bigint;
    if v_stake < 1 or v_stake > 1000000 then raise exception 'Ставка должна быть от 1 до 1 000 000'; end if;
    if v_type in ('straight','split','street','corner','sixline') then
      if jsonb_typeof(v_selection) is distinct from 'array' then raise exception 'Некорректный выбор чисел'; end if;
      if jsonb_array_length(v_selection) <> (case v_type when 'straight' then 1 when 'split' then 2 when 'street' then 3 when 'corner' then 4 else 6 end) then
        raise exception 'Некорректное количество чисел для ставки';
      end if;
      if exists(select 1 from jsonb_array_elements(v_selection) as t(value) where jsonb_typeof(t.value) is distinct from 'number' or (t.value #>> '{}')::integer < 0 or (t.value #>> '{}')::integer > 36) then raise exception 'Число должно быть от 0 до 36'; end if;
      if (select count(distinct value::integer) from jsonb_array_elements_text(v_selection) as t(value)) <> jsonb_array_length(v_selection) then
        raise exception 'В комбинации не должно быть повторяющихся чисел';
      end if;
      if v_type = 'split' then
        if exists(select 1 from jsonb_array_elements_text(v_selection) as t(value) where value::integer = 0) then raise exception 'Для split выбери два соседних числа от 1 до 36'; end if;
        if not (
          abs((v_selection->>0)::integer-(v_selection->>1)::integer)=3 or
          (abs((v_selection->>0)::integer-(v_selection->>1)::integer)=1 and
           floor(((least((v_selection->>0)::integer,(v_selection->>1)::integer)-1)::numeric)/3)=floor(((greatest((v_selection->>0)::integer,(v_selection->>1)::integer)-1)::numeric)/3))
        ) then raise exception 'Split должен покрывать два соседних числа'; end if;
      elsif v_type = 'street' then
        if (select max(value::integer)-min(value::integer) from jsonb_array_elements_text(v_selection) as t(value)) <> 2 or
           (select min(value::integer) from jsonb_array_elements_text(v_selection) as t(value)) % 3 <> 1 then raise exception 'Street должен покрывать один ряд из трёх чисел'; end if;
      elsif v_type = 'corner' then
        if not exists(
          select 1 from generate_series(1,32) as s(n)
          where s.n % 3 = 1 and
            v_selection @> jsonb_build_array(s.n) and v_selection @> jsonb_build_array(s.n+1) and
            v_selection @> jsonb_build_array(s.n+3) and v_selection @> jsonb_build_array(s.n+4)
        ) then raise exception 'Corner должен покрывать четыре числа в квадрате'; end if;
      elsif v_type = 'sixline' then
        if not exists(
          select 1 from generate_series(1,31) as s(n)
          where s.n % 3 = 1 and
            v_selection @> jsonb_build_array(s.n) and v_selection @> jsonb_build_array(s.n+1) and
            v_selection @> jsonb_build_array(s.n+2) and v_selection @> jsonb_build_array(s.n+3) and
            v_selection @> jsonb_build_array(s.n+4) and v_selection @> jsonb_build_array(s.n+5)
        ) then raise exception 'Six Line должен покрывать шесть чисел в двух соседних рядах'; end if;
      end if;
    elsif v_type in ('dozen','column') then
      if jsonb_typeof(v_selection) is distinct from 'number' or (v_selection::text)::integer not between 1 and 3 then raise exception 'Выбери дюжину или колонку от 1 до 3'; end if;
    elsif jsonb_typeof(v_selection) is distinct from 'string' or v_selection #>> '{}' <> v_type then
      raise exception 'Некорректная внешняя ставка';
    end if;
    v_total_stake := v_total_stake + v_stake;
  end loop;

  select b.balance into v_balance from public.balances b where b.user_id = p_user_id for update;
  if not found then raise exception 'Баланс игрока не найден'; end if;
  if v_balance < v_total_stake then raise exception 'Недостаточно средств на общем балансе КАЮК BET'; end if;

  -- Uniform cryptographic draw: reject the small modulo-bias tail of uint32.
  loop
    v_bytes := extensions.gen_random_bytes(4);
    v_raw := (
      get_byte(v_bytes,0)::bigint * 16777216 +
      get_byte(v_bytes,1)::bigint * 65536 +
      get_byte(v_bytes,2)::bigint * 256 +
      get_byte(v_bytes,3)::bigint
    );
    exit when v_raw < 4294960000;
  end loop;
  v_number := (v_raw % 37)::integer;
  v_color := case when v_number = 0 then 'green'
                  when v_number in (1,3,5,7,9,12,14,16,18,19,21,23,25,27,30,32,34,36) then 'red'
                  else 'black' end;

  v_round_id := gen_random_uuid();
  for v_bet in select value from jsonb_array_elements(p_bets) loop
    v_type := v_bet->>'type'; v_selection := v_bet->'selection'; v_stake := (v_bet->>'stake')::bigint;
    v_hit := false;
    v_odds := case v_type when 'straight' then 35 when 'split' then 17 when 'street' then 11
      when 'corner' then 8 when 'sixline' then 5 when 'dozen' then 2 when 'column' then 2 else 1 end;
    if v_type in ('straight','split','street','corner','sixline') then
      v_hit := v_selection @> jsonb_build_array(v_number);
    elsif v_type = 'dozen' then
      v_hit := v_number between (((v_selection::text)::integer - 1) * 12 + 1) and ((v_selection::text)::integer * 12);
    elsif v_type = 'column' then
      v_hit := v_number > 0 and (case when v_number % 3 = 1 then 1 when v_number % 3 = 2 then 2 else 3 end) = (v_selection::text)::integer;
    elsif v_type = 'red' then v_hit := v_color = 'red';
    elsif v_type = 'black' then v_hit := v_color = 'black';
    elsif v_type = 'even' then v_hit := v_number > 0 and v_number % 2 = 0;
    elsif v_type = 'odd' then v_hit := v_number > 0 and v_number % 2 = 1;
    elsif v_type = 'low' then v_hit := v_number between 1 and 18;
    elsif v_type = 'high' then v_hit := v_number between 19 and 36;
    end if;
    v_payout := case when v_hit then v_stake * (v_odds + 1) else 0 end;
    v_total_payout := v_total_payout + v_payout;
    insert into public.roulette_bets(round_id,user_id,bet_type,selection,stake,payout)
      values(v_round_id,p_user_id,v_type,v_selection,v_stake,v_payout);
  end loop;

  v_balance := v_balance - v_total_stake + v_total_payout;
  update public.balances set balance = v_balance, updated_at = now() where user_id = p_user_id;
  insert into public.roulette_rounds(id,user_id,idempotency_key,result_number,result_color,total_stake,total_payout,balance_after)
    values(v_round_id,p_user_id,p_idempotency_key,v_number,v_color,v_total_stake,v_total_payout,v_balance);
  insert into public.transactions(user_id,amount,type,note)
    values(p_user_id,-v_total_stake,'roulette_bet','Европейская рулетка · ставка раунда '||v_round_id::text);
  if v_total_payout > 0 then
    insert into public.transactions(user_id,amount,type,note)
      values(p_user_id,v_total_payout,'roulette_payout','Европейская рулетка · выплата за число '||v_number::text);
  end if;
  return query select r.id,r.result_number,r.result_color,r.total_stake,r.total_payout,r.balance_after,r.created_at
    from public.roulette_rounds r where r.id = v_round_id;
end;
$$;

revoke all on function public.roulette_play(uuid,jsonb,uuid) from public, anon, authenticated;
grant execute on function public.roulette_play(uuid,jsonb,uuid) to service_role;
