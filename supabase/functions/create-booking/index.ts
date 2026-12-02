// ============================================================================
// POST /functions/v1/create-booking
//
// Единственный публичный вход для создания заявки.
// Клиент присылает только данные формы; доступность, рабочие часы,
// дубликаты и число кабин проверяются в базе (public.create_booking).
//
// Секреты (SUPABASE_SERVICE_ROLE_KEY) живут только в окружении функции.
// ============================================================================

import { createClient } from 'npm:@supabase/supabase-js@2';
import { isOriginAllowed, json, preflight } from '../_shared/cors.ts';

const SERVICES: Record<string, number> = {
  sunbed_60: 60,
  sunbed_120: 120,
};

const MAX_BODY_BYTES = 4096;

type ErrorInfo = { status: number; message: string };

// Коды ошибок приходят из SQL-функции (raise exception 'code').
const ERRORS: Record<string, ErrorInfo> = {
  invalid_name: { status: 400, message: 'Укажите имя: от 2 до 60 символов.' },
  invalid_phone: { status: 400, message: 'Проверьте номер телефона.' },
  invalid_service: { status: 400, message: 'Выберите услугу.' },
  invalid_duration: { status: 400, message: 'Некорректная длительность услуги.' },
  invalid_date: { status: 400, message: 'Выберите дату.' },
  invalid_time: { status: 400, message: 'Выберите время.' },
  invalid_data: { status: 400, message: 'Проверьте введённые данные.' },
  past_date: { status: 422, message: 'Это время уже прошло — выберите другое.' },
  too_far: { status: 422, message: 'Запись открыта на 90 дней вперёд.' },
  outside_hours: { status: 422, message: 'Мы работаем ежедневно с 10:00 до 20:00.' },
  slot_taken: { status: 409, message: 'Это время только что заняли. Выберите другое.' },
  duplicate: { status: 409, message: 'Заявка на это время уже отправлена.' },
  rate_limited: { status: 429, message: 'Слишком много заявок. Попробуйте позже или позвоните нам.' },
};

const GENERIC_ERROR: ErrorInfo = {
  status: 500,
  message: 'Не удалось создать заявку. Попробуйте ещё раз или позвоните.',
};

function fail(code: string, origin: string | null): Response {
  const info = Object.hasOwn(ERRORS, code) ? ERRORS[code] : GENERIC_ERROR;
  return json({ ok: false, error: code, message: info.message }, info.status, origin);
}

function isRecord(value: unknown): value is Record<string, unknown> {
  return typeof value === 'object' && value !== null && !Array.isArray(value);
}

function text(value: unknown): string {
  return typeof value === 'string' ? value : '';
}

function normalizePhone(raw: string): string {
  const digits = raw.replace(/\D/g, '');
  if (digits.length === 11 && (digits.startsWith('7') || digits.startsWith('8'))) {
    return `+7${digits.slice(1)}`;
  }
  if (digits.length === 10) return `+7${digits}`;
  return digits ? `+${digits}` : '';
}

function isIsoDate(value: string): boolean {
  if (!/^\d{4}-\d{2}-\d{2}$/.test(value)) return false;
  const date = new Date(`${value}T00:00:00Z`);
  return !Number.isNaN(date.getTime()) && date.toISOString().slice(0, 10) === value;
}

function isSlotTime(value: string): boolean {
  return /^([01]\d|2[0-3]):(00|30)$/.test(value);
}

