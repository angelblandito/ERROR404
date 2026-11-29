<?php
declare(strict_types=1);

namespace Apicore\Tests;

use Apicore\Core\Request;
use Apicore\Core\Response;
use Apicore\Middlewares\IdempotencyMiddleware;
use Apicore\Services\IdempotencyStore;
use RuntimeException;

/** In-memory store: same contract as dbo.idempotency_keys, without SQL Server. */
class MemoryIdempotencyStore extends IdempotencyStore
{
    /** @var array<string, array{request_hash: string, status: ?int, response_body: ?string}> */
    public array $rows = [];

    public function find(int $customer, string $key): ?array
    {
        return $this->rows["$customer|$key"] ?? null;
    }

    public function reserve(int $customer, string $key, string $hash): bool
    {
        if (isset($this->rows["$customer|$key"])) {
            return false;
        }
        $this->rows["$customer|$key"] = ['request_hash' => $hash, 'status' => null, 'response_body' => null];
        return true;
    }

    public function complete(int $customer, string $key, int $status, string $body): void
    {
        $this->rows["$customer|$key"]['status'] = $status;
        $this->rows["$customer|$key"]['response_body'] = $body;
    }

    public function release(int $customer, string $key): void
    {
        unset($this->rows["$customer|$key"]);
    }
}

/** Idempotency-Key on /orders/checkout and /distributed/2pc/transfer. */
final class IdempotencyTest extends TestCase
{
    private function request(string $path, string $body, ?string $key, int $customer = 7): Request
    {
        $headers = $key === null ? [] : ['idempotency-key' => $key];
        $request = new Request('POST', $path, [], $headers, '127.0.0.1', static fn (): string => $body);
        $request->user = ['id_customer' => $customer];
        return $request;
    }

    /** Endpoint that counts how many times it really ran. */
    private function counter(int &$runs, int $status = 201): \Closure
    {
        return static function () use (&$runs, $status): Response {
            $runs++;
            return Response::ok(['id_order' => 100 + $runs], $status);
        };
    }

    public function testRetryWithSameKeyRunsOnce(): void
    {
        $runs = 0;
        $mw = new IdempotencyMiddleware(new MemoryIdempotencyStore());
        $first = $mw->handle($this->request('/orders/checkout', '{"a":1}', 'compra-12345'), $this->counter($runs));
        $second = $mw->handle($this->request('/orders/checkout', '{"a":1}', 'compra-12345'), $this->counter($runs));
        $this->assertSame(1, $runs);
        $this->assertSame(201, $second->status);
        $this->assertSame($first->payload, $second->payload);
        $this->assertSame('true', $second->headers['Idempotent-Replayed']);
    }

    public function testSameKeyOtherBodyIs422(): void
    {
        $runs = 0;
        $mw = new IdempotencyMiddleware(new MemoryIdempotencyStore());
        $mw->handle($this->request('/orders/checkout', '{"a":1}', 'compra-12345'), $this->counter($runs));
        $response = $mw->handle($this->request('/orders/checkout', '{"a":2}', 'compra-12345'), $this->counter($runs));
        $this->assertSame(422, $response->status);
        $this->assertSame(1, $runs);
    }

    public function testKeyInProgressIs409(): void
    {
        $store = new MemoryIdempotencyStore();
        $store->reserve(7, 'compra-12345', hash('sha256', "POST /orders/checkout\n{}"));
        $runs = 0;
        $response = (new IdempotencyMiddleware($store))->handle($this->request('/orders/checkout', '{}', 'compra-12345'), $this->counter($runs));
        $this->assertSame(409, $response->status);
        $this->assertSame(0, $runs);
    }

    public function testKeysAreScopedPerAccount(): void
    {
        $runs = 0;
        $mw = new IdempotencyMiddleware(new MemoryIdempotencyStore());
        $mw->handle($this->request('/orders/checkout', '{}', 'compra-12345', 7), $this->counter($runs));
        $mw->handle($this->request('/orders/checkout', '{}', 'compra-12345', 8), $this->counter($runs));
        $this->assertSame(2, $runs);
    }

