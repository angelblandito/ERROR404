<?php
declare(strict_types=1);

namespace Apicore\Middlewares;

use Apicore\Core\Logger;
use Apicore\Core\Request;
use Apicore\Core\Response;
use Apicore\Services\IdempotencyStore;
use Closure;
use Throwable;

/**
 * Idempotency-Key: a retried POST gets the saved answer instead of running twice.
 *
 * Layer: middlewares (cross-cutting). Innermost layer, after AuthMiddleware,
 * because the key belongs to the account of the token. Only the routes in
 * PROTECTED_ROUTES are covered (a purchase or a stock transfer must never
 * happen twice). The header is optional: without it the route works as before.
 *
 *   - First request with a key: reserved, executed, answer saved (2xx and 4xx).
 *   - Same key and same body again: saved answer + header Idempotent-Replayed: true.
 *   - Same key while the first one is still running: 409.
 *   - Same key with another body: 422.
 *   - 5xx or exception: the key is released so the client may retry.
 */
final class IdempotencyMiddleware extends Middleware
{
    public const PROTECTED_ROUTES = ['/orders/checkout', '/distributed/2pc/transfer'];
    private const KEY_PATTERN = '/^[A-Za-z0-9_\-]{8,100}$/';

    public function __construct(private ?IdempotencyStore $store = null)
    {
    }

    public function handle(Request $request, Closure $next): Response
    {
        $key = trim((string) ($request->headers['idempotency-key'] ?? ''));
        if ($request->method !== 'POST' || $key === '' || !in_array($request->path, self::PROTECTED_ROUTES, true)) {
            return $next($request);
        }
        if (!preg_match(self::KEY_PATTERN, $key)) {
            return Response::error(400, 'Idempotency-Key inválida: usa de 8 a 100 letras, números, guiones o guiones bajos.');
        }
        $customer = (int) ($request->user['id_customer'] ?? 0);
        if ($customer <= 0) {
            return $next($request); // AuthMiddleware already rejects anonymous calls to these routes
        }

        $store = $this->store ??= new IdempotencyStore();
        $hash = hash('sha256', $request->method . ' ' . $request->path . "\n" . $request->body());

        $saved = $store->find($customer, $key);
        if ($saved === null && !$store->reserve($customer, $key, $hash)) {
            $saved = $store->find($customer, $key); // lost the race against a parallel retry
            if ($saved === null) {
                // The other request was released meanwhile: never run unprotected
                return Response::error(409, 'Esta petición todavía se está procesando. Espera un momento y consulta tus pedidos.');
            }
        }
        if ($saved !== null) {
            return self::fromSaved($saved, $hash);
        }

        try {
            $response = $next($request);
        } catch (Throwable $error) {
            $store->release($customer, $key);
            throw $error;
        }
        if ($response->status >= 500) {
            $store->release($customer, $key);
            return $response;
        }
        try {
            $store->complete($customer, $key, $response->status, (string) json_encode($response->payload, JSON_INVALID_UTF8_SUBSTITUTE));
        } catch (Throwable $error) {
            // The order already exists: do not fail the purchase because the copy of the answer was not saved
            Logger::exception('Idempotency: no se guardó la respuesta: ' . $error->getMessage());
        }
        return $response;
    }

    /** @param array{request_hash: string, status: ?int, response_body: ?string} $saved */
    private static function fromSaved(array $saved, string $hash): Response
    {
        if (!hash_equals($saved['request_hash'], $hash)) {
            return Response::error(422, 'Esta Idempotency-Key ya se usó con otros datos. Genera una clave nueva.');
        }
        if ($saved['status'] === null) {
            return Response::error(409, 'Esta petición todavía se está procesando. Espera un momento y consulta tus pedidos.');
        }
        return new Response(
            $saved['status'],
            json_decode((string) $saved['response_body'], true),
            ['Idempotent-Replayed' => 'true'],
        );
    }
}