Deno.serve(async (req: Request): Promise<Response> => {
  const origin = req.headers.get('origin');

  if (req.method === 'OPTIONS') return preflight(origin);

  // CORS: браузерный источник должен быть в ALLOWED_ORIGINS.
  // Если переменная не задана — браузерные запросы запрещены.
  if (origin && !isOriginAllowed(origin)) {
    return json({ ok: false, error: 'forbidden_origin' }, 403, origin);
  }

  if (req.method !== 'POST') {
    return json({ ok: false, error: 'method_not_allowed' }, 405, origin);
  }

  let raw: string;
  try {
    raw = await req.text();
  } catch {
    return json({ ok: false, error: 'invalid_body' }, 400, origin);
  }

  if (new TextEncoder().encode(raw).length > MAX_BODY_BYTES) {
    return json({ ok: false, error: 'payload_too_large' }, 413, origin);
  }

  let payload: unknown;
  try {
    payload = JSON.parse(raw);
  } catch {
    return json({ ok: false, error: 'invalid_json' }, 400, origin);
  }

  if (!isRecord(payload)) {
    return json({ ok: false, error: 'invalid_json' }, 400, origin);
  }

  // Ловушка для ботов: поле скрыто в форме, человек его не заполняет.
  if (text(payload.hp).trim() !== '') {
    return json({ ok: true }, 200, origin);
  }

  const clientName = text(payload.client_name).replace(/\s+/g, ' ').trim();
  if (clientName.length < 2 || clientName.length > 60) return fail('invalid_name', origin);
  if (/[\u0000-\u001f\u007f]/.test(clientName)) return fail('invalid_name', origin);

  const phone = normalizePhone(text(payload.phone));
  if (!/^\+[1-9]\d{9,14}$/.test(phone)) return fail('invalid_phone', origin);

  const service = text(payload.service).trim();
  // Object.hasOwn, а не `in`: `in` пропускает ключи прототипа
  // (toString, constructor, __proto__) и превращает 400 в 500.
  if (!Object.hasOwn(SERVICES, service)) return fail('invalid_service', origin);

  // Длительность не берём на веру: она определяется услугой.
  const duration = SERVICES[service];
  if (payload.duration_minutes !== undefined && payload.duration_minutes !== duration) {
    return fail('invalid_duration', origin);
  }

  const bookingDate = text(payload.booking_date).trim();
  if (!isIsoDate(bookingDate)) return fail('invalid_date', origin);

  const bookingTime = text(payload.booking_time).trim();
  if (!isSlotTime(bookingTime)) return fail('invalid_time', origin);

  const supabaseUrl = Deno.env.get('SUPABASE_URL');
  const serviceKey = Deno.env.get('SUPABASE_SERVICE_ROLE_KEY');

  if (!supabaseUrl || !serviceKey) {
    console.error('[create-booking] missing server env');
    return json({ ok: false, error: 'server_error', message: GENERIC_ERROR.message }, 500, origin);
  }

  const supabase = createClient(supabaseUrl, serviceKey, {
    auth: { persistSession: false, autoRefreshToken: false },
  });

  let result: {
    data: Record<string, unknown> | null;
    error: { message?: string; code?: string } | null;
  } | null = null;

  try {
    result = await supabase.rpc('create_booking', {
      p_client_name: clientName,
      p_phone: phone,
      p_service: service,
      p_booking_date: bookingDate,
      p_booking_time: bookingTime,
      p_duration_minutes: duration,
    });
  } catch (err) {
    // Сетевая ошибка: клиенту — структурированный JSON, в лог — только тип.
    console.error('[create-booking] rpc transport error:', err instanceof Error ? err.name : 'unknown');
    return json({ ok: false, error: 'server_error', message: GENERIC_ERROR.message }, 500, origin);
  }

  const { data, error } = result;

  if (error) {
    const code = (error.message ?? '').trim();

    if (Object.hasOwn(ERRORS, code)) return fail(code, origin);

    // Только безопасный код: текст ошибки может содержать данные запроса.
    console.error('[create-booking] db error code:', error.code ?? 'unknown');
    return json({ ok: false, error: 'server_error', message: GENERIC_ERROR.message }, 500, origin);
  }

  if (!data) {
    console.error('[create-booking] empty result');
    return json({ ok: false, error: 'server_error', message: GENERIC_ERROR.message }, 500, origin);
  }

  // Возвращаем только служебные поля — без имени и телефона.
  return json(
    {
      ok: true,
      booking: {
        id: data.id,
        status: data.status,
        booking_date: data.booking_date,
        booking_time: data.booking_time,
        duration_minutes: data.duration_minutes,
      },
    },
    201,
    origin,
  );
});
