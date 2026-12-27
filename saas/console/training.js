// Видеообучение: ролики сняты на настоящей кассе и в настоящем кабинете
// (вымышленное кафе), лежат на сайте (media/). Глава — нажатие, и ролик
// открывается сразу на нужной теме. Главы и секунды — из сборки роликов.
export const TRAINING = {
  staff: {
    title: 'Видеообучение персонала',
    text: 'Вся смена на кассе: вход по PIN, столы и заказ, кухня, оплата, брони, доставка, возврат. Покажите новому сотруднику в первый день.',
    copy: 'Скопировать ссылку для сотрудника',
    copied: 'Ссылка скопирована — отправьте её сотруднику',
    video: 'media/obuchenie-personala.mp4?v=10',
    poster: 'media/obuchenie-personala.jpg?v=10',
    length: '7:32',
    chapters: [
      [12, 'Вход по PIN-коду'],
      [30, 'Начать смену'],
      [54, 'Карта зала: что значат цвета'],
      [81, 'Стол одним нажатием'],
      [102, 'Гость зовёт'],
      [118, 'Открыть стол и подписать'],
      [135, 'Заказ из меню'],
      [159, 'Пожелание и «Позже»'],
      [179, 'На кухню и «Подано»'],
      [202, 'Время, пересадка, раздельный счёт'],
      [223, 'Оплата'],
      [248, 'Бонусы и чаевые'],
      [265, 'С собой и доставка'],
      [286, 'Кухня и бар'],
      [306, 'Брони'],
      [330, 'Лист ожидания'],
      [345, 'Касса и X-отчёт'],
      [363, 'История чеков и возврат'],
      [378, 'Бой посуды и журналы'],
      [400, 'Ассистент зала'],
      [416, 'Если что-то пошло не так'],
    ],
  },
  admin: {
    title: 'Видео для администратора',
    text: 'Как настроить ZalPOS с нуля: касса, меню, зал, оборудование, оплаты, доставка, боты, склад и бухгалтерия — что нажать и что вписать.',
    copy: 'Скопировать ссылку',
    copied: 'Ссылка скопирована',
    video: 'media/nastroyka-administratora.mp4?v=2',
    poster: 'media/nastroyka-administratora.jpg?v=2',
    length: '14:07',
    chapters: [
      [14, 'С чего начать'],
      [36, 'Подключить кассу'],
      [61, 'Сотрудники и права'],
      [83, 'Перенос данных'],
      [108, 'Меню и карточка блюда'],
      [134, 'Разделы по времени суток'],
      [155, 'Карта зала и коды столов'],
      [176, 'Профиль заведения'],
      [196, 'Обслуживание и депозиты'],
      [215, 'Звонки и сигналы'],
      [232, 'Подключение оборудования'],
      [256, 'Чековый принтер'],
      [279, 'Бегунки в цеха и облачная печать'],
      [300, 'Денежный ящик, весы, сканер'],
      [324, 'Онлайн-касса'],
      [353, 'Второе юрлицо и терминал'],
      [374, 'ЕГАИС и Честный знак'],
      [399, 'Онлайн-оплата гостей'],
      [419, 'Бонусы и скидки'],
      [439, 'Доставка и курьеры'],
      [460, 'Яндекс Еда и Купер'],
      [480, 'Заказ и бронь с сайта'],
      [497, 'Табло и киоск'],
      [515, 'Телефония'],
      [537, 'Боты в мессенджерах'],
      [558, 'Видеоконтроль'],
      [580, 'Склад и накладные'],
      [604, 'Прибыль, налоги, 1С'],
      [626, 'Другие программы'],
      [650, 'ИИ: где взять ключ'],
      [679, 'ИИ: вставить и проверить'],
      [706, 'ИИ: помощники в кассе'],
      [729, 'ИИ: как пользоваться'],
      [756, 'Приложение для гостей'],
      [775, 'Контроль и отчёты'],
      [797, 'Зарплата'],
      [816, 'Тариф и помощь'],
    ],
  },
  stock: {
    title: 'Видео про склад',
    text: 'Как завести продукт, принять товар по накладной и QR, вести долги поставщикам, списывать, собирать техкарты и проводить ревизию.',
    copy: 'Скопировать ссылку',
    copied: 'Ссылка скопирована',
    video: 'media/sklad.mp4?v=1',
    poster: 'media/sklad.jpg?v=1',
    length: '6:20',
    chapters: [
      [10, 'Как устроен склад'],
      [31, 'Новый продукт'],
      [53, 'Приход: сканером и вручную'],
      [79, 'Долг и оплата поставщику'],
      [109, 'Приход: по фото накладной'],
      [131, 'Приход: электронная накладная'],
      [158, 'Списание'],
      [183, 'Исправить ошибку'],
      [207, 'Техкарты'],
      [232, 'Заготовки'],
      [258, 'Разделка'],
      [281, 'Ревизия'],
      [306, 'Что заказать'],
      [328, 'Посуда'],
      [346, 'Сроки, фудкост и отчёты'],
    ],
  },
  buh: {
    title: 'Видео для бухгалтера',
    text: 'Прибыль за месяц, расходы, налоги и сроки, банковская выписка, проводки, закрытие периода, Excel и обмен с 1С.',
    copy: 'Скопировать ссылку для бухгалтера',
    copied: 'Ссылка скопирована — отправьте её бухгалтеру',
    video: 'media/buhgalteru.mp4?v=1',
    poster: 'media/buhgalteru.jpg?v=1',
    length: '4:02',
    chapters: [
      [9, 'Вход для бухгалтера'],
      [35, 'Прибыль за месяц'],
      [54, 'Расходы и платёжный календарь'],
      [77, 'Налоги: настройка'],
      [99, 'Налоги: сроки и бумаги'],
      [122, 'Банковская выписка'],
      [144, 'Проводки и баланс'],
      [167, 'Закрыть период'],
      [185, 'Excel и письмо бухгалтеру'],
      [207, 'Обмен с 1С'],
    ],
  },
};

