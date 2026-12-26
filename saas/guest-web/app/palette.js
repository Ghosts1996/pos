// Палитра веб-версии гостя из «Брендинга» — одна на app.js, кэш в
// index.html и table.html, чтобы все красили одинаково.
//
// Цвета владельца напрямую в CSS не подставляем: второстепенный цвет в
// пресетах тёмный и на тёмном фоне почти не виден, а светлые палитры давали
// бледные подписи и невидимые рамки. Всё выводится из фона и текста с
// проверкой контраста WCAG 2, как в lib/client/theme/kolibri_theme.dart.
//
// Классический скрипт без import/const — для старых браузеров Android.
(function () {
  // Гость видит только цвета заведения. Пока брендинг не загружен или
  // владелец какой-то цвет не задал — нейтральная палитра без оттенка
  // (как KolibriColors в lib/client/theme/kolibri_theme.dart), а не цвета
  // ZalPOS.
  var DEFAULT_BG = '#141414';
  var DEFAULT_TEXT = '#F2F2F2';
  var DARK_ON_PRIMARY = '#17110C';

  function isHex(c) {
    return typeof c === 'string' && /^#?([0-9a-f]{3}|[0-9a-f]{6})$/i.test(c.trim());
  }

  function hexToRgb(hex) {
    var h = String(hex).trim().replace('#', '');
    if (h.length === 3) h = h.charAt(0) + h.charAt(0) + h.charAt(1) + h.charAt(1) + h.charAt(2) + h.charAt(2);
    var num = parseInt(h, 16);
    return [(num >> 16) & 255, (num >> 8) & 255, num & 255];
  }

  function toHex(rgb) {
    return '#' + rgb.map(function (c) {
      var s = Math.max(0, Math.min(255, Math.round(c))).toString(16);
      return s.length === 1 ? '0' + s : s;
    }).join('');
  }

  /// t=0 → a, t=1 → b.
  function mix(a, b, t) {
    var A = hexToRgb(a);
    var B = hexToRgb(b);
    return toHex([0, 1, 2].map(function (i) { return A[i] + (B[i] - A[i]) * t; }));
  }

  function luminance(hex) {
    var ch = function (c) {
      var v = c / 255;
      return v <= 0.03928 ? v / 12.92 : Math.pow((v + 0.055) / 1.055, 2.4);
    };
    var rgb = hexToRgb(hex);
    return 0.2126 * ch(rgb[0]) + 0.7152 * ch(rgb[1]) + 0.0722 * ch(rgb[2]);
  }

  function contrast(a, b) {
    var la = luminance(a) + 0.05;
    var lb = luminance(b) + 0.05;
    return la > lb ? la / lb : lb / la;
  }

  /// Тот же оттенок, но читаемый на ВСЕХ фонах из backgrounds не хуже
  /// minRatio: сам color, если он уже подходит, иначе шаг за шагом
  /// смешанный с цветом текста.
  function readable(color, backgrounds, text, minRatio) {
    for (var step = 0; step <= 10; step++) {
      var c = step ? mix(color, text, step / 10) : color;
      var ok = backgrounds.every(function (bg) { return contrast(c, bg) >= minRatio; });
      if (ok) return c;
    }
    return text;
  }

  /// Мебель зала в цветах заведения: столы, стулья, диваны, пол и стены.
  /// Те же формулы — HallArt.brand в lib/widgets/hall_table_art.dart.
  function hallColors(bg, text, surface, brass, light, onColor) {
    var up = function (white, warm) { return mix(mix(bg, '#FFFFFF', white), brass, warm); };
    var down = function (dark, warm) { return mix(mix(bg, text, dark), brass, warm); };
    var wood = light ? mix(brass, text, 0.30) : mix(bg, brass, 0.56);
    var woodLow = light ? mix(brass, text, 0.52) : mix(bg, brass, 0.34);
    // Занятый — полированная латунь, свободный — тёмный камень с кантом.
    var busy = light ? wood : mix(brass, '#FFFFFF', 0.22);
    var busyLow = light ? woodLow : mix(brass, bg, 0.16);
    var idle = light ? mix(brass, '#FFFFFF', 0.60) : up(0.26, 0.05);
    var idleLow = light ? mix(brass, '#FFFFFF', 0.42) : up(0.16, 0.04);
    var chairOff = light ? down(0.26, 0.38) : up(0.38, 0.06);
    var onBusy = onColor(mix(busy, busyLow, 0.5));
    var picked = mix(text, brass, 0.06);
    return {
      ground: light ? down(0.05, 0.02) : mix(bg, '#000000', 0.22),
      floor: light ? mix(surface, '#FFFFFF', 0.6) : mix(mix(bg, '#000000', 0.10), brass, 0.05),
      wall: light ? mix(surface, '#FFFFFF', 0.9) : up(0.18, 0.14),
      // Грань стены: у белой — тёплая тень, у тёмной — почти чёрная.
      walledge: light ? mix(mix(surface, '#FFFFFF', 0.9), '#8A6A42', 0.42) : mix(up(0.18, 0.14), '#000000', 0.45),
      busy: busy, busylow: busyLow, wood: wood, woodlow: woodLow, idle: idle, idlelow: idleLow,
      picked: picked, pickedlow: mix(picked, bg, 0.14),
      onpicked: onColor(picked),
      chair: brass, chairoff: chairOff,
      sofa: light ? mix(brass, text, 0.12) : mix(bg, brass, 0.62),
      sofaback: light ? mix(brass, text, 0.42) : mix(bg, brass, 0.38),
      sofaoff: light ? down(0.05, 0.14) : mix(chairOff, idle, 0.25),
      sofaoffback: light ? down(0.18, 0.30) : mix(chairOff, bg, 0.40),
      textidle: readable(mix(text, idle, 0.12), [idle, idleLow], text, 4.5),
      sub: onBusy,
      ring: mix(brass, '#FFFFFF', 0.45),
      ringon: luminance(busy) > 0.3 ? onBusy : mix(brass, '#FFFFFF', 0.45),
      glow: mix(brass, '#FFFFFF', 0.35),
      brass: mix(brass, '#FFFFFF', light ? 0 : 0.15),
      // Камень пола и тень вдоль стен.
      stone: light ? 'light' : 'dark',
      shade: light ? '#735230' : '#000000',
      dim: light ? '.20' : '.50',
      lamp: light ? '#FFFFFF' : mix(brass, '#FFFFFF', 0.35),
      lampon: light ? '.40' : '.11',
      glowon: light ? '.46' : '.36',
    };
  }

  /// branding/config → { vars: {'--bg': …}, appName }.
  function brandPalette(b) {
    b = b || {};
    var bg = isHex(b.backgroundColor) ? b.backgroundColor.trim() : DEFAULT_BG;
    var text = isHex(b.textColor) ? b.textColor.trim() : (luminance(bg) > 0.4 ? '#1A1A1A' : DEFAULT_TEXT);
    // Слишком похожие фон и текст — откат на нейтральную пару целиком (та же
    // защита, что и в Android-приложении).
    if (contrast(bg, text) < 3.0) { bg = DEFAULT_BG; text = DEFAULT_TEXT; }
    // Нет основного цвета — нейтральный: цвет текста заведения.
    var primary = isHex(b.primaryColor) ? b.primaryColor.trim() : text;
    var light = luminance(bg) > 0.4;

    var surface, surface2, border;
    if (light) {
      // Светлая тема: карточки белее фона, поля ввода и рамки — чуть темнее
      // (осветлять и без того светлый фон — значит получить невидимые рамки).
      surface = mix(bg, '#FFFFFF', 0.55);
      surface2 = mix(bg, text, 0.05);
      border = mix(bg, text, 0.16);
    } else {
      surface = mix(bg, '#FFFFFF', 0.06);
      surface2 = mix(bg, '#FFFFFF', 0.10);
      border = mix(bg, '#FFFFFF', 0.16);
    }
    var surfaces = [bg, surface, surface2];

    // «Золото» — сумма бонусов, прогресс уровня, «доступно бонусов». Берём
    // второстепенный цвет владельца, только если он читается на фоне; иначе
    // основной (он и так фирменный акцент), и лишь в крайнем случае —
    // основной, подтянутый к цвету текста.
    var gold = null;
    var secondary = isHex(b.secondaryColor) ? b.secondaryColor : null;
    [secondary, primary].some(function (c) {
      if (!isHex(c)) return false;
      var ok = surfaces.every(function (s) { return contrast(c.trim(), s) >= 3; });
      if (ok) gold = c.trim();
      return ok;
    });
    if (!gold) gold = readable(primary, surfaces, text, 3);

    var primaryReadable = readable(primary, surfaces, text, 3);
    var muted = readable(mix(text, bg, 0.42), surfaces, text, 4.5);
    // Текст поверх цветной плашки — тёмный или светлый, что контрастнее.
    var onColor = function (c) { return contrast(c, '#FFFFFF') >= contrast(c, DARK_ON_PRIMARY) ? '#FFFFFF' : DARK_ON_PRIMARY; };
    // Кнопки вызова — цвет «Кнопки» из «Брендинга» (accentColor в кабинете
    // не задаётся и остаётся от настроек по умолчанию — его не берём).
    var accent = isHex(b.buttonColor) ? b.buttonColor.trim() : primary;
    var rgb = hexToRgb(bg);
    var vars = {
      '--bg': bg,
      '--text': text,
      '--surface': surface,
      '--surface-2': surface2,
      '--border': border,
      '--muted': muted,
      '--primary': primary,
      '--on-primary': onColor(primary),
      '--accent': accent,
      '--gold': gold,
      '--on-gold': onColor(gold),
      // Состояния — тоже из цветов заведения: успех — основной цвет,
      // предупреждение — «золото». Красный только у ошибок (app.css).
      '--success': primaryReadable,
      '--warning': gold,
      '--tabbar-bg': 'rgba(' + rgb[0] + ',' + rgb[1] + ',' + rgb[2] + ',.96)',
      '--inset': light ? 'rgba(0,0,0,.05)' : 'rgba(0,0,0,.25)',
    };
    var hall = hallColors(bg, text, surface, primaryReadable, light, onColor);
    Object.keys(hall).forEach(function (k) { vars['--ha-' + k] = hall[k]; });
    return { vars: vars, appName: b.appName || '' };
  }

  function applyBrandPalette(b) {
    var p = brandPalette(b);
    var css = document.documentElement.style;
    Object.keys(p.vars).forEach(function (k) { css.setProperty(k, p.vars[k]); });
    if (p.appName) document.title = p.appName;
    return p;
  }

  window.brandPalette = brandPalette;
  window.applyBrandPalette = applyBrandPalette;
})();
