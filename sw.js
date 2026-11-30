/* La tienda se movió a frontend/. Los navegadores que ya la habían visitado
   tienen registrado el service worker viejo, con alcance /ERROR404/, y ese
   intercepta las peticiones de /ERROR404/frontend/ y las hace fallar.
   Este archivo lo reemplaza: borra lo guardado, se da de baja y recarga las
   pestañas abiertas, para que la página registre el service worker nuevo de
   frontend/sw.js. Se puede borrar cuando ya nadie tenga la versión vieja. */
self.addEventListener('install', function () {
    self.skipWaiting();
});

self.addEventListener('activate', function (event) {
    event.waitUntil(
        caches.keys()
            .then(function (keys) { return Promise.all(keys.map(function (k) { return caches.delete(k); })); })
            .then(function () { return self.registration.unregister(); })
            .then(function () { return self.clients.matchAll({ type: 'window' }); })
            .then(function (clients) { clients.forEach(function (c) { c.navigate(c.url); }); })
    );
});
