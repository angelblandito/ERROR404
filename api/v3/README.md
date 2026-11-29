# API JAM Sport: versión en PHP

API REST en PHP 8 sobre SQL Server (`JAM_db`, con nodos distribuidos y espejo en Azure SQL). Sirve a la tienda en línea de la raíz del proyecto y al panel de administración. Sin Composer ni frameworks: solo PHP y `pdo_sqlsrv`.

Atiende a la página con un token de sesión y, en las compras, una clave de idempotencia que evita cobrar dos veces.

## Requisitos

- PHP 8.1 o superior con las extensiones `pdo_sqlsrv`, `json` y `mbstring` (el mismo XAMPP de la tienda).
- SQL Server con la base `JAM_db` creada con los scripts de `API_JAM/`.

Comprueba las extensiones con:

```bash
php -m | findstr /i "sqlsrv json mbstring"
```

## Base de datos

La base es `JAM_db`. Los scripts de `API_JAM/distribuida/` se corren en este orden:

1. `01` a `07`: fragmentación, replicación, espejo en Azure, seguridad y tolerancia a fallos.
2. `08` a `12`: catálogo, tokens y accesos, catálogo ampliado, registro y Prioritario, y usuarios de prueba.
3. `13`, `14`, `15` y `16`: transacciones (Unidad 4) y sus prácticas.
4. `17_idempotencia.sql`: tabla `dbo.idempotency_keys`. **Obligatorio** para la versión que incluye compras sin duplicados.

Las tablas principales son `customer`, `customer_credential`, `customer_session`, `product`, `product_variant`, `inventory`, `promotion`, `customer_order`, `order_item`, `payment`, `store`, `employee`, `owner`, `competitor`, `market_price`, `announcement`, `support_ticket` e `idempotency_keys`. El esquema completo está en `API_JAM/db_jam.sql`.

Los nodos son `central`, `tijuana`, `cdmx`, `online` y `cloud` (espejo en Azure). Si un nodo no responde, la lectura se toma del espejo o del nodo central.

## Configuración

La API lee `api/v3/.env`. Las variables de entorno reales tienen prioridad sobre ese archivo. Copia `.env.example` y ajusta los valores.

| Variable | Por defecto | Obligatoria | Uso |
| --- | --- | --- | --- |
| `JWT_SECRET` | — | sí (mínimo 32 caracteres) | Clave con la que se firman los tokens |
| `JWT_ALGORITHM` | `HS256` | no | Algoritmo de firma |
| `TOKEN_LIFETIME_MINUTES` | `10080` | no | Vida del token (7 días) |
| `TOKEN_MIN_REMAINING_MINUTES` | `10` | no | Minutos restantes que el cliente usa para renovar |
| `APP_TIMEZONE` | `America/Tijuana` | no | Zona con la que se muestran las fechas |
| `CORS_ALLOW_ORIGIN` | vacío | no | Vacío = solo el mismo origen; `*` = cualquiera; o una lista separada por comas |
| `JAM_DEFAULT_NODE` | `central` | no | Nodo que usa el CRUD y la tienda |
| `REQUIRE_HTTPS` | `0` | no | `1` rechaza http (máquina virtual detrás de Caddy) |
| `TRUST_PROXY` | `0` | no | `1` toma la IP real de `X-Forwarded-For` (detrás de Caddy) |
| `RATE_LIMIT` | `1` | no | `0` apaga el límite de peticiones por IP (solo para pruebas de carga) |
| `JAM_LOCAL_SERVER` | `localhost` | no | Servidor de SQL Server local |
| `JAM_LOCAL_USER` / `JAM_LOCAL_PASSWORD` | vacío | no | Sin usuario = autenticación de Windows (la laptop) |
| `JAM_ENABLED_NODES` | vacío | no | Vacío = todos los nodos |
| `JAM_CLOUD_*` | — | no | Espejo de Azure SQL. Sin usuario ni contraseña, el nodo en la nube queda apagado |
| `MAIL_*` | — | no | Correo real. Sin `MAIL_HOST`, los correos solo se guardan en Administración > Correos |

`PRUEBA_PASSWORD` no es una variable que lea la API: es la contraseña de las cuentas de prueba, que cada persona guarda en su propio `.env` para no escribirla en el repositorio.

Si falta `JWT_SECRET` o es más corto de 32 caracteres, el servidor no arranca.

## Ejecutar

En XAMPP, la página y la API se sirven juntas desde Apache: la API queda en `http://localhost/ERROR404/api/v3/`.

Para probar la API sin Apache:

```bash
cd api/v3
php -S localhost:8000 index.php
```

Revisa que responda `GET /health` (200 si la base está disponible, 503 si no).

## Endpoints

La API tiene unas 98 rutas, organizadas en routers dentro de `Routers/`. Las principales:

