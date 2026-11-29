<?php
declare(strict_types=1);

namespace Apicore\Services;

use Apicore\Core\AppError;
use Apicore\Core\Database;
use PDO;
use PDOException;
use PDOStatement;

/**
 * Unit 4, second part: serializability, timestamp ordering, optimistic
 * concurrency control, deadlock detection on the wait-for graph and quorum.
 *
 *   POST /distributed/serializability  Precedence graph of a history:
 *                                      dist.sp_probar_serializacion
 *   POST /distributed/timestamps       Timestamp ordering (RT/WT, Thomas rule):
 *                                      dist.sp_simular_estampas
 *   GET  /distributed/wait-for         Cycles in the wait-for graph, optionally
 *                                      with edges reported by other nodes:
 *                                      dist.sp_detectar_ciclos
 *   GET  /distributed/occ              Read phase: stock and its version
 *   POST /distributed/occ              Validation + write phase: dist.sp_occ_ajustar
 *   GET  /distributed/quorum           Nodes online and Primary / non-Primary
 *
 * The algorithms live in API_JAM/distribuida/15_transacciones_avanzadas.sql;
 * here the input is checked before it reaches the database and the result
 * sets are shaped for JSON.
 *
 * Layer: services. Administrators only (the controller checks it).
 */
final class ConcurrencyService
{
    /** One operation of a history: R1(x), W2(tijuana.saldo). */
    public const OPERATION = '/^[RrWw]\d{1,4}\([A-Za-z0-9_.]{1,40}\)$/';

    /** One wait-for edge reported by another node: T1>T2. */
    public const EDGE = '/^[A-Za-z0-9_]{1,20}>[A-Za-z0-9_]{1,20}$/';

    public const MAX_OPERATIONS = 100;

    /**
     * Check a history (string or list of operations) and return it normalized
     * as "R1(x) W2(x) ...".
     */
    public static function historyInput(mixed $history): string
    {
        if (is_array($history)) {
            $history = implode(' ', array_map(static fn ($op): string => is_string($op) ? $op : '', $history));
        }
        if (!is_string($history) || trim($history) === '') {
            throw new AppError('Escribe la historia: operaciones R<n>(dato) y W<n>(dato), por ejemplo "R1(C) R2(P) W1(P) W2(C)".', 400);
        }
        $operations = preg_split('/[\s,]+/', trim($history), -1, PREG_SPLIT_NO_EMPTY) ?: [];
        if (count($operations) > self::MAX_OPERATIONS) {
            throw new AppError('La historia tiene más de ' . self::MAX_OPERATIONS . ' operaciones.', 400);
        }
        $invalid = array_values(array_filter($operations, static fn (string $op): bool => preg_match(self::OPERATION, $op) !== 1));
        if ($invalid !== []) {
            $shown = implode(' ', array_slice($invalid, 0, 5));
            throw new AppError('Operaciones no válidas: ' . DistributedService::substr($shown, 0, 200) . '. Usa R<n>(dato) o W<n>(dato).', 400);
        }
        return implode(' ', $operations);
    }

    /**
     * Check the edges of other nodes: "T1>T2, T2>T1" or a list.
     * Returns null when there are none.
     */
    public static function edgesInput(mixed $edges): ?string
    {
        if ($edges === null || $edges === '' || $edges === []) {
            return null;
        }
        if (is_string($edges)) {
            $edges = preg_split('/\s*,\s*/', trim($edges), -1, PREG_SPLIT_NO_EMPTY) ?: [];
        }
        if (!is_array($edges) || count($edges) > 50) {
            throw new AppError('Indica hasta 50 arcos como "T1>T2, T2>T1".', 400);
        }
        $clean = [];
        foreach ($edges as $edge) {
            $edge = is_string($edge) ? str_replace(' ', '', $edge) : '';
            if (preg_match(self::EDGE, $edge) !== 1) {
                throw new AppError('Arco no válido: escribe cada arco como T1>T2.', 400);
            }
            $clean[] = $edge;
        }
        return implode(',', $clean);
    }

