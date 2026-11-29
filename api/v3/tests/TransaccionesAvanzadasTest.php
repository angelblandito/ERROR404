<?php
declare(strict_types=1);

namespace Apicore\Tests;

use Apicore\Core\AppError;
use Apicore\Core\Router;
use Apicore\Middlewares\SyncMiddleware;
use Apicore\Routers\RouterRegistry;
use Apicore\Services\ConcurrencyService;
use Apicore\Services\TwoPhaseCommitService;

/**
 * Unidad 4, segunda parte: validación de historias, arcos del grafo de espera,
 * control optimista y 2PC explícito; acceso a las rutas y contenido de los
 * scripts 15 y 16.
 */
final class TransaccionesAvanzadasTest extends TestCase
{
    /* ---------------- Historias (serialización y estampas) ---------------- */

    public function testLaHistoriaSeNormaliza(): void
    {
        $this->assertSame(
            'R1(tijuana.saldo) R2(cdmx.total) W1(cdmx.total) W2(tijuana.saldo)',
            ConcurrencyService::historyInput("  R1(tijuana.saldo),R2(cdmx.total)\n W1(cdmx.total)   W2(tijuana.saldo) "),
        );
        $this->assertSame('r1(x) w2(x)', ConcurrencyService::historyInput(['r1(x)', 'w2(x)']));
    }

    public function testHistoriasNoValidas(): void
    {
        $casos = [
            'vacía' => '',
            'sin paréntesis' => 'R1 W2',
            'operación desconocida' => 'X1(a)',
            'subíndices' => 'R₁(C) W₂(C)',
            'sin transacción' => 'R(a)',
            'inyección' => "R1(a); DROP TABLE x--",
            'dato con espacios' => 'R1(a b)',
            'no es texto' => 15,
        ];
        foreach ($casos as $caso => $historia) {
            $error = $this->assertThrows(AppError::class, static fn () => ConcurrencyService::historyInput($historia), $caso);
            $this->assertSame(400, $error->statusCode(), $caso);
        }

        $larga = implode(' ', array_fill(0, ConcurrencyService::MAX_OPERATIONS + 1, 'R1(x)'));
        $this->assertThrows(AppError::class, static fn () => ConcurrencyService::historyInput($larga), 'más de 100');
    }

    /* ---------------- Grafo de espera ---------------- */

    public function testArcosDeOtrosNodos(): void
    {
        $this->assertSame(null, ConcurrencyService::edgesInput(null));
        $this->assertSame(null, ConcurrencyService::edgesInput(''));
        $this->assertSame('T1>T2,T2>T1', ConcurrencyService::edgesInput('T1>T2, T2 > T1'));
        $this->assertSame('S72>S80', ConcurrencyService::edgesInput(['S72>S80']));

        foreach (['T1-T2', 'T1>', '>T2', "T1>T2'; --", 'T1>T2>T3'] as $malo) {
            $error = $this->assertThrows(AppError::class, static fn () => ConcurrencyService::edgesInput($malo), $malo);
            $this->assertSame(400, $error->statusCode(), $malo);
        }
        $muchos = implode(',', array_fill(0, 51, 'T1>T2'));
        $this->assertThrows(AppError::class, static fn () => ConcurrencyService::edgesInput($muchos), '51 arcos');
    }

    /* ---------------- Control optimista ---------------- */

    public function testElAjusteOptimistaValidaAntesDeTocarLaBase(): void
    {
        $ok = ConcurrencyService::occInput(['id_store' => '1', 'id_variant' => 15, 'stock' => '40', 'version' => '0xab12cd34ef567890']);
        $this->assertSame(['id_store' => 1, 'id_variant' => 15, 'stock' => 40, 'version' => '0xAB12CD34EF567890'], $ok);

        $base = ['id_store' => 1, 'id_variant' => 15, 'stock' => 40, 'version' => '0xAB12CD34EF567890'];
        $casos = [
            'sucursal que no es fragmento' => ['id_store' => 3] + $base,
            'sin variante' => ['id_variant' => null] + $base,
            'existencias negativas' => ['stock' => -1] + $base,
            'demasiadas existencias' => ['stock' => 100001] + $base,
            'sin versión' => ['version' => null] + $base,
            'versión corta' => ['version' => '0xAB12'] + $base,
            'versión con texto' => ['version' => "0xAB12CD34EF56789' OR 1=1"] + $base,
        ];
        foreach ($casos as $caso => $body) {
            $error = $this->assertThrows(AppError::class, static fn () => ConcurrencyService::occInput($body), $caso);
            $this->assertSame(400, $error->statusCode(), $caso);
        }
    }

    /* ---------------- 2PC explícito ---------------- */

