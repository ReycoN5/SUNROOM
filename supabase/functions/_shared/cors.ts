// Общие CORS-правила для Edge Functions Sunroom.
//
// ALLOWED_ORIGINS — список разрешённых источников через запятую.
// Если переменная не задана, браузерные запросы запрещены (deny by default):
// никакого автоматического «разрешить все» в продакшене.
//
// Запросы без заголовка Origin (curl, сервер-сервер) не являются CORS
// и не блокируются — их обрабатывает валидация функции.

const ALLOWED_HEADERS = 'authorization, x-client-info, apikey, content-type';

function configuredOrigins(): string[] {
  return (Deno.env.get('ALLOWED_ORIGINS') ?? '')
    .split(',')
    .map((value) => value.trim())
    .filter(Boolean);
}

export function isOriginAllowed(origin: string): boolean {
  return configuredOrigins().includes(origin);
}

export function corsHeaders(origin: string | null): Record<string, string> {
  const headers: Record<string, string> = {
    'Access-Control-Allow-Methods': 'POST, OPTIONS',
    'Access-Control-Allow-Headers': ALLOWED_HEADERS,
    'Access-Control-Max-Age': '86400',
    'Vary': 'Origin',
  };

  if (origin && isOriginAllowed(origin)) {
    headers['Access-Control-Allow-Origin'] = origin;
  }

  return headers;
}

export function json(body: unknown, status: number, origin: string | null): Response {
  return new Response(JSON.stringify(body), {
    status,
    headers: {
      ...corsHeaders(origin),
      'Content-Type': 'application/json; charset=utf-8',
      'Cache-Control': 'no-store',
    },
  });
}

export function preflight(origin: string | null): Response {
  return new Response(null, { status: 204, headers: corsHeaders(origin) });
}
