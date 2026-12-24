// Название и иконка для «Добавить на главный экран» — заведения, из «Брендинга».
// Телефон читает их сразу при открытии страницы, а app.js узнаёт заведение
// только после входа гостя: без этого файла ярлык назывался «Гость».
(function () {
  var GATEWAY = 'https://pii.zalpos.ru/saas';
  var slug = (location.hostname.split('.')[0] || '').trim();
  var KEY = 'homeName:' + slug;
  function apply(m) {
    if (!m || !m.name) return;
    document.title = m.name;
    var t = document.querySelector('meta[name="apple-mobile-web-app-title"]');
    if (t) t.content = m.name.length <= 16 ? m.name : m.short_name || m.name;
    var icons = (m.icons || []).filter(function (i) { return i.purpose !== 'maskable' && /^https?:/.test(i.src); });
    if (!icons.length) return;
    ['apple-touch-icon', 'icon'].forEach(function (rel) {
      var l = document.querySelector('link[rel="' + rel + '"]');
      if (l) l.href = icons[icons.length - 1].src;
    });
  }
  // В прошлый раз уже узнали — подставляем, не дожидаясь сети.
  try { apply(JSON.parse(localStorage.getItem(KEY) || 'null')); } catch (_) {}
  var url = GATEWAY + '/guestManifest?slug=' + encodeURIComponent(slug) + '&origin=' + encodeURIComponent(location.origin);
  var link = document.querySelector('link[rel="manifest"]');
  if (link) link.href = url;
  fetch(url).then(function (r) { return r.ok ? r.json() : null; }).then(function (m) {
    // Нет такого заведения — общий манифест; app.js сам объяснит, что не так.
    if (!m) { if (link && link.href === url) link.href = 'manifest.webmanifest'; return; }
    apply(m);
    try { localStorage.setItem(KEY, JSON.stringify(m)); } catch (_) {}
  }).catch(function () {});
})();
