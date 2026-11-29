<?php
declare(strict_types=1);

namespace Apicore\Services;

use Apicore\Core\AppError;

/**
 * Unit 4: explicit two-phase commit (2PC) for a stock transfer, with the
 * coordinator log in JAM_db and a participant log in every node.
 *
 *   POST /distributed/2pc/transfer  Runs the protocol: BEGIN-COMMIT, PREPARE,
 *                                   votes, COMMIT/ABORT, ACK, END. "failure"
 *                                   simulates one of the failures of the unit
 *                                   (dist.sp_2pc_traspasar)
 *   GET  /distributed/2pc/pending   What is still prepared (READY) without an
 *                                   end, like XA RECOVER (dist.sp_2pc_pendientes)
 *   POST /distributed/2pc/recover   What the coordinator does after a restart
 *                                   (dist.sp_2pc_recuperar)
 *
 * Layer: services. Administrators only (the controller checks it).
 */
final class TwoPhaseCommitService
{
    /** Failures the procedure can simulate. */
    public const FAILURES = [
        'participante_sin_respuesta',
        'participante_vota_abort',
        'participante_en_ready',
        'coordinador_antes_de_decidir',
        'coordinador_tras_commit',
    ];

    /**
     * @param array<string, mixed> $body
     * @return array{id_variant: int, from_store: int, to_store: int, quantity: int, failure: ?string}
     */
    public static function transferInput(array $body): array
    {
        $data = TransactionService::transferInput($body);
        $failure = $body['failure'] ?? null;
        if ($failure === '') {
            $failure = null;
        }
        if ($failure !== null && (!is_string($failure) || !in_array($failure, self::FAILURES, true))) {
            throw new AppError('Falla no válida. Usa: ' . implode(', ', self::FAILURES) . '.', 400);
        }
        return $data + ['failure' => $failure];
    }

    /**
     * @param array<string, mixed> $body
     * @return array<string, mixed>
     */
    public static function transfer(array $body): array
    {
        $data = self::transferInput($body);
        [$rows] = ConcurrencyService::call(
            'EXEC dist.sp_2pc_traspasar @id_variant = :id_variant, @desde_store = :desde, @hacia_store = :hacia,
                  @cantidad = :cantidad, @falla = :falla',
            [
                ':id_variant' => $data['id_variant'],
                ':desde' => $data['from_store'],
                ':hacia' => $data['to_store'],
                ':cantidad' => $data['quantity'],
                ':falla' => $data['failure'],
            ],
            1,
        );
        if ($rows === []) {
            throw new AppError('El 2PC no devolvió resultado.', 500);
        }
        $first = $rows[0];

        return [
            'gtrid' => $first['gtrid'],
            'id_transaction' => (int) $first['id_transaction'],
            'coordinator_state' => $first['estado_coordinador'],
            'decision' => $first['decision'],
            'state' => $first['estado'],
            'failure' => $first['falla_simulada'],
            'participants' => array_map(static fn (array $r): array => [
                'node' => $r['participante'],
                'database' => $r['base'],
                'vote' => $r['voto'],
                'ack' => (bool) (int) $r['ack'],
                'message' => $r['mensaje'],
            ], $rows),
            'from' => ['id_store' => $data['from_store'], 'stock' => $first['stock_origen'] === null ? null : (int) $first['stock_origen']],
            'to' => ['id_store' => $data['to_store'], 'stock' => $first['stock_destino'] === null ? null : (int) $first['stock_destino']],
            'quantity' => $data['quantity'],
            'id_variant' => $data['id_variant'],
        ];
    }

    /** @return array<string, mixed> */
    public static function pending(): array
    {
        [$rows] = ConcurrencyService::call('EXEC dist.sp_2pc_pendientes', [], 1);
        return [
            'count' => count($rows),
            'prepared' => array_map(static fn (array $r): array => [
                'node' => $r['participante'],
                'gtrid' => $r['gtrid'],
                'id_inventory' => (int) $r['id_inventory'],
                'id_store' => (int) $r['id_store'],
                'delta' => (int) $r['delta'],
                'stock_before' => $r['stock_before'] === null ? null : (int) $r['stock_before'],
                'stock_after' => $r['stock_after'] === null ? null : (int) $r['stock_after'],
                'prepared_at' => $r['preparada_en'],
                'coordinator_state' => $r['estado_coordinador'],
                'decision' => $r['decision'],
            ], $rows),
        ];
    }

    /** @return array<string, mixed> */
    public static function recover(): array
    {
        [$rows] = ConcurrencyService::call('EXEC dist.sp_2pc_recuperar', [], 1);
        return [
            'count' => count($rows),
            'recovered' => array_map(static fn (array $r): array => [
                'gtrid' => $r['gtrid'],
                'id_transaction' => (int) $r['id_transaction'],
                'state_before' => $r['estado_antes'],
                'action' => $r['accion'],
                'state_after' => $r['estado_despues'],
                'pending_acks' => (int) $r['pendientes'],
            ], $rows),
        ];
    }
}
