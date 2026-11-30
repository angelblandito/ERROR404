/* Panel · Transacciones (Unidad 4): quórum, bitácora, punto de verificación,
   traspaso con confirmación en dos fases (2PC) y sus fallas, transacciones
   preparadas sin terminar, control optimista, prueba de serialización,
   estampas de tiempo y grafo de espera global. */
import { api } from '../api.js';
import { $, clone, field, fill, slot, badge, message, formatDate, toast } from '../ui.js';

const STORES = { 1: 'Tijuana', 2: 'CDMX', 4: 'En línea' };

const TX_STATE = {
    activa: ['Activa', 'warn'],
    confirmada: ['Confirmada', 'ok'],
    abortada: ['Abortada', 'bad']
};

const TX_TYPE = {
    traspaso_inventario: 'Traspaso',
    '2pc_traspaso': 'Traspaso 2PC',
    ajuste_optimista: 'Ajuste optimista',
    punto_verificacion: 'Punto de verificación'
};

const COORDINATOR = {
    'BEGIN-COMMIT': ['BEGIN-COMMIT', 'warn'],
    COMMIT: ['COMMIT', 'info'],
    ABORT: ['ABORT', 'bad'],
    END: ['END', 'ok']
};

const ACTION = {
    ejecutada: ['Ejecutada', 'ok'],
    ignorada: ['Ignorada (Thomas)', 'info'],
    aborta: ['Aborta', 'bad'],
    omitida: ['Omitida', '']
};

const EXAMPLES = {
    pdf: 'R1(tijuana.saldo) R2(cdmx.total) W1(cdmx.total) W2(tijuana.saldo)',
    serial: 'R1(tijuana.saldo) W1(cdmx.total) R2(cdmx.total) W2(tijuana.saldo)',
    thomas: 'R1(y) W2(x) W1(x)'
};

/* ---------- Ayudantes de tabla ---------- */
function cell(content, css) {
    const td = clone('tpl-cell');
    if (css) td.className = css;
    if (content instanceof Node) {
        td.append(content);
    } else {
        td.textContent = content === null || content === undefined || content === '' ? '—' : content;
    }
    return td;
}

function row(cells) {
    const tr = document.createElement('tr');
    tr.append(...cells);
    return tr;
}

function emptyRow(text, colspan) {
    const tr = fill(clone('tpl-table-message'), { text: text });
    tr.firstElementChild.colSpan = colspan;
    return tr;
}

function table(headers, rows, emptyText) {
    const wrap = clone('tpl-tx-table');
    slot(wrap, 'head').append(...headers.map(function (h) {
        const th = clone('tpl-head-cell');
        th.textContent = h;
        return th;
    }));
    slot(wrap, 'body').append(...(rows.length ? rows : [emptyRow(emptyText || 'Sin datos.', headers.length)]));
    return wrap;
}

function kv(key, value) {
    const el = fill(clone('tpl-kv'), { key: key, value: '' });
    const target = field(el, 'value');
    if (value instanceof Node) {
        target.append(value);
    } else {
        target.textContent = value === null || value === undefined ? '—' : value;
    }
    return el;
}

function card(title, status, details, css) {
    const el = fill(clone('tpl-node-card'), { label: title, error: '' });
    if (css) el.classList.add(css);
    slot(el, 'status').replaceWith(status);
    slot(el, 'details').replaceWith(...details);
    return el;
}

function result(title, badges, text, body) {
    const el = fill(clone('tpl-tx-result'), { title: title, text: text || '' });
    field(el, 'text').hidden = !text;
    slot(el, 'badges').replaceChildren(...badges);
    slot(el, 'body').replaceChildren(...(body || []));
    return el;
}

function stateBadge(state) {
    const s = TX_STATE[state] || [state, ''];
    return badge(s[0], s[1]);
}

function errorBox(target, e) {
    target.replaceChildren(result('No se pudo completar', [badge('Error', 'bad')], e.message));
}

function formData(form) {
    const data = {};
    new FormData(form).forEach(function (value, key) { data[key] = value; });
    return data;
}

async function busy(button, work) {
    if (button) button.disabled = true;
    try {
        return await work();
    } finally {
        if (button) button.disabled = false;
    }
}

