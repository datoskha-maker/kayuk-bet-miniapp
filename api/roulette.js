import { createClient } from '@supabase/supabase-js';
import { verifyTelegramInitData } from './_lib/telegram.js';

const send = (res, status, body) => res.status(status).json(body);

export default async function handler(req, res) {
  res.setHeader('Cache-Control', 'no-store');
  const { TELEGRAM_BOT_TOKEN: botToken, SUPABASE_URL: url, SUPABASE_SERVICE_ROLE_KEY: key } = process.env;
  if (!botToken || !url || !key) return send(res, 500, { error: 'Server configuration missing' });
  const telegramUser = verifyTelegramInitData(req.headers['x-telegram-init-data'], botToken);
  if (!telegramUser?.id) return send(res, 401, { error: 'Telegram authentication failed. Reopen the Mini App.' });
  const supabase = createClient(url, key, { auth: { persistSession: false } });
  const { data: profile, error: profileError } = await supabase.from('profiles')
    .select('id,telegram_id,username,display_name').eq('telegram_id', telegramUser.id).maybeSingle();
  if (profileError) return send(res, 500, { error: 'Не удалось загрузить профиль игрока' });
  if (!profile) return send(res, 404, { error: 'Профиль не найден. Сначала открой КАЮК BET.' });

  if (req.method === 'GET') {
    const [{ data: wallet, error: walletError }, { data: rounds, error: roundsError }] = await Promise.all([
      supabase.from('balances').select('balance').eq('user_id', profile.id).maybeSingle(),
      supabase.from('roulette_rounds').select('id,result_number,result_color,total_stake,total_payout,created_at')
        .eq('user_id', profile.id).order('created_at', { ascending: false }).limit(12)
    ]);
    if (walletError || roundsError) return send(res, 500, { error: 'Не удалось загрузить баланс или историю рулетки' });
    return send(res, 200, { balance: Number(wallet?.balance || 0), rounds: rounds || [], player: profile.display_name || profile.username || 'Игрок' });
  }
  if (req.method !== 'POST') { res.setHeader('Allow', 'GET, POST'); return send(res, 405, { error: 'Method not allowed' }); }
  let body = req.body;
  if (typeof body === 'string') { try { body = JSON.parse(body); } catch { body = null; } }
  if (!body || typeof body !== 'object' || !Array.isArray(body.bets)) return send(res, 400, { error: 'Некорректный купон ставок' });
  const idempotencyKey = String(body.idempotency_key || '');
  if (!/^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/i.test(idempotencyKey)) {
    return send(res, 400, { error: 'Не удалось проверить уникальность раунда. Повтори попытку.' });
  }
  if (body.bets.length < 1 || body.bets.length > 100) return send(res, 400, { error: 'На столе должно быть от 1 до 100 ставок' });
  for (const bet of body.bets) {
    if (!bet || typeof bet !== 'object' || !['straight','split','street','corner','sixline','dozen','column','red','black','even','odd','low','high'].includes(bet.type)) {
      return send(res, 400, { error: 'В купоне есть неизвестный тип ставки' });
    }
    if (!Number.isSafeInteger(bet.stake) || bet.stake < 1 || bet.stake > 1000000) return send(res, 400, { error: 'Проверь номинал фишек' });
  }
  const { data, error } = await supabase.rpc('roulette_play', {
    p_user_id: profile.id, p_bets: body.bets, p_idempotency_key: idempotencyKey
  });
  if (error) {
    console.warn('[roulette]', error.code, error.message);
    const msg = String(error.message || '');
    const status = /недостаточно средств|ставка|ставок|баланс|выбран/i.test(msg) ? 409 : 500;
    return send(res, status, { error: msg || 'Не удалось завершить раунд рулетки' });
  }
  const round = Array.isArray(data) ? data[0] : data;
  return send(res, 200, { ok: true, round, balance: Number(round?.balance_after ?? 0) });
}
