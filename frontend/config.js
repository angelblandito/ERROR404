(function () {
    var apiUrl = window.location.protocol === 'file:'
        ? 'http://localhost:8080'
        : new URL('../api/v3', window.location.href).href;

    window.JAM_CONFIG = { API_URL: apiUrl };
})();