/* ---------- Estado: quórum, bitácora y punto de verificación ---------- */
function quorumCard(q) {
    return card('Quórum', badge(q.state, q.primary ? 'ok' : 'bad'), [
        kv('Nodos en línea', q.online + ' de ' + q.nodes),
        kv('Mayoría necesaria', q.quorum),
        kv('Nodos fuera', q.offline.length ? q.offline.join(', ') : 'ninguno'),
        kv('Escrituras coordinadas', q.primary ? 'se aceptan' : 'se rechazan (50146)')
    ], q.primary ? 'online' : 'offline');
}

function logCard(data) {
    const s = data.states || {};
    return card('Bitácora', badge((data.transactions || []).length + ' recientes', 'info'), [
        kv('Activas', s.activa || 0),
        kv('Confirmadas', s.confirmada || 0),
        kv('Abortadas', s.abortada || 0),
        kv('Esperas de bloqueo', (data.lock_waits || []).length)
    ], 'online');
}

function checkpointCard(cp) {
    if (!cp) return card('Punto de verificación', badge('Sin registrar', 'warn'), [kv('Último', 'ninguno')]);
    const details = [kv('Transacción', '#' + cp.id_transaction), kv('Fecha', formatDate(cp.ended_at, true))];
    (cp.nodes || []).forEach(function (n) {
        details.push(kv(n.node, n.log_since_checkpoint_mb !== null ? n.log_since_checkpoint_mb + ' MB de bitácora' : n.status));
    });
    return card('Punto de verificación', stateBadge(cp.state), details, cp.state === 'confirmada' ? 'online' : 'mirror');
}

function logRows(transactions) {
    return transactions.map(function (t) {
        return row([
            cell('#' + t.id_transaction, 'num'),
            cell(TX_TYPE[t.type] || t.type),
            cell(stateBadge(t.state)),
            cell(t.participants),
            cell(t.attempts, 'num'),
            cell(t.error_number ? t.error_number + ' · ' + (t.error_message || '') : ''),
            cell(formatDate(t.started_at, true))
        ]);
    });
}

async function loadStatus(content) {
    const grid = slot(content, 'status');
    const log = slot(content, 'log');
    grid.replaceChildren(message('Consultando…', 'empty'));

    const results = await Promise.allSettled([api('/distributed/quorum'), api('/distributed/transactions')]);
    const cards = [];
    if (results[0].status === 'fulfilled') {
        cards.push(quorumCard(results[0].value));
    } else {
        cards.push(card('Quórum', badge('Error', 'bad'), [kv('Detalle', results[0].reason.message)]));
    }
    if (results[1].status === 'fulfilled') {
        const data = results[1].value;
        cards.push(logCard(data), checkpointCard(data.last_checkpoint));
        log.replaceChildren(table(
            ['ID', 'Tipo', 'Estado', 'Participantes', 'Intentos', 'Error', 'Inicio'],
            logRows(data.transactions || []),
            'Todavía no hay transacciones.'
        ));
    } else {
        log.replaceChildren(message('Error: ' + results[1].reason.message, 'empty'));
    }
    grid.replaceChildren(...cards);
}

async function runCheckpoint(button, content) {
    await busy(button, async function () {
        try {
            const data = await api('/distributed/checkpoint', { method: 'POST' });
            toast('Punto de verificación #' + data.id_transaction + ': ' + data.state + ' en ' + data.nodes.length + ' nodos');
        } catch (e) {
            toast('No se pudo hacer el punto de verificación: ' + e.message, { error: true });
        }
    });
    loadStatus(content);
}

/* ---------- Existencias de la variante en origen y destino ---------- */
async function showStock(content) {
    const form = $('[data-form="tpc"]', content);
    const data = formData(form);
    const box = slot(content, 'stock');
    box.replaceChildren(badge('Consultando existencias…'));
    const stores = Array.from(new Set([data.from_store, data.to_store]));
    const reads = await Promise.allSettled(stores.map(function (store) {
        return api('/distributed/occ?id_store=' + encodeURIComponent(store) + '&id_variant=' + encodeURIComponent(data.id_variant));
    }));
    box.replaceChildren(...reads.map(function (r, i) {
        const name = STORES[stores[i]] || 'Sucursal ' + stores[i];
        return r.status === 'fulfilled'
            ? badge(name + ': ' + r.value.stock + ' piezas', 'info')
            : badge(name + ': ' + r.reason.message, 'warn');
    }));
}