    /**
     * Precedence graph and verdict.
     *
     * @param array<string, mixed> $body
     * @return array<string, mixed>
     */
    public static function serializability(array $body): array
    {
        $history = self::historyInput($body['history'] ?? null);
        [$edges, $verdict, $local] = self::call(
            'EXEC dist.sp_probar_serializacion @historia = :historia',
            [':historia' => $history],
            3,
        );
        $row = $verdict[0] ?? [];

        return [
            'history' => $history,
            'serializable' => ($row['serializable'] ?? 'no') === 'si',
            'explanation' => $row['explicacion'] ?? null,
            'serial_order' => $row['orden_serial'] ?? null,
            'in_cycle' => $row['transacciones_en_ciclo'] ?? null,
            'edges' => array_map(static fn (array $r): array => ['edge' => $r['arco'], 'conflict' => $r['conflicto']], $edges),
            'local_histories' => array_map(static fn (array $r): array => ['node' => $r['nodo'], 'history' => $r['historia_local']], $local),
        ];
    }

    /**
     * Timestamp ordering over a history.
     *
     * @param array<string, mixed> $body
     * @return array<string, mixed>
     */
    public static function timestamps(array $body): array
    {
        $history = self::historyInput($body['history'] ?? null);
        $thomas = !array_key_exists('thomas_rule', $body) || filter_var($body['thomas_rule'], FILTER_VALIDATE_BOOL);
        [$operations, $transactions] = self::call(
            'EXEC dist.sp_simular_estampas @historia = :historia, @regla_thomas = :thomas',
            [':historia' => $history, ':thomas' => $thomas ? 1 : 0],
            2,
        );

        return [
            'history' => $history,
            'thomas_rule' => $thomas,
            'operations' => array_map(static fn (array $r): array => [
                'position' => (int) $r['posicion'],
                'operation' => $r['operacion'],
                'transaction' => $r['transaccion'],
                'timestamp' => (int) $r['estampa'],
                'rt_before' => (int) $r['rt_antes'],
                'wt_before' => (int) $r['wt_antes'],
                'action' => $r['accion'],
                'reason' => $r['motivo'],
                'rt_after' => (int) $r['rt_despues'],
                'wt_after' => (int) $r['wt_despues'],
            ], $operations),
            'transactions' => array_map(static fn (array $r): array => [
                'transaction' => $r['transaccion'],
                'timestamp' => (int) $r['estampa'],
                'result' => $r['resultado'],
                'reason' => $r['motivo'],
            ], $transactions),
        ];
    }

    /**
     * Cycles in the wait-for graph (local waits + edges of other nodes).
     *
     * @return array<string, mixed>
     */
    public static function waitFor(mixed $extra): array
    {
        $edges = self::edgesInput($extra);
        [$arcs, $cycles, $verdict] = self::call(
            'EXEC dist.sp_detectar_ciclos @arcos_extra = :extra',
            [':extra' => $edges],
            3,
        );
        $row = $verdict[0] ?? [];

        return [
            'deadlock' => ($row['hay_interbloqueo'] ?? 'no') === 'si',
            'message' => $row['mensaje'] ?? null,
            'edges' => array_map(static fn (array $r): array => ['edge' => $r['arco'], 'origin' => $r['origen']], $arcs),
            'cycles' => array_map(static fn (array $r): array => ['cycle' => $r['ciclo'], 'length' => (int) $r['transacciones']], $cycles),
        ];
    }

    /**
     * @return array{id_store: int, id_variant: int}
     */
    public static function stockKey(mixed $store, mixed $variant): array
    {
        $store = self::positiveInt($store);
        $variant = self::positiveInt($variant);
        if ($store === null || !isset(TransactionService::BRANCHES[$store])) {
            throw new AppError('La sucursal debe ser 1 (Tijuana), 2 (CDMX) o 4 (Tienda en línea).', 400);
        }
        if ($variant === null) {
            throw new AppError('Indica la talla y color (id_variant).', 400);
        }
        return ['id_store' => $store, 'id_variant' => $variant];
    }

    /**
     * @param array<string, mixed> $body
     * @return array{id_store: int, id_variant: int, stock: int, version: string}
     */
    public static function occInput(array $body): array
    {
        $key = self::stockKey($body['id_store'] ?? null, $body['id_variant'] ?? null);
        $stock = $body['stock'] ?? null;
        $stock = is_int($stock) ? $stock : (is_string($stock) && preg_match('/^\d{1,6}$/', $stock) === 1 ? (int) $stock : null);
        if ($stock === null || $stock < 0 || $stock > 100000) {
            throw new AppError('Las existencias nuevas deben estar entre 0 y 100,000 piezas.', 400);
        }
        $version = $body['version'] ?? null;
        if (!is_string($version) || preg_match('/^0x[0-9A-Fa-f]{16}$/', $version) !== 1) {
            throw new AppError('Envía la versión que devolvió la lectura (0x seguido de 16 dígitos hexadecimales).', 400);
        }
        return $key + ['stock' => $stock, 'version' => '0x' . strtoupper(substr($version, 2))];
    }

