# Открытый API ZalPOS

API для своих программ заведения: бухгалтерии, сайта, BI-системы, интегратора. Только чтение.

## Ключ

Владелец заведения создаёт ключ: кабинет zalpos.ru → «Настройки» → «Открытый API» → «Создать ключ».
Ключ показывается один раз, его вид — `zp_<12 символов>_<32 символа>`. У точки до 5 активных ключей.
Отозванный ключ перестаёт работать сразу (не позже чем через минуту на всех серверах).

Ключ передаётся в заголовке:

```
Authorization: Bearer zp_XXXXXXXXXXXX_XXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXX
```

Ключ в адресе запроса не принимается: адреса попадают в журналы.

## Адрес

```
https://pii.zalpos.ru/saas/api/v1/<метод>
```

Ответ — JSON `{ "ok": true, "data": … }`, ошибка — `{ "error": "текст" }` с кодом 400, 401, 403, 404, 405 или 429.

## Методы

| Метод | Что отдаёт |
|---|---|
| `GET /venue` | id, название, код, часовой пояс, тип заведения, id сети |
| `GET /menu` | `categories` (id, name, order, kind, parentId, `serve` — часы подачи {from, to — минуты от полуночи, days — 1…7}, если раздел подают не весь день) и `items` (id, categoryId, name, price, available, description, weight, weightUnit, imageUrl, vat) |
| `GET /stoplist` | позиции, которые сейчас недоступны: id, name |
| `GET /stock` | остатки склада: id, name, category, unit, quantity, minQuantity, costPrice, active |
| `GET /sales?from=…&to=…` | закрытые чеки за период (отменённых заказов и объединённых счетов нет) |
| `GET /shifts?from=…&to=…` | закрытые смены с цифрами Z-отчёта |
| `GET /accounting?from=…&to=…[&basis=fiscal]` | продажи для 1С по дням (см. ниже) — одним ответом, без страниц; `basis=fiscal` — только чеки, пробитые на кассе (54-ФЗ), и возвраты по ним |

### Период

- `from`, `to` — дата `2026-11-01` (сутки по часовому поясу заведения, `to` включительно) или время ISO 8601 с поясом `2026-11-01T06:00:00+03:00` (`to` не включается).
- Без `to` — до текущего момента. Период — не больше 31 дня.

### Страницы

В ответе `/sales` и `/shifts` не больше 500 записей. Если записей больше, в ответе есть `next` — передайте его в следующем запросе как `cursor`, остальные параметры те же. `next: null` — это последняя страница. Записи идут по времени закрытия, без пропусков и повторов.

### Чек (`/sales`)

```json
{
  "id": "…", "openedAt": "2026-11-05T12:00:00.000Z", "closedAt": "2026-11-05T13:10:00.000Z",
  "table": "Стол 3", "guests": 2, "orderType": "hall", "source": null, "employeeId": "…",
  "items": [{ "menuItemId": "…", "name": "Суп", "qty": 2, "price": 350, "total": 700 }],
  "subtotal": 700, "discountPercent": 0, "paid": 700,
  "payments": { "cash": 500, "card": 0, "terminal": 200, "aggregator": 0, "comp": 0, "deposit": 0, "debt": 0 },
  "tips": { "cash": 50, "card": 0 },
  "withoutPayment": false, "training": false, "fiscal": true, "refunded": false, "refundedAt": null
}
```

В `payments` поле `deposit` — оплачено с депозита гостя (внесён заранее), `debt` — отдано в долг (гость заплатит позже). `orderType`: `hall` (зал), `takeaway`, `delivery`. `training: true` — учебный чек стажёра: без фискального чека и денег, в выручку не входит (пропускайте его при расчётах). У заказа агрегатора ещё есть поля `aggregator` и `aggregatorCommission` (%).

### Смена (`/shifts`)

`id`, `status`, `openedAt`, `closedAt`, `z`: number, salesCount, salesTotal, salesCash, salesCard, salesTerminal, salesAggregator, salesComp, discounts, refundsCount, refundsTotal, refundsCash, refundsCashless, unpaidCount, unpaidTotal, tipsCash, tipsCard, openingCash, deposits, payouts, collections, expectedCash, countedCash, leftCash.