/* ---------- 2PC ---------- */
function tpcResult(d) {
    const coordinator = COORDINATOR[d.coordinator_state] || [d.coordinator_state, ''];
    const rows = d.participants.map(function (p) {
        return row([
            cell(p.node),
            cell(p.database),
            cell(badge(p.vote, p.vote === 'VOTE-COMMIT' ? 'ok' : (p.vote === 'VOTE-ABORT' ? 'bad' : 'warn'))),
            cell(badge(p.ack ? 'Sí' : 'No', p.ack ? 'ok' : 'warn')),
            cell(p.message)
        ]);
    });
    const text = 'Transacción ' + d.gtrid + ' · ' + d.quantity + ' pieza(s) de la variante ' + d.id_variant
        + ' de ' + (STORES[d.from.id_store] || d.from.id_store) + ' a ' + (STORES[d.to.id_store] || d.to.id_store)
        + '. Existencias en la central: origen ' + d.from.stock + ', destino ' + d.to.stock + '.'
        + (d.coordinator_state !== 'END' ? ' Quedó pendiente: usa "Recuperar" en la sección de abajo.' : '');
    return result('Resultado del 2PC', [
        badge('Coordinador: ' + coordinator[0], coordinator[1]),
        badge('Decisión: ' + d.decision, d.decision === 'COMMIT' ? 'ok' : (d.decision === 'ABORT' ? 'bad' : 'warn')),
        stateBadge(d.state)
    ], text, [table(['Participante', 'Base', 'Voto', 'ACK', 'Mensaje'], rows)]);
}

async function runTpc(form, content) {
    const data = formData(form);
    const target = slot(content, 'tpcResult');
    const body = {
        id_variant: Number(data.id_variant),
        from_store: Number(data.from_store),
        to_store: Number(data.to_store),
        quantity: Number(data.quantity)
    };
    if (data.failure) body.failure = data.failure;
    await busy($('button[type="submit"]', form), async function () {
        target.replaceChildren(message('Ejecutando el protocolo…', 'empty'));
        try {
            const d = await api('/distributed/2pc/transfer', { method: 'POST', body: body });
            target.replaceChildren(tpcResult(d));
        } catch (e) {
            errorBox(target, e);
        }
    });
    showStock(content);
    loadPending(content);
    loadStatus(content);
}

/* ---------- Preparadas sin terminar (XA RECOVER) y recuperación ---------- */
async function loadPending(content) {
    const target = slot(content, 'pending');
    try {
        const d = await api('/distributed/2pc/pending');
        target.replaceChildren(table(
            ['Participante', 'Transacción', 'Sucursal', 'Cambio', 'Antes', 'Después', 'Coordinador', 'Decisión'],
            d.prepared.map(function (p) {
                return row([
                    cell(p.node),
                    cell(p.gtrid),
                    cell(STORES[p.id_store] || p.id_store),
                    cell((p.delta > 0 ? '+' : '') + p.delta, 'num'),
                    cell(p.stock_before, 'num'),
                    cell(p.stock_after, 'num'),
                    cell(p.coordinator_state),
                    cell(badge(p.decision, p.decision === 'COMMIT' ? 'ok' : (p.decision === 'ABORT' ? 'bad' : 'warn')))
                ]);
            }),
            'No hay transacciones en READY: todo terminó.'
        ));
    } catch (e) {
        target.replaceChildren(message('Error: ' + e.message, 'empty'));
    }
}

async function runRecover(button, content) {
    const target = slot(content, 'recoverResult');
    await busy(button, async function () {
        try {
            const d = await api('/distributed/2pc/recover', { method: 'POST' });
            target.replaceChildren(d.count
                ? result('Recuperación', [badge(d.count + ' transacción(es)', 'info')], '', [table(
                    ['Transacción', 'Antes', 'Acción', 'Después', 'ACK pendientes'],
                    d.recovered.map(function (r) {
                        return row([cell(r.gtrid), cell(r.state_before), cell(r.action), cell(r.state_after), cell(r.pending_acks, 'num')]);
                    })
                )])
                : result('Recuperación', [badge('Nada pendiente', 'ok')], 'No había transacciones por terminar.'));
        } catch (e) {
            errorBox(target, e);
        }
    });
    loadPending(content);
    loadStatus(content);
}

/* ---------- Control optimista ---------- */
function occStep(title, css, text) {
    return kv(title, badge(text, css));
}

