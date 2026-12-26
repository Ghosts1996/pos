"use strict";

/**
 * Залы демо-сети: два непохожих заведения.
 *
 * «Центр» — ресторан на Невском: первый этаж с баром, лестница на второй, где
 * кабинеты и лаунж, и летняя терраса с выходом в сад. «Набережная» — бистро
 * у воды: барный остров, винтовая лестница на антресоль и веранда-причал.
 *
 * Координаты — точки холста кассы (lib/utils/hall_layout.dart): столы — левый
 * верхний угол плитки 104, всё кратно половине шага сетки (13), чтобы при
 * правке в редакторе ничего не «прыгало». Двери и лестницы — как их хранит
 * касса (lib/models/hall_fixture.dart). Проверка — test.demo-halls.js.
 *
 * Чеки, брони и вызовы демо написаны для столов «Центра»; alias — как эти
 * столы называются в другом заведении.
 */

const BASIS = { width: 1000, height: 640, tile: 104 };

const door = (zone, x, y, shape, { angle = 0, mirror = false, len, text = "Дверь" } = {}) =>
  ({ zone, text, x, y, kind: "door", shape, angle, mirror, w: 13, len: len || (shape === "single" ? 78 : 104) });

/** Лестница по точкам холста, снизу вверх. */
function stairs(zone, points, { w = 104, text = "Лестница" } = {}) {
  const xs = points.map((p) => p[0]), ys = points.map((p) => p[1]);
  const x = Math.round((Math.min(...xs) + Math.max(...xs)) / 2), y = Math.round((Math.min(...ys) + Math.max(...ys)) / 2);
  return { zone, text, x, y, kind: "stairs", shape: "path", angle: 0, mirror: false, w, len: 156, points: points.flatMap(([a, b]) => [a - x, b - y]) };
}
const spiral = (zone, x, y, { len = 182, text = "Лестница", mirror = false } = {}) =>
  ({ zone, text, x, y, kind: "stairs", shape: "spiral", angle: 0, mirror, w: 78, len });
const note = (zone, text, x, y) => ({ zone, text, x, y });
const wall = (zone, points, closed = false) => ({ zone, points, closed });
const table = (zone, name, shape, seats, left, top, more = {}) => ({ name, zone, shape, seats, left, top, ...more });