const chaptersOf = (n) => `${n} ${n % 10 === 1 && n % 100 !== 11 ? 'глава' : n % 10 > 1 && n % 10 < 5 && (n % 100 < 12 || n % 100 > 14) ? 'главы' : 'глав'}`;
const clock = (s) => `${Math.floor(s / 60)}:${String(Math.floor(s % 60)).padStart(2, '0')}`;
const PLAY = '<svg viewBox="0 0 24 24"><path d="M8 5.5v13l10.5-6.5Z"/></svg>';

function chaptersHtml(id, esc) {
  return `<ol class="train-chapters">${TRAINING[id].chapters.map(([sec, name]) =>
    `<li><button type="button" class="train-ch" data-train="${id}" data-sec="${sec}"><span>${clock(sec)}</span>${esc(name)}</button></li>`).join('')}</ol>`;
}

/** Карточка ролика; open — список глав сразу раскрыт. */
export function trainingCardHtml(id, { esc, open = false }) {
  const v = TRAINING[id];
  return `<div class="card train-card" data-train-card="${id}">
    <button type="button" class="train-thumb" data-train="${id}" aria-label="Смотреть: ${esc(v.title)}">
      <img src="${esc(v.poster)}" alt="" loading="lazy" width="320" height="180">
      <span class="train-play" aria-hidden="true">${PLAY}</span>
      <span class="train-len">${v.length}</span>
    </button>
    <div class="train-body">
      <h3>${esc(v.title)}</h3>
      <p class="small muted">${esc(v.text)}</p>
      <div class="btn-row">
        <button type="button" class="btn btn-primary" data-train="${id}">Смотреть</button>
        <button type="button" class="btn btn-ghost" data-train-link="${id}">${esc(v.copy)}</button>
      </div>
    </div>
    <details class="train-more" data-keep="train-${id}"${open ? ' open' : ''}><summary>Содержание: ${chaptersOf(v.chapters.length)}</summary>${chaptersHtml(id, esc)}</details>
  </div>`;
}

/** Строка-ссылка на ролик там, где карточка заняла бы пол-экрана. */
export const trainingLinkHtml = (id, text, copy = false) =>
  `<p class="small muted train-link"><a href="#" data-train-open="${id}">${text}</a>, ${TRAINING[id].length}${copy ? ` <a href="#" class="train-copy" data-train-link="${id}">Скопировать ссылку</a>` : ''}</p>`;

/** Кнопки карточек на странице. */
export function bindTraining({ esc, uiDialog, toast }) {
  const play = (id, sec = 0) => {
    const v = TRAINING[id];
    const src = new URL(v.video, location.href).href;
    const closed = uiDialog({
      title: v.title,
      html: `<video class="train-video" src="${esc(src)}#t=${sec}" poster="${esc(v.poster)}" controls playsinline preload="metadata" autoplay></video>${chaptersHtml(id, esc)}`,
      ok: 'Закрыть', cancel: '',
    });
    const card = [...document.querySelectorAll('.zd-card')].pop();
    const video = card.querySelector('video');
    const items = [...card.querySelectorAll('.train-ch')];
    const mark = () => {
      const now = items.filter((b) => Number(b.dataset.sec) <= video.currentTime + 0.3).pop();
      items.forEach((b) => b.classList.toggle('on', b === now));
    };
    items.forEach((b) => { b.onclick = () => { video.currentTime = Number(b.dataset.sec); video.play().catch(() => {}); video.scrollIntoView({ block: 'nearest', behavior: 'smooth' }); mark(); }; });
    video.addEventListener('timeupdate', mark);
    mark();
    return closed;
  };
  document.querySelectorAll('[data-train-card] [data-train]').forEach((b) => { b.onclick = () => play(b.dataset.train, Number(b.dataset.sec) || 0); });
  document.querySelectorAll('[data-train-open]').forEach((b) => { b.onclick = (e) => { e.preventDefault(); play(b.dataset.trainOpen); }; });
  document.querySelectorAll('[data-train-link]').forEach((b) => {
    b.onclick = async (e) => {
      e.preventDefault();
      const v = TRAINING[b.dataset.trainLink];
      const url = new URL(v.video, location.href).href;
      try { await navigator.clipboard.writeText(url); toast(v.copied); } catch (_) { uiDialog({ title: 'Ссылка на видео', text: url, ok: 'Готово', cancel: '' }); }
    };
  });
}