async function occRead(content) {
    const data = formData($('[data-form="occ"]', content));
    const target = slot(content, 'occ');
    try {
        const d = await api('/distributed/occ?id_store=' + encodeURIComponent(data.id_store) + '&id_variant=' + encodeURIComponent(data.id_variant));
        const form = $('[data-form="occ"]', content);
        form.elements.version.value = d.version;
        if (form.elements.stock.value === '') form.elements.stock.value = d.stock;
        target.replaceChildren(result('Fase de lectura', [badge('Versión ' + d.version, 'info')],
            'Existencias actuales: ' + d.stock + '. Nadie queda bloqueado mientras decides el nuevo valor; al guardar se valida que la versión no haya cambiado.'));
        return d;
    } catch (e) {
        errorBox(target, e);
        return null;
    }
}

async function occSave(button, content) {
    const form = $('[data-form="occ"]', content);
    const data = formData(form);
    const target = slot(content, 'occ');
    if (!data.version) {
        toast('Primero lee las existencias para obtener la versión.', { error: true });
        return;
    }
    if (data.stock === '') {
        toast('Escribe las existencias nuevas.', { error: true });
        return;
    }
    await busy(button, async function () {
        try {
            const d = await api('/distributed/occ', {
                method: 'POST',
                body: { id_store: Number(data.id_store), id_variant: Number(data.id_variant), stock: Number(data.stock), version: data.version }
            });
            form.elements.version.value = d.version;
            target.replaceChildren(result('Validación y escritura', [badge('Confirmada', 'ok')],
                'Existencias: ' + d.stock_before + ' → ' + d.stock + '. Nueva versión ' + d.version + '.'));
        } catch (e) {
            target.replaceChildren(result('Validación fallida', [badge('Abortada', 'bad')],
                e.message + ' Vuelve a leer para obtener la versión actual.'));
        }
    });
    loadStatus(content);
}

/* Dos transacciones leen la misma versión; la primera guarda y la segunda falla. */
async function occDemo(button, content) {
    const data = formData($('[data-form="occ"]', content));
    const target = slot(content, 'occ');
    const store = Number(data.id_store);
    const variant = Number(data.id_variant);
    const path = '/distributed/occ?id_store=' + store + '&id_variant=' + variant;
    const steps = [];
    await busy(button, async function () {
        try {
            const read = await api(path);
            steps.push(occStep('T1 y T2 leen', 'info', read.stock + ' piezas, versión ' + read.version));
            const t1 = await api('/distributed/occ', { method: 'POST', body: { id_store: store, id_variant: variant, stock: read.stock + 1, version: read.version } });
            steps.push(occStep('T1 valida y escribe', 'ok', 'confirmada: ' + read.stock + ' → ' + t1.stock));
            try {
                await api('/distributed/occ', { method: 'POST', body: { id_store: store, id_variant: variant, stock: Math.max(read.stock - 1, 0), version: read.version } });
                steps.push(occStep('T2 valida', 'warn', 'no detectó el cambio'));
            } catch (e) {
                steps.push(occStep('T2 valida con la versión vieja', 'bad', 'abortada: ' + e.message));
            }
            const again = await api(path);
            const t2 = await api('/distributed/occ', { method: 'POST', body: { id_store: store, id_variant: variant, stock: read.stock, version: again.version } });
            steps.push(occStep('T2 vuelve a leer y reintenta', 'ok', 'confirmada: ' + again.stock + ' → ' + t2.stock + ' (como al inicio)'));
            target.replaceChildren(result('Conflicto de control optimista', [badge('Simulado', 'info')],
                'Lo mismo que el paso C3 de la práctica, desde la página.', steps));
        } catch (e) {
            errorBox(target, e);
        }
    });
    loadStatus(content);
}

/* ---------- Historias: serialización y estampas de tiempo ---------- */
function serialResult(d) {
    const verdict = badge(d.serializable ? 'Serializable' : 'No serializable', d.serializable ? 'ok' : 'bad');
    const extra = d.serializable ? badge('Orden serial: ' + d.serial_order, 'info') : badge('Ciclo: ' + d.in_cycle, 'warn');
    const body = [table(['Arco', 'Conflicto'], d.edges.map(function (e) { return row([cell(e.edge), cell(e.conflict)]); }), 'Sin conflictos: ninguna transacción depende de otra.')];
    if (d.local_histories.length) {
        body.push(table(['Nodo', 'Historia local'], d.local_histories.map(function (h) { return row([cell(h.node), cell(h.history)]); })));
    }
    return result('Grafo de precedencias', [verdict, extra], d.explanation, body);
}

