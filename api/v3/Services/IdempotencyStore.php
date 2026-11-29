<?php
declare(strict_types=1);

namespace Apicore\Services;

use Apicore\Core\Database;
use PDO;
use PDOException;

/**
 * Storage of Idempotency-Key answers in dbo.idempotency_keys (script 17).
 *
 * Layer: services. Only SQL here; the HTTP rules live in IdempotencyMiddleware.
 * Keys older than TTL_HOURS are treated as missing and replaced.
 */
class IdempotencyStore
{
    public const TTL_HOURS = 24;

    /**
     * Saved row for this account and key, or null.
     *
     * @return array{request_hash: string, status: ?int, response_body: ?string}|null
     */
    public function find(int $customer, string $key): ?array
    {
        $stmt = $this->pdo()->prepare(
            'SELECT request_hash, status, response_body FROM dbo.idempotency_keys
             WHERE id_customer = ? AND idem_key = ? AND created_at >= DATEADD(HOUR, -' . self::TTL_HOURS . ', SYSUTCDATETIME())'
        );
        $stmt->execute([$customer, $key]);
        $row = $stmt->fetch(PDO::FETCH_ASSOC);
        if ($row === false) {
            return null;
        }
        return [
            'request_hash' => (string) $row['request_hash'],
            'status' => $row['status'] === null ? null : (int) $row['status'],
            'response_body' => $row['response_body'] === null ? null : (string) $row['response_body'],
        ];
    }

    /**
     * Reserve the key (status NULL = in progress). False when another request
     * reserved it first (UNIQUE constraint), so two parallel retries never both run.
     */
    public function reserve(int $customer, string $key, string $hash): bool
    {
        $pdo = $this->pdo();
        // An expired row with the same key is replaced
        $pdo->prepare(
            'DELETE FROM dbo.idempotency_keys
             WHERE id_customer = ? AND idem_key = ? AND created_at < DATEADD(HOUR, -' . self::TTL_HOURS . ', SYSUTCDATETIME())'
        )->execute([$customer, $key]);
        try {
            $pdo->prepare('INSERT INTO dbo.idempotency_keys (id_customer, idem_key, request_hash) VALUES (?, ?, ?)')
                ->execute([$customer, $key, $hash]);
            return true;
        } catch (PDOException $error) {
            // 2627 / 2601: duplicate key
            if (str_contains($error->getMessage(), '2627') || str_contains($error->getMessage(), '2601')
                || ($error->errorInfo[1] ?? null) === 2627 || ($error->errorInfo[1] ?? null) === 2601) {
                return false;
            }
            throw $error;
        }
    }

    /** Save the final answer so retries get the same one. */
    public function complete(int $customer, string $key, int $status, string $body): void
    {
        $this->pdo()->prepare(
            'UPDATE dbo.idempotency_keys SET status = ?, response_body = ? WHERE id_customer = ? AND idem_key = ?'
        )->execute([$status, $body, $customer, $key]);
    }

    /** Forget the key (the request failed on the server side, so a retry may run again). */
    public function release(int $customer, string $key): void
    {
        $this->pdo()->prepare('DELETE FROM dbo.idempotency_keys WHERE id_customer = ? AND idem_key = ? AND status IS NULL')
            ->execute([$customer, $key]);
    }

    protected function pdo(): PDO
    {
        return Database::connection();
    }
}