    public function testEl2pcAceptaSoloLasFallasDeLaUnidad(): void
    {
        $base = ['id_variant' => 7, 'from_store' => 1, 'to_store' => 2, 'quantity' => 1];
        $this->assertSame(null, TwoPhaseCommitService::transferInput($base)['failure']);
        $this->assertSame(null, TwoPhaseCommitService::transferInput($base + ['failure' => ''])['failure']);
        foreach (TwoPhaseCommitService::FAILURES as $falla) {
            $this->assertSame($falla, TwoPhaseCommitService::transferInput($base + ['failure' => $falla])['failure']);
        }

        foreach (['apagar_todo', 'Coordinador_Tras_Commit', 5] as $mala) {
            $error = $this->assertThrows(AppError::class, static fn () => TwoPhaseCommitService::transferInput($base + ['failure' => $mala]));
            $this->assertSame(400, $error->statusCode());
        }
        // Las validaciones del traspaso normal también aplican
        $error = $this->assertThrows(AppError::class, static fn () => TwoPhaseCommitService::transferInput(['to_store' => 1] + $base));
        $this->assertSame(400, $error->statusCode());
    }

    /* ---------------- Rutas ---------------- */

    public function testRutasNuevasSoloConSesion(): void
    {
        $router = new Router();
        RouterRegistry::registerAll($router);
        $rutas = [
            ['POST', '/distributed/serializability'], ['POST', '/distributed/timestamps'],
            ['GET', '/distributed/wait-for'], ['GET', '/distributed/occ'], ['POST', '/distributed/occ'],
            ['GET', '/distributed/quorum'], ['POST', '/distributed/2pc/transfer'],
            ['GET', '/distributed/2pc/pending'], ['POST', '/distributed/2pc/recover'],
        ];
        foreach ($rutas as [$method, $path]) {
            $this->assertSame(false, $router->routePublic($method, $path), $method . ' ' . $path);
            $error = $this->assertThrows(AppError::class, static fn () => $router->dispatch($method, $path, '{}'));
            $this->assertSame(401, $error->statusCode(), $method . ' ' . $path);
        }
    }

    public function testLosProtocolosNoDisparanLaSincronizacion(): void
    {
        foreach (['/distributed/serializability', '/distributed/timestamps', '/distributed/occ',
                  '/distributed/2pc/transfer', '/distributed/2pc/recover'] as $path) {
            $this->assertFalse(SyncMiddleware::shouldSync('POST', $path, 200), $path);
        }
        $this->assertTrue(SyncMiddleware::shouldSync('POST', '/distributed/transfer', 200));
    }

    /* ---------------- Scripts 15 y 16 ---------------- */

    public function testElScript15AplicaLoQueFaltabaDeLaUnidad(): void
    {
        $sql = $this->script('15_transacciones_avanzadas.sql');
        foreach ([
            'dist.sp_probar_serializacion',      // 4.1.3 grafo de precedencias
            'dist.sp_simular_estampas',          // 4.2.3 estampas de tiempo
            'regla de Thomas',
            'dist.sp_occ_ajustar',               // 4.2.3 control optimista
            'THROW 50131',
            "'wait-die'", "'wound-wait'",        // 4.2.4 prevención
            'dist.sp_detectar_ciclos',           // 4.2.4 grafo de espera global
            'MAXRECURSION',
            "'BEGIN-COMMIT', 'COMMIT', 'ABORT', 'END'",   // 4.3.2 2PC
            "'VOTE-COMMIT', 'VOTE-ABORT'",
            'dist.sp_2pc_pendientes',            // XA RECOVER
            'dist.sp_2pc_recuperar',
            'aborto presunto',
            'sp_getapplock',
            'dist.vw_quorum',                    // quórum
            "'non-Primary'",
            'THROW 50146',
        ] as $needle) {
            $this->assertTrue(str_contains($sql, $needle), 'el script 15 no contiene ' . $needle);
        }
        foreach (TwoPhaseCommitService::FAILURES as $falla) {
            $this->assertTrue(str_contains($sql, "'" . $falla . "'"), 'el script 15 no simula ' . $falla);
        }
    }

    public function testLaPractica16CubreLasEtapas(): void
    {
        $sql = $this->script('16_practica_transacciones_2.sql');
        foreach ([
            'READ UNCOMMITTED', 'REPEATABLE READ', 'SERIALIZABLE', 'SNAPSHOT',   // anomalías
            'ETAPA B. Serialización', 'ETAPA C. Estampas', 'ETAPA D. Interbloqueo',
            'ETAPA E. Confirmación en dos fases', 'ETAPA F. Quórum',
            'SET LOCK_TIMEOUT', 'sp_2pc_recuperar', 'DROP TABLE dist.practica_cuenta',
        ] as $needle) {
            $this->assertTrue(str_contains($sql, $needle), 'la práctica 16 no contiene ' . $needle);
        }
        foreach (TwoPhaseCommitService::FAILURES as $falla) {
            $this->assertTrue(str_contains($sql, "'" . $falla . "'"), 'la práctica no prueba ' . $falla);
        }
    }

    private function script(string $name): string
    {
        $file = dirname(__DIR__, 3) . '/API_JAM/distribuida/' . $name;
        $this->assertTrue(is_file($file), 'falta ' . $file);
        return (string) file_get_contents($file);
    }
}