function stampsResult(d) {
    const ops = d.operations.map(function (o) {
        const a = ACTION[o.action] || [o.action, ''];
        return row([
            cell(o.position, 'num'), cell(o.operation), cell(o.transaction), cell(o.timestamp, 'num'),
            cell(o.rt_before + ' / ' + o.wt_before), cell(badge(a[0], a[1])), cell(o.rt_after + ' / ' + o.wt_after), cell(o.reason)
        ]);
    });
    const txs = d.transactions.map(function (t) {
        return row([cell(t.transaction), cell(t.timestamp, 'num'), cell(stateBadge(t.result)), cell(t.reason)]);
    });
    return result('Estampas de tiempo', [badge(d.thomas_rule ? 'Con regla de Thomas' : 'Sin regla de Thomas', 'info')],
        'Cada transacción recibe una estampa al empezar (10, 20, 30…). RT y WT son las estampas de la última lectura y escritura de cada dato.',
        [
            table(['#', 'Operación', 'Tx', 'Estampa', 'RT / WT antes', 'Acción', 'RT / WT después', 'Motivo'], ops),
            table(['Transacción', 'Estampa', 'Resultado', 'Motivo'], txs)
        ]);
}

async function runHistory(button, content, kind) {
    const form = $('[data-form="history"]', content);
    const data = formData(form);
    const target = slot(content, 'history');
    await busy(button, async function () {
        try {
            if (kind === 'serial') {
                target.replaceChildren(serialResult(await api('/distributed/serializability', { method: 'POST', body: { history: data.history } })));
            } else {
                target.replaceChildren(stampsResult(await api('/distributed/timestamps', {
                    method: 'POST',
                    body: { history: data.history, thomas_rule: form.elements.thomas.checked }
                })));
            }
        } catch (e) {
            errorBox(target, e);
        }
    });
}

/* ---------- Grafo de espera global ---------- */
async function runWaitFor(button, content) {
    const data = formData($('[data-form="waitfor"]', content));
    const target = slot(content, 'waitfor');
    await busy(button, async function () {
        try {
            const d = await api('/distributed/wait-for' + (data.edges ? '?edges=' + encodeURIComponent(data.edges) : ''));
            target.replaceChildren(result('Grafo de espera', [badge(d.deadlock ? 'Interbloqueo' : 'Sin ciclos', d.deadlock ? 'bad' : 'ok')], d.message, [
                table(['Arco', 'Origen'], d.edges.map(function (e) { return row([cell(e.edge), cell(e.origin)]); }), 'Nadie está esperando.'),
                table(['Ciclo', 'Transacciones'], d.cycles.map(function (c) { return row([cell(c.cycle), cell(c.length, 'num')]); }), 'No hay ciclos.')
            ]));
        } catch (e) {
            errorBox(target, e);
        }
    });
}

/* ---------- Entrada ---------- */
export function renderTransactions(content) {
    content.addEventListener('submit', function (e) {
        e.preventDefault();
        if (e.target.matches('[data-form="tpc"]')) runTpc(e.target, content);
    });

    content.addEventListener('click', function (e) {
        const button = e.target.closest('[data-action]');
        if (!button) return;
        const action = button.dataset.action;
        if (action === 'refresh') loadStatus(content);
        else if (action === 'checkpoint') runCheckpoint(button, content);
        else if (action === 'stock') showStock(content);
        else if (action === 'pending') loadPending(content);
        else if (action === 'recover') runRecover(button, content);
        else if (action === 'occ-read') occRead(content);
        else if (action === 'occ-save') occSave(button, content);
        else if (action === 'occ-demo') occDemo(button, content);
        else if (action === 'serial' || action === 'stamps') runHistory(button, content, action);
        else if (action === 'waitfor') runWaitFor(button, content);
        else if (action === 'example') $('[data-form="history"]', content).elements.history.value = EXAMPLES[button.dataset.example];
    });

    /* Cambiar la variante o la sucursal invalida la versión leída */
    $('[data-form="occ"]', content).addEventListener('change', function (e) {
        if (e.target.name === 'id_store' || e.target.name === 'id_variant') {
            e.currentTarget.elements.version.value = '';
            e.currentTarget.elements.stock.value = '';
        }
    });

    $('[data-form="history"]', content).elements.history.value = EXAMPLES.pdf;

    loadStatus(content);
    loadPending(content);
    showStock(content);
}