const A = "1 этаж", B = "2 этаж", C = "Терраса";
const CENTER = {
  about: "Ресторан-лаунж на Невском: бар и зал на первом этаже, кабинеты и лаунж на втором, летняя терраса с выходом в сад. Доставка и самовывоз из приложения, оплата онлайн.",
  alias: {},
  tables: [
    table(A, "Бар", "bar", 6, 78, 52, { maxOpenSessions: 4 }),
    table(A, "Стол 1", "circle", 2, 468, 52),
    table(A, "Стол 2", "circle", 2, 624, 52),
    table(A, "Стол 3", "rect", 4, 806, 52),
    table(A, "Стол 4", "rect", 4, 78, 234),
    table(A, "Стол 5", "rect", 4, 234, 234),
    table(A, "Стол 6", "long", 6, 442, 234),
    table(A, "Стол 7", "oval", 6, 728, 234),
    table(A, "Диван 8", "corner", 8, 78, 494),
    table(A, "Стол 9", "long", 6, 390, 442),
    table(A, "Стол 10", "rect", 4, 728, 442),
    // Второй этаж: кабинеты за дверями, рядом — открытый лаунж.
    table(B, "Кабинет 1", "corner", 10, 78, 78, { rotation: 1 }),
    table(B, "Кабинет 2", "oval", 6, 442, 130),
    table(B, "Кабинет 3", "long", 8, 832, 78, { rotation: 1 }),
    table(B, "Лаунж 1", "circle", 2, 1118, 78),
    table(B, "Лаунж 2", "circle", 2, 1118, 416),
    table(B, "Лаунж 3", "long", 6, 78, 416),
    table(B, "Лаунж 4", "long", 6, 364, 416),
    table(B, "Лаунж 5", "rect", 4, 650, 416),
    table(B, "Лаунж 6", "rect", 4, 832, 416),
    table(B, "Лаунж 7", "oval", 6, 78, 598),
    table(B, "Лаунж 8", "circle", 2, 364, 598),
    table(B, "Лаунж 9", "circle", 2, 520, 598),
    table(B, "Лаунж 10", "rect", 4, 702, 598),
    // Терраса: двухместные вдоль стены, столы для компаний и диван.
    table(C, "Стол 11", "circle", 2, 78, 78),
    table(C, "Стол 12", "circle", 2, 234, 78),
    table(C, "Стол 13", "circle", 2, 754, 78),
    table(C, "Стол 14", "circle", 2, 936, 78),
    table(C, "Стол 15", "long", 6, 78, 286),
    table(C, "Стол 16", "oval", 6, 390, 286),
    table(C, "Стол 17", "corner", 8, 832, 260, { rotation: 2 }),
    table(C, "Стол 18", "circle", 2, 78, 468),
    table(C, "Стол 19", "circle", 2, 260, 468),
  ],
  walls: [
    wall(A, [[26, 26], [1300, 26], [1300, 780], [26, 780]], true),
    wall(A, [[1014, 26], [1014, 494], [1300, 494]]),
    wall(A, [[1014, 286], [1300, 286]]),
    wall(B, [[26, 26], [1300, 26], [1300, 780], [26, 780]], true),
    wall(B, [[26, 338], [1066, 338]]),
    wall(B, [[1274, 338], [1300, 338]]),
    wall(B, [[390, 26], [390, 338]]),
    wall(B, [[728, 26], [728, 338]]),
    wall(B, [[1040, 26], [1040, 338]]),
    // Перила террасы со срезанным углом; внизу — ступени в сад.
    wall(C, [[494, 624], [26, 624], [26, 26], [1144, 26], [1144, 494], [1014, 624], [650, 624]]),
  ],
  labels: [
    door(A, 598, 780, "double", { len: 130, text: "Вход" }),
    door(A, 26, 403, "slide", { angle: 90, text: "Терраса" }),
    door(A, 1014, 156, "single", { angle: 90 }),
    door(A, 1014, 390, "single", { angle: 90 }),
    note(A, "Кухня", 1157, 156),
    note(A, "WC", 1157, 390),
    note(A, "Хостес", 598, 676),
    stairs(A, [[936, 689], [1222, 689], [1222, 546]], { text: "2 этаж" }),
    door(B, 234, 338, "single"),
    door(B, 559, 338, "single"),
    door(B, 962, 338, "single", { mirror: true }),
    door(B, 1170, 338, "arch", { len: 182 }),
    stairs(B, [[936, 689], [1222, 689], [1222, 585]], { text: "Вниз, на 1 этаж" }),
    door(C, 559, 26, "slide", { angle: 180, len: 156, text: "В зал" }),
    stairs(C, [[572, 754], [572, 611]], { w: 130, text: "Сад" }),
  ],
};