### Для 1С (`/accounting`)

Те же цифры, что листы «1С» в выгрузке для бухгалтера (кабинет → «Бухгалтерия» → «Для бухгалтера»). Подходит для обработки загрузки «Отчёта о розничных продажах» в 1С.

- `retail` — продажи по дням: `date` (ДД.ММ.ГГГГ), `name` (номенклатура), `qty`, `price` (средняя цена со скидкой), `sum` (сумма со скидкой), `vat` («22%», «10%», «Без НДС» или `null` — ставка заведения), `kind` (`goods` — товар, `service` — услуга).
- `payments` — оплаты по дням: `date`, `cash`, `cashless` (карта, СБП, терминал), `aggregator`, `comp` (за счёт заведения), `total` (выручка дня = сумма `retail` за день).
- `nomenclature` — справочник: `name`, `unit` («шт»), `vat`, `kind`.

Возвраты, закрытые без оплаты и учебные чеки стажёра не входят. Скидка разнесена по строкам, копейки — в самую большую строку дня.

Пример: `curl -H "Authorization: Bearer zp_…" "https://pii.zalpos.ru/saas/api/v1/accounting?from=2026-11-01&to=2026-11-30"`

Если 1С не нужна «живая» загрузка, бухгалтер может получать ту же книгу Excel на почту сам — кабинет → «Бухгалтерия» → «Для бухгалтера» → «Отправлять бухгалтеру автоматически» (каждый день, неделю или месяц).

### GET /api/v1/ledger?from=ГГГГ-ММ&to=ГГГГ-ММ[&basis=fiscal]

`basis=fiscal` — бухгалтерия только по кассовым чекам (по умолчанию — все чеки, поле `basis` в ответе).

Бухгалтерия заведения (до 12 месяцев): `trial` — оборотно-сальдовая ведомость
(счёт, сальдо на начало Дт/Кт, обороты, сальдо на конец), `pnl` и `monthly` —
прибыли и убытки, `balance` — актив и пассив, `cashflow` — движение денег по
статьям, `allocation` — затраты по цехам. Для систем бюджетирования.

## Персональные данные

В ответах нет имён, телефонов, адресов и пожеланий гостей, а также имён сотрудников. Сотрудник передаётся только как `employeeId`.

## Лимиты

- 120 запросов в минуту на ключ.
- 30 неверных ключей в минуту с одного IP-адреса, после этого адрес ждёт минуту.

## Пример

```bash
curl -H "Authorization: Bearer $ZALPOS_KEY" \
  "https://pii.zalpos.ru/saas/api/v1/sales?from=2026-11-01&to=2026-11-07"
```

## Вебхуки (события сами)

Владелец добавляет адрес в Кабинет · «Настройки» → «Вебхуки» (до 5 на точку) и выбирает события. ZalPOS отправляет `POST` с JSON:

```json
{"id": "evt_…", "type": "order.closed", "createdAt": "2026-11-21T12:00:00.000Z", "venueId": "…", "data": { … }}
```

События и `data`:

| type | data |
|---|---|
| `order.closed` | чек — как в `/sales` |
| `order.refunded` | чек — как в `/sales`, `refunded: true` |
| `shift.closed` | смена — как в `/shifts` |
| `reservation.created`, `reservation.updated` | `id, status, startAt, durationMinutes, guests, tableId, table, source, guestConfirmed, createdAt` |
| `delivery.status` | `id, status, courierStage, courierNo, total, paidOnline, createdAt` |
| `stoplist.changed` | `id, name, available` |
| `stock.low` | `id, name, unit, quantity, minQuantity` |
| `review.created` | `id, rating, text` (телефоны и почты скрыты), `createdAt, sessionId, table, waiter` — без имени гостя |
| `ping` | кнопка «Проверить» в кабинете |

Заголовки: `X-ZalPOS-Event` (тип), `X-ZalPOS-Delivery` (id события — повтор приходит с тем же id, обрабатывайте один раз), `X-ZalPOS-Signature: t=<unix>,v1=<hex>`, где `v1 = HMAC-SHA256(секрет, "<t>.<тело запроса>")`. Секрет (`whsec_…`) показывается один раз при создании. Отбрасывайте запросы, где `t` старше 5 минут.

