<?php
declare(strict_types=1);

namespace Apicore\Routers;

use Apicore\Controllers\DistributedController;
use Apicore\Core\Response;
use Apicore\Core\Router;

/**
 * Routes: distributed database: nodes, fragments, replication, sync, the Azure mirror and the
 * distributed transactions (transfer, transaction log, global checkpoint, explicit 2PC with
 * recovery, serializability, timestamps, optimistic control, wait-for graph, quorum). Administrador only.
 * Layer: routers. It only registers routes; the logic lives in DistributedController and the services.
 */
final class DistributedRouter
{
    public static function register(Router $router): void
    {
        $router->addRoute(
            'GET',
            '/nodes',
            DistributedController::class,
            static fn (DistributedController $c, array $p, string $body): Response => Response::ok($c->nodes(), headers: $c->responseHeaders),
        );
        $router->addRoute(
            'GET',
            '/distributed/inventory',
            DistributedController::class,
            static fn (DistributedController $c, array $p, string $body): Response => Response::ok($c->inventory(), headers: $c->responseHeaders),
        );
        $router->addRoute(
            'GET',
            '/distributed/orders',
            DistributedController::class,
            static fn (DistributedController $c, array $p, string $body): Response => Response::ok($c->orders(), headers: $c->responseHeaders),
        );
        $router->addRoute(
            'GET',
            '/distributed/customers',
            DistributedController::class,
            static fn (DistributedController $c, array $p, string $body): Response => Response::ok($c->customers(), headers: $c->responseHeaders),
        );
        $router->addRoute(
            'GET',
            '/distributed/fragments',
            DistributedController::class,
            static fn (DistributedController $c, array $p, string $body): Response => Response::ok($c->fragments(), headers: $c->responseHeaders),
        );
        $router->addRoute(
            'GET',
            '/replication/status',
            DistributedController::class,
            static fn (DistributedController $c, array $p, string $body): Response => Response::ok($c->replication(), headers: $c->responseHeaders),
        );
        $router->addRoute(
            'POST',
            '/distributed/sync',
            DistributedController::class,
            static fn (DistributedController $c, array $p, string $body): Response => Response::ok($c->sync(), headers: $c->responseHeaders),
        );
        $router->addRoute(
            'POST',
            '/distributed/transfer',
            DistributedController::class,
            static fn (DistributedController $c, array $p, string $body): Response => Response::ok($c->transfer($body), headers: $c->responseHeaders),
        );
        $router->addRoute(
            'GET',
            '/distributed/transactions',
            DistributedController::class,
            static fn (DistributedController $c, array $p, string $body): Response => Response::ok($c->transactions(), headers: $c->responseHeaders),
        );
        $router->addRoute(
            'POST',
            '/distributed/checkpoint',
            DistributedController::class,
            static fn (DistributedController $c, array $p, string $body): Response => Response::ok($c->checkpoint(), headers: $c->responseHeaders),
        );
        $router->addRoute(
            'POST',
            '/distributed/serializability',
            DistributedController::class,
            static fn (DistributedController $c, array $p, string $body): Response => Response::ok($c->serializability($body), headers: $c->responseHeaders),
        );
        $router->addRoute(
            'POST',
            '/distributed/timestamps',
            DistributedController::class,
            static fn (DistributedController $c, array $p, string $body): Response => Response::ok($c->timestamps($body), headers: $c->responseHeaders),
        );
        $router->addRoute(
            'GET',
            '/distributed/wait-for',
            DistributedController::class,
            static fn (DistributedController $c, array $p, string $body): Response => Response::ok($c->waitFor(), headers: $c->responseHeaders),
        );
        $router->addRoute(
            'GET',
            '/distributed/occ',
            DistributedController::class,
            static fn (DistributedController $c, array $p, string $body): Response => Response::ok($c->occRead(), headers: $c->responseHeaders),
        );
        $router->addRoute(
            'POST',
            '/distributed/occ',
            DistributedController::class,
            static fn (DistributedController $c, array $p, string $body): Response => Response::ok($c->occAdjust($body), headers: $c->responseHeaders),
        );
        $router->addRoute(
            'GET',
            '/distributed/quorum',
            DistributedController::class,
            static fn (DistributedController $c, array $p, string $body): Response => Response::ok($c->quorum(), headers: $c->responseHeaders),
        );
        $router->addRoute(
            'POST',
            '/distributed/2pc/transfer',
            DistributedController::class,
            static fn (DistributedController $c, array $p, string $body): Response => Response::ok($c->twoPhaseTransfer($body), headers: $c->responseHeaders),
        );
        $router->addRoute(
            'GET',
            '/distributed/2pc/pending',
            DistributedController::class,
            static fn (DistributedController $c, array $p, string $body): Response => Response::ok($c->twoPhasePending(), headers: $c->responseHeaders),
        );
        $router->addRoute(
            'POST',
            '/distributed/2pc/recover',
            DistributedController::class,
            static fn (DistributedController $c, array $p, string $body): Response => Response::ok($c->twoPhaseRecover(), headers: $c->responseHeaders),
        );
        $router->addRoute(
            'POST',
            '/mirror/sync',
            DistributedController::class,
            static fn (DistributedController $c, array $p, string $body): Response => Response::ok($c->mirrorSync(), headers: $c->responseHeaders),
        );
    }
}