    /**
     * Read phase of the optimistic control.
     *
     * @return array<string, mixed>
     */
    public static function occRead(mixed $store, mixed $variant): array
    {
        $key = self::stockKey($store, $variant);
        [$rows] = self::call(
            'EXEC dist.sp_occ_leer @id_store = :store, @id_variant = :variant',
            [':store' => $key['id_store'], ':variant' => $key['id_variant']],
            1,
        );
        $row = $rows[0] ?? null;
        if ($row === null) {
            throw new AppError('Esa sucursal no tiene registro de inventario para esa talla y color.', 404);
        }
        return [
            'id_inventory' => (int) $row['id_inventory'],
            'id_store' => (int) $row['id_store'],
            'id_variant' => (int) $row['id_variant'],
            'stock' => (int) $row['stock'],
            'version' => $row['version'],
        ];
    }

    /**
     * Validation and write phases. A changed version comes back as 409 (50131).
     *
     * @param array<string, mixed> $body
     * @return array<string, mixed>
     */
    public static function occAdjust(array $body): array
    {
        $data = self::occInput($body);
        [$rows] = self::call(
            'EXEC dist.sp_occ_ajustar @id_store = :store, @id_variant = :variant, @nuevo_stock = :stock, @version_leida = :version',
            [':store' => $data['id_store'], ':variant' => $data['id_variant'], ':stock' => $data['stock'], ':version' => $data['version']],
            1,
        );
        $row = $rows[0] ?? [];
        return [
            'id_transaction' => (int) ($row['id_transaction'] ?? 0),
            'state' => $row['estado'] ?? 'confirmada',
            'stock_before' => isset($row['stock_anterior']) ? (int) $row['stock_anterior'] : null,
            'stock' => $data['stock'],
            'version_read' => $data['version'],
            'version' => $row['version_nueva'] ?? null,
        ];
    }

    /** @return array<string, mixed> */
    public static function quorum(): array
    {
        $row = DistributedService::query(Database::node('central'), 'SELECT * FROM dist.vw_quorum')[0] ?? [];
        return [
            'nodes' => (int) ($row['nodos_total'] ?? 0),
            'online' => (int) ($row['nodos_en_linea'] ?? 0),
            'quorum' => (int) ($row['quorum'] ?? 0),
            'state' => $row['estado'] ?? 'non-Primary',
            'primary' => ($row['estado'] ?? '') === 'Primary',
            'offline' => ($row['nodos_fuera'] ?? null) === null ? [] : array_map('trim', explode(',', (string) $row['nodos_fuera'])),
        ];
    }

    /**
     * Run a procedure on the central node and return its first $sets result
     * sets (procedure errors 50000+ become 409 with their message).
     *
     * @param array<string, mixed> $params
     * @return list<list<array<string, mixed>>>
     */
    public static function call(string $sql, array $params, int $sets): array
    {
        $pdo = Database::node('central');
        try {
            $stmt = $pdo->prepare($sql);
            foreach ($params as $name => $value) {
                $stmt->bindValue($name, $value, match (true) {
                    is_int($value) => PDO::PARAM_INT,
                    $value === null => PDO::PARAM_NULL,
                    default => PDO::PARAM_STR,
                });
            }
            $stmt->execute();
            $result = self::rowsets($stmt, $sets);
        } catch (PDOException $error) {
            if ((int) ($error->errorInfo[1] ?? 0) >= 50000) {
                throw AppError::fromDatabase($error);
            }
            throw $error;
        }
        return $result;
    }

    /**
     * The result sets that have columns (skips the empty ones), padded to $sets.
     *
     * @return list<list<array<string, mixed>>>
     */
    public static function rowsets(PDOStatement $stmt, int $sets): array
    {
        $result = [];
        do {
            if ($stmt->columnCount() > 0) {
                $result[] = $stmt->fetchAll(PDO::FETCH_ASSOC);
            }
        } while (count($result) < $sets && $stmt->nextRowset());
        $stmt->closeCursor();
        while (count($result) < $sets) {
            $result[] = [];
        }
        return $result;
    }

    private static function positiveInt(mixed $value): ?int
    {
        if (is_int($value)) {
            return $value > 0 ? $value : null;
        }
        if (is_string($value) && preg_match('/^\d{1,9}$/', trim($value)) === 1 && (int) trim($value) > 0) {
            return (int) trim($value);
        }
        return null;
    }
}