Ответьте `2xx` за 10 секунд. События идут на адрес **по одному и по порядку**: `order.refunded` никогда не придёт раньше `order.closed` того же чека, старый повтор — после свежих данных. В теле есть `seq` — номер, который только растёт (пропуски — норма): если сохраняете состояние, принимайте событие, когда его `seq` больше сохранённого для этого `data.id`.

Нет ответа, `5xx`, `401`, `403`, `404`, `429` — очередь стоит и повторяет то же событие через 1 мин, 5 мин, 30 мин и дальше раз в час; ничего не выбрасывается, обновление сервера очередь не теряет. `400`, `409`, `413`, `415`, `422` — вы отказались именно от этого события: повторяем его (1 мин, 5 мин, 30 мин, 2 ч, 6 ч) и придерживаем остальное о том же чеке, другие события идут дальше; после последнего отказа событие снимается. После 20 неудач подряд вебхук выключается, владельцу — сигнал в бот заведения; недошедшие события (до 15 дней) уйдут, когда его включат.

Касса работает и без интернета: `order.closed` и `shift.closed` могут прийти позже своего времени — `createdAt` события равен `closedAt`, то есть настоящему времени. Адрес — только внешний `https://` (внутренние сети и localhost запрещены). Персональных данных гостей в событиях нет. Учебные чеки (режим «Стажёр») не отправляются.

Проверка подписи (Node.js):

```js
const [t, v1] = sig.split(",").map((x) => x.split("=")[1]);
const ok = crypto.createHmac("sha256", SECRET).update(`${t}.${rawBody}`).digest("hex") === v1
  && Math.abs(Date.now() / 1000 - Number(t)) < 300;
```


## Коннекторы (приём данных)

Кабинет · «Настройки» → «Коннекторы» выдаёт адрес `https://pii.zalpos.ru/saas/api/v1/connect/<ключ>`
и секрет `csec_…` (показываются один раз). Запрос: `POST`, `Content-Type: application/json`,
до 64 КБ, `Authorization: Bearer <секрет>` или подпись `X-ZalPOS-Signature: t=<unix>,v1=<HMAC-SHA256(секрет, "t.тело")>`
(не старше 5 минут). Не больше 120 запросов в минуту.

| `type` | Тело | Что делает |
|---|---|---|
| `skud` | `code` (или `card`), `direction` in/out, `at` (ISO или unix), `door` | проход по карте; СКУД может слать и `GET ?card=…&dir=in` без заголовков |
| `pms` | `room`, `event` checkin/checkout, `checkout` (дата) | занятость номера (имена гостей не принимаются) |
| `expense` | `id`, `date` ГГГГ-ММ-ДД, `amount`, `category`, `title` | расход в «Прибыль и деньги» (повтор по `id` не задваивает) |
| `entry` | `id`, `date`, `debit`, `credit`, `amount`, `text` | проводка в «Бухгалтерию» (счета плана, не в закрытый период) |
| `ping` | — | проверка связи |

`GET …/connect/<ключ>/charges?room=214&from=ГГГГ-ММ-ДД&to=ГГГГ-ММ-ДД` (с секретом) — закрытые чеки
столов «Номер 214» (до 31 дня) для начисления на номер отеля.

Отправка из ZalPOS: события вебхуков + `finance.daily` (итоги дня) и `ledger.month` (итоги месяца по
счетам), тело — событие как есть или по шаблону с метками `{{data.paid}}`, `{{seq}}`; подпись `X-ZalPOS-Signature`. Порядок и
повторы — как у вебхуков. Если чек закрыли без связи и он пришёл позже, `finance.daily` за тот же `date` (и `ledger.month` за тот
же `month`) приходит ещё раз с `corrected: true` — замените прежние цифры, а не складывайте. Приём: повтор `expense` и `entry`
с тем же `id` не задваивается; у `skud` повтор узнаём по `eventId` или времени прохода, у `pms` запоздавший `checkin` (поле
`at`) не отменит более новый `checkout`.