const Z = "Зал", M = "Антресоль", W = "Веранда";
const RIVER = {
  about: "Бистро у воды на Университетской набережной: барный остров, камин и библиотека, тихая антресоль и веранда с видом на Неву. Доставка и самовывоз из приложения, оплата онлайн.",
  alias: {
    "Бар": "Барный остров", "Стол 1": "Окно 1", "Стол 2": "Окно 2", "Стол 3": "Окно 3", "Стол 4": "Камин 1", "Стол 5": "Камин 2",
    "Стол 6": "Общий стол", "Стол 7": "Семейный", "Диван 8": "Диван", "Стол 9": "Книги 1", "Стол 10": "Книги 2",
    "Кабинет 1": "Тихая", "Кабинет 2": "Балкон 1", "Кабинет 3": "Балкон 2", "Лаунж 4": "Балкон 3",
    "Стол 11": "Вода 1", "Стол 12": "Вода 2", "Стол 15": "Вода 4", "Стол 17": "Вода 5",
  },
  tables: [
    table(Z, "Окно 1", "circle", 2, 78, 78),
    table(Z, "Окно 2", "circle", 2, 78, 234),
    table(Z, "Окно 3", "rect", 4, 78, 390),
    table(Z, "Общий стол", "long", 8, 312, 78),
    table(Z, "Семейный", "oval", 6, 312, 234),
    table(Z, "Барный остров", "bar", 6, 286, 416, { maxOpenSessions: 4 }),
    table(Z, "Диван", "corner", 8, 78, 572),
    table(Z, "Камин 1", "rect", 4, 364, 598),
    table(Z, "Камин 2", "rect", 4, 520, 598),
    table(Z, "Книги 1", "long", 6, 702, 338),
    table(Z, "Книги 2", "rect", 4, 988, 338),
    table(Z, "Книги 3", "circle", 2, 754, 494),
    table(M, "Тихая", "corner", 10, 78, 78, { rotation: 1 }),
    table(M, "Балкон 1", "oval", 6, 494, 78),
    table(M, "Балкон 2", "long", 8, 754, 78),
    table(M, "Балкон 3", "long", 6, 78, 442),
    table(M, "Балкон 4", "circle", 2, 364, 442),
    table(M, "Балкон 5", "circle", 2, 520, 442),
    table(M, "Балкон 6", "rect", 4, 520, 260),
    table(W, "Вода 1", "circle", 2, 78, 78),
    table(W, "Вода 2", "circle", 2, 234, 78),
    table(W, "Вода 3", "circle", 2, 728, 78),
    table(W, "Вода 4", "long", 6, 208, 286),
    table(W, "Вода 5", "corner", 8, 884, 78, { rotation: 1 }),
    table(W, "Вода 6", "oval", 6, 520, 286),
    table(W, "Вода 7", "circle", 2, 780, 338),
  ],
  walls: [
    wall(Z, [[26, 26], [858, 26], [858, 260], [1196, 260], [1196, 832], [26, 832]], true),
    wall(Z, [[598, 26], [598, 260], [858, 260]]),
    wall(Z, [[936, 832], [936, 676], [1196, 676]]),
    wall(M, [[26, 26], [1014, 26], [1014, 624], [26, 624]], true),
    wall(M, [[416, 26], [416, 364], [26, 364]]),
    // Палуба над водой: углы срезаны, внизу — выход на причал.
    wall(W, [[26, 26], [1144, 26], [1144, 364], [988, 520], [182, 520], [26, 364]], true),
  ],
  labels: [
    door(Z, 1196, 546, "slide", { angle: 270, len: 130, text: "Вход" }),
    door(Z, 728, 260, "single"),
    door(Z, 1040, 676, "single", { angle: 180 }),
    door(Z, 416, 832, "double", { len: 130, text: "Веранда" }),
    note(Z, "Кухня", 728, 143),
    note(Z, "WC", 1066, 767),
    spiral(Z, 780, 702, { text: "Антресоль" }),
    door(M, 416, 195, "slide", { angle: 90 }),
    spiral(M, 858, 442, { mirror: true, text: "Вниз" }),
    door(W, 559, 26, "double", { angle: 180, len: 130, text: "В зал" }),
    door(W, 585, 520, "arch", { len: 156, text: "Причал" }),
  ],
};

/** Доли x/y стола: левый верхний угол / свободное место (холст минус плитка). */
function tableFraction(t) {
  const { w, h } = tableSize(t), round = (v) => Math.round(v * 10000) / 10000;
  return { x: round(t.left / (BASIS.width - w)), y: round(t.top / (BASIS.height - h)) };
}

function tableSize(t) {
  const cells = t.shape === "bar" ? 3 : ["long", "oval", "corner"].includes(t.shape) ? 2 : 1, side = BASIS.tile * cells;
  if (t.shape === "corner") return { w: side, h: side };
  return (t.rotation || 0) % 2 === 1 ? { w: BASIS.tile, h: side } : { w: side, h: BASIS.tile };
}

module.exports = { DEMO_HALLS: { center: CENTER, river: RIVER }, tableFraction, tableSize };