    public function testServerErrorReleasesTheKey(): void
    {
        $store = new MemoryIdempotencyStore();
        $mw = new IdempotencyMiddleware($store);
        $runs = 0;
        $mw->handle($this->request('/distributed/2pc/transfer', '{}', 'tpc-abcdefgh'), $this->counter($runs, 503));
        $this->assertSame([], $store->rows);
        $mw->handle($this->request('/distributed/2pc/transfer', '{}', 'tpc-abcdefgh'), $this->counter($runs));
        $this->assertSame(2, $runs);
    }

    public function testExceptionReleasesTheKey(): void
    {
        $store = new MemoryIdempotencyStore();
        $failed = false;
        try {
            (new IdempotencyMiddleware($store))->handle(
                $this->request('/orders/checkout', '{}', 'compra-12345'),
                static fn (): Response => throw new RuntimeException('boom'),
            );
        } catch (RuntimeException) {
            $failed = true;
        }
        $this->assertTrue($failed);
        $this->assertSame([], $store->rows);
    }

    public function testClientErrorIsAlsoReplayed(): void
    {
        $runs = 0;
        $mw = new IdempotencyMiddleware(new MemoryIdempotencyStore());
        $mw->handle($this->request('/orders/checkout', '{}', 'compra-12345'), $this->counter($runs, 400));
        $second = $mw->handle($this->request('/orders/checkout', '{}', 'compra-12345'), $this->counter($runs));
        $this->assertSame(1, $runs);
        $this->assertSame(400, $second->status);
    }

    public function testWithoutKeyOrOtherRouteNothingChanges(): void
    {
        $store = new MemoryIdempotencyStore();
        $mw = new IdempotencyMiddleware($store);
        $runs = 0;
        $mw->handle($this->request('/orders/checkout', '{}', null), $this->counter($runs));
        $mw->handle($this->request('/orders/checkout', '{}', null), $this->counter($runs));
        $mw->handle($this->request('/customer', '{}', 'compra-12345'), $this->counter($runs));
        $mw->handle($this->request('/customer', '{}', 'compra-12345'), $this->counter($runs));
        $this->assertSame(4, $runs);
        $this->assertSame([], $store->rows);
    }

    public function testFailingSaveDoesNotFailThePurchase(): void
    {
        $store = new class extends MemoryIdempotencyStore {
            public function complete(int $customer, string $key, int $status, string $body): void
            {
                throw new RuntimeException('sin conexión al guardar');
            }
        };
        $runs = 0;
        $response = (new IdempotencyMiddleware($store))
            ->handle($this->request('/orders/checkout', '{}', 'compra-12345'), $this->counter($runs));
        $this->assertSame(201, $response->status);
        $this->assertSame(1, $runs);
    }

    public function testLostRaceNeverRunsUnprotected(): void
    {
        $store = new class extends MemoryIdempotencyStore {
            public function find(int $customer, string $key): ?array
            {
                return null; // the other request vanished before we could read it
            }

            public function reserve(int $customer, string $key, string $hash): bool
            {
                return false; // someone else holds the key
            }
        };
        $runs = 0;
        $response = (new IdempotencyMiddleware($store))
            ->handle($this->request('/orders/checkout', '{}', 'compra-12345'), $this->counter($runs));
        $this->assertSame(409, $response->status);
        $this->assertSame(0, $runs);
    }

    public function testInvalidKeyIs400(): void
    {
        $runs = 0;
        $response = (new IdempotencyMiddleware(new MemoryIdempotencyStore()))
            ->handle($this->request('/orders/checkout', '{}', 'corta'), $this->counter($runs));
        $this->assertSame(400, $response->status);
        $this->assertSame(0, $runs);
    }
}