| Grupo | Ejemplos | Acceso |
| --- | --- | --- |
| Cuenta | `POST /auth/login`, `POST /auth/logout`, `GET /auth/me`, `POST /auth/register` | público o token |
| Mi cuenta | `GET /me/orders`, `GET /me/priority` | token del cliente |
| Tienda | `GET /product`, `GET /category`, `POST /orders/checkout` | público o token |
| Compras | `POST /orders/checkout` (acepta `Idempotency-Key`) | token del cliente |
| Administración | `Routers/AdminRouter.php` y los CRUD por tabla | solo `admin` |
| Base distribuida | `/nodes`, `/distributed/...` (incluye `POST /distributed/2pc/transfer`) | solo `admin` |
| Salud | `GET /health` | público |

Las rutas CRUD de cada tabla se generan con `build.php` y tienen la misma forma: listar, leer, crear, actualizar y borrar.

La lista completa de rutas, con sus métodos y accesos, está en `postman_jam_v3.json` y en la referencia detallada de abajo.

## Roles

Hay dos tipos de cuentas:

- **Clientes:** tienen una cuenta de cliente con un nivel (`account_tier`) que define su descuento y su envío gratis. Ejemplos: Estándar y Prioritario.
- **Empleados:** tienen un rol en la tabla `role`: `store_manager` (Gerente de Tienda), `seller` (Vendedor), `cashier` (Cajero) y `warehouse` (Almacén). Los dueños están en `owner`.

El panel de administración exige cuenta de administrador (`StoreService::requireAdmin`). Un cliente nunca puede entrar a esas rutas, aunque cambie el token.

## Autenticación

```http
Authorization: Bearer <token>
```

`POST /auth/login` recibe el correo y la contraseña. La respuesta incluye `token`, `expires_at`, `persistent` y `min_remaining_minutes`.

El rol se lee de la base en cada petición, así que un cambio de rol se aplica de inmediato. El token se revisa contra `users_tokens` y se puede revocar al cerrar sesión o al cambiar la contraseña.

Protección contra fuerza bruta:
- 5 intentos fallidos con la misma cuenta e IP bloquean ese intento durante 15 minutos.
- 20 intentos fallidos desde la misma IP también la bloquean por 15 minutos.

## Formato de las respuestas

```json
{"status": "ok", "data": {...}}
{"status": "ok", "ID": 12}
{"error": "Mensaje del error"}
```

Los errores usan siempre `{"error": "..."}` con el código HTTP correspondiente:

| Código | Cuándo |
| --- | --- |
| 400 | Dato inválido, campo obligatorio faltante o formato incorrecto |
| 401 | Token ausente, mal formado, vencido o revocado |
| 403 | Sin permiso sobre ese registro |
| 409 | Registro duplicado o referencia que no existe |
| 413 | Cuerpo mayor de 1 MB |
| 422 | Clave de idempotencia usada con otros datos |
| 429 | Demasiadas peticiones desde una IP |
| 503 | Base de datos no disponible |
| 500 | Cualquier otro error |

## Estructura

```
api/v3/
├── index.php            arranque: autoloader y Application::boot()->run()
├── build.php            genera los modelos, esquemas, controladores y routers de cada tabla
├── Core/                configuración, logs, base de datos, router, seguridad, errores
│   ├── Application.php  raíz de composición: router, pipeline y emisión
│   ├── Errors.php       AppError y sus subclases con su código HTTP
│   ├── Settings.php     lee el .env y valida JWT_SECRET
│   └── Database.php     conexiones a los nodos de SQL Server
├── Middlewares/         CORS, seguridad, errores, logs, límite, sincronización, autenticación, idempotencia
├── Controllers/         controladores por entidad
├── Models/              acceso a datos (SQL con parámetros)
├── Schemas/             validación de campos
├── Services/            tokens, tienda, compras, distribución e idempotencia
├── Routers/             rutas por entidad (RouterRegistry las descubre)
└── tests/               pruebas unitarias (sin base de datos)
```

Cada capa solo habla con la de al lado: los controladores no escriben SQL, los modelos no conocen HTTP y los esquemas no tocan la base de datos.

## Pruebas

```bash
cd api/v3
php tests/run.php
```

Debe terminar con `OK` y 137 tests. Las pruebas no necesitan SQL Server: la idempotencia se prueba con un almacén en memoria.

## Alcance y límites conocidos

- **`php -S` no es para producción.** En el servidor de Azure, la API va detrás de Apache o Caddy.
- **El límite de peticiones vive en memoria, por proceso.** Se reinicia con el servidor.
- **La idempotencia vive solo en el nodo central.** No se fragmenta ni se copia al espejo de Azure.
- **Los pagos son simulados.** El método de pago se guarda, pero no hay un procesador de pagos conectado.
- **Sin migraciones automáticas.** Los cambios de la base se aplican con los scripts de `API_JAM/`.

## CORS

Por defecto, la API solo acepta peticiones del mismo origen, porque la página y la API se sirven juntas. Si la página vive en otro origen, define `CORS_ALLOW_ORIGIN` en el `.env` con esa dirección.

## Colecciones de cliente

`postman_jam_v3.json` es la colección de Postman. Las contraseñas están como variables (`{{PRUEBA_PASSWORD}}`): defínelas en tu entorno de Postman, no en el archivo.