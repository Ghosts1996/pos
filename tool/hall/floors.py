"""Полы зала на выбор: пять рисунков в гамме кассы — графит, шоколад,
латунь, слоновая кость.

Мрамор (stone-*.webp) — отдельная картинка, здесь он не рисуется.
Картинки бесшовные, у каждой тёмная и светлая: под темы кассы.
Запуск: python3 tool/hall/floors.py — пишет assets/hall/ и копии для
веб-версии гостя (saas/guest-web/app/hall/) и кабинета (saas/console/hall/).
Новый пол — ещё и строка в kHallFloors (hall_floor.dart) и HALL_FLOORS
(hall-art.js, две копии).
"""
import os, sys
import numpy as np
from PIL import Image

N = 1536          # сторона картинки; на схеме — 1180 точек холста
SS = 2            # рисуем крупнее и уменьшаем: ровные края без ступенек
M = N * SS
PX = M / 1180     # точка холста
ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
OUT = os.environ.get('OUT')
Y, X = (np.mgrid[0:M, 0:M].astype(np.float32) + 0.5)


def rgb(h): return np.array([int(h[i:i + 2], 16) / 255 for i in (1, 3, 5)], np.float32)
def mix(a, b, t): return a + (b - a) * np.asarray(t, np.float32)[..., None]
def step(d, w=1.0): return np.clip(d / w + 0.5, 0, 1)


def noise(seed, soft):
    """Бесшовный шум: soft — насколько крупные пятна."""
    rng = np.random.default_rng(seed)
    fx, fy = np.meshgrid(np.fft.rfftfreq(M) * M, np.fft.fftfreq(M) * M)
    k = np.maximum(np.hypot(fx, fy), 1)
    f = np.fft.rfft2(rng.standard_normal((M, M))) / k ** soft
    f[0, 0] = 0
    n = np.fft.irfft2(f, s=(M, M))
    return (n / n.std()).astype(np.float32)


def rnd(i, j, seed):
    v = np.sin(i * 127.1 + j * 311.7 + seed * 74.7) * 43758.5453
    return (v - np.floor(v)).astype(np.float32)


def cut(noisy, i, j, seed):
    """Свой срез камня у каждой детали: тот же бесшовный шум, но со сдвигом."""
    oy, ox = (rnd(i, j, seed) * M).astype(int), (rnd(j, i, seed + 5) * M).astype(int)
    return noisy[(Y.astype(int) + oy) % M, (X.astype(int) + ox) % M]


def inlay(piece, warm, tone, lines, light, seed):
    """Инкрустация: две породы камня и латунь.

    piece — номера детали (у каждой свой срез камня), warm 0…1 — графитовый
    или шоколадный камень, tone — светлее или темнее, lines — латунь: список
    (расстояние до жилки, полуширина, сила). Пол — фон для столов: камень
    тихий, рисунок держат тонкие жилки; они блестят там, где повёрнуты к свету.
    """
    i, j = piece
    big, fine, grain = noise(seed, 1.55), noise(seed + 1, 1.15), noise(seed + 2, 0.5)
    vein = np.exp(-np.abs(big + fine * 0.55) / 0.055) + 0.55 * np.exp(-np.abs(fine * 0.9 - big * 0.7 + 0.6) / 0.04)
    body = big * 0.5 + fine * 0.5
    v, b = np.clip(cut(vein, i, j, seed), 0, 1), cut(body, i, j, seed)
    C = (dict(a=('#E8DFD0', '#F3EDE3', '#FDFBF7'), b=('#DDCEB8', '#EADFCD', '#F6EEE1'), va='#C4AE8B', vb='#B0905F') if light else
         dict(a=('#0D0B0A', '#171310', '#241E1A'), b=('#170F0A', '#241912', '#38281C'), va='#7A684F', vb='#A07C50'))
    t = np.clip(tone + b * (0.20 if light else 0.24) + (rnd(i, j, seed + 9) - 0.5) * 0.22 + grain * (0.035 if light else 0.05), -1, 1)
    def body_of(c):
        lo, mid, hi = (rgb(x) for x in c)
        return np.where(t[..., None] < 0, mix(mid, lo, -t), mix(mid, hi, t))
    a = mix(body_of(C['a']), body_of(C['b']), warm)
    a = mix(a, mix(np.broadcast_to(rgb(C['va']), a.shape), rgb(C['vb']), warm), v * (0.30 if light else 0.20))
    # Латунь: канавка с тенью, металл, блик по направлению к свету.
    mask, glint = np.zeros((M, M), np.float32), np.zeros((M, M), np.float32)
    for d, w, k in lines:
        m = (1 - step(np.abs(d) - w * PX, 1.5 * PX)) * k
        gy, gx = np.gradient(d)
        g = np.abs(gx * 0.80 + gy * 0.60) / np.maximum(np.hypot(gx, gy), 1e-4)
        take = m > mask
        mask, glint = np.where(take, m, mask), np.where(take, g ** 3, glint)
    shift = max(1, int(1.3 * PX))
    shade = np.clip(np.roll(mask, (shift, shift), (0, 1)) + np.roll(mask, (2 * shift, 2 * shift), (0, 1)) * 0.5, 0, 1)
    a = mix(a, rgb('#A98F68' if light else '#040302'), shade * (0.32 if light else 0.60))
    lit = np.clip(glint * 0.75 + 0.22 + noise(seed + 3, 1.9) * 0.20, 0, 1)
    brass = mix(rgb('#A88450' if light else '#7C5D32'), rgb('#DCC08D' if light else '#F0CE92'), lit)
    return mix(a, brass, mask * ((0.62 + 0.28 * lit) if light else (0.40 + 0.45 * lit)))



def fans(light):
    """Веера: чешуя, в каждой — раскрытый веер из чередующихся пластин."""
    n = 8; R = M / n / 2
    own = None
    row = np.floor(Y / R)
    for k in (2, 1, 0, -1):             # ближний ряд лежит поверх дальнего
        r = row + k
        off = np.mod(r, 2) * 0.5
        c = np.round(X / (2 * R) - off) + off
        d = np.hypot(X - c * 2 * R, Y - r * R)
        if own is None: own = (d, c, r, d < R)
        else:
            m = ~own[3] & (d < R)
            own = (np.where(m, d, own[0]), np.where(m, c, own[1]), np.where(m, r, own[2]), own[3] | m)
    d, c, r, _ = own
    px, py = X - c * 2 * R, (r * R + R * 0.98) - Y
    ang, far = np.arctan2(px, py), np.hypot(px, py)
    gap = np.pi / 11
    blade = np.round(ang / gap)
    ray = (ang / gap - blade)           # −0.5…0.5 внутри пластины
    rib = (0.5 - np.abs(ray)) * gap * far
    band = d > R * 0.84                 # ободок веера
    i, j = np.mod(c * 2, 2 * n) * 31 + np.where(band, 17, blade), np.mod(r, 2 * n)
    warm = np.where(band, 0.15, np.where(np.mod(blade, 2) == 0, 0.95, 0.45)).astype(np.float32)
    tone = np.where(band, -0.35, -0.55 + np.clip(far / R, 0, 1.6) * 0.48 - np.abs(ray) * 0.25)
    near = far < R * 0.30
    lines = [(d - R * 0.985, 0.95, 1.0), (d - R * 0.84, 0.45, 0.8), (np.where(band | near, 99, rib), 0.28, 0.5),
             (np.where(band, 99, far - R * 0.30), 0.40, 0.7), (np.where(band, 99, np.maximum(far - R * 0.13, 0)), 0.3, 0.75)]
    return inlay((i, j), np.where(near & ~band, 0.1, warm), tone, lines, light, 201)


def pattern(light):
    """Звёзды: восьмиконечные звёзды и кресты, в звезде — розетка."""
    n = 7; s = M / n; w = s / 2
    gi, gj = np.floor(X / s), np.floor(Y / s)
    u, v = (X / s - gi) * 2 - 1, (Y / s - gj) * 2 - 1
    au, av = np.abs(u), np.abs(v)
    T = 1 / np.sqrt(2)                  # концы соседних звёзд сходятся
    k8 = np.minimum(np.maximum(au, av), (au + av) * T)
    r = np.hypot(u, v) * w
    th = np.arctan2(v, u)
    sec = np.mod(np.round(th / (np.pi / 4)), 8)
    rose = r - w * (0.34 + 0.11 * np.cos(8 * th))
    star, inner = (k8 - T) * w, (k8 - T * 0.80) * w
    ci, cj = np.round(X / s), np.round(Y / s)
    cross = (np.abs(1 - au) + np.abs(1 - av)) * w
    out = star > 0
    i = np.where(out, np.mod(ci, n) + 40, gi * 9 + np.where(rose < 0, 20, np.where(inner > 0, 30, sec)))
    j = np.where(out, np.mod(cj, n), gj)
    warm = np.where(out, 0.05, np.where(rose < 0, 0.15, np.where(inner > 0, 0.25, 0.95)))
    tone = np.where(out, -0.45, np.where(rose < 0, -0.25, np.where(inner > 0, -0.30, 0.10)))
    off = np.float32(99)
    lines = [(star, 0.95, 1.0), (inner, 0.42, 0.75), (rose, 0.50, 0.85), (np.maximum(r - w * 0.075, 0), 0.3, 0.9),
             (np.where(out, np.abs(cross - 20 * PX), off), 0.40, 0.7), (np.where(out, np.maximum(cross - 9 * PX, 0), off), 0.3, 0.9)]
    return inlay((i, j), warm.astype(np.float32), tone, lines, light, 211)


def cubes(light):
    """Кубы: ромбы трёх пород складываются в объём."""
    nx, ny = 8, 10
    w, h = M / nx, M / ny
    best = None
    for k in (0, 1):
        r = np.round((Y / h - k) / 2) * 2 + k
        off = (k % 2) * 0.5
        c = np.round(X / w - off) + off
        dx, dy = (X - c * w) / w, (Y - r * h) / h * 0.8660254
        d = dx * dx + dy * dy
        if best is None: best = (d, c, r, dx, dy)
        else:
            m = d < best[0]
            best = tuple(np.where(m, a, b) for a, b in zip((d, c, r, dx, dy), best))
    _, c, r, dx, dy = best
    ax, ay = np.abs(dx), np.abs(dy)
    edge = (0.5 - np.maximum(ax, ax * 0.5 + ay * 0.8660254)) * w
    top = dy < -ax * 0.57735
    left = ~top & (dx < 0)
    face = np.where(top, 0, np.where(left, 1, 2))
    tone = np.where(top, 0.42 - (dy + 0.3) * 0.5, np.where(left, -0.95, -0.25) + (0.25 - dy) * 0.5)
    spoke = np.where(dy > 0, ax, 9) * w
    for sx in (-1, 1):
        on = (dx * sx > 0) & (dy < 0.02)
        spoke = np.minimum(spoke, np.where(on, np.abs(dx * sx * 0.5 + dy * 0.8660254) * w, 9 * w))
    warm = np.where(top, 0.95, np.where(left, 0.15, 0.55)).astype(np.float32)
    # Ромб в ромбе — тонкая жилка вдоль краёв каждой грани.
    frame = np.minimum(edge, spoke)
    lines = [(edge, 0.60, 0.95), (spoke, 0.50, 0.8), (np.where(top, frame - w * 0.085, 99), 0.28, 0.55)]
    return inlay((np.mod(c * 2, 2 * nx) * 3 + face, np.mod(r, ny)), warm, tone, lines, light, 221)


def deco(light):
    """Ар-деко: вытянутые ромбы; в одних восходит солнце, в других — огранка."""
    nx, ny = 6, 4
    w, h = M / nx, M / ny
    i, j = np.round(X / w), np.round(Y / h)
    u, v = (X / w - i) * 2, (Y / h - j) * 2
    far = np.abs(u) + np.abs(v) > 1      # соседний ромб — с серединой в углу клетки
    u2, v2 = np.where(far, u - np.sign(u), u), np.where(far, v - np.sign(v), v)
    m = np.abs(u2) + np.abs(v2)
    K = w * h / np.hypot(w, h) / 2       # доля ромба → точки картинки
    x, y = u2 * w / 2, v2 * h / 2
    ang, r = np.arctan2(y, x), np.hypot(x, y)
    n = 16; gap = 2 * np.pi / n
    k = np.round(ang / gap)
    ray = (ang / gap - k) * gap * r
    beam = np.mod(k, n)
    rim = m > 0.86
    quad = (u2 > 0) * 1 + (v2 > 0) * 2
    gem = m < 0.16
    i2 = np.mod(np.where(far, i + np.sign(u) * 0.5, i), nx) * 40 + np.where(rim, 33 + quad, np.where(far, quad, beam))
    j2 = np.mod(np.where(far, j + np.sign(v) * 0.5, j), ny)
    sunny = ~far & ~rim
    facet = np.array([-0.55, -0.05, 0.10, 0.45], np.float32)[quad]
    tone = np.where(rim, -0.45, np.where(far, facet * 0.8, -0.10 - np.clip(m, 0, 1) * 0.45 + np.where(beam % 2 == 0, 0.20, -0.05)))
    warm = np.where(rim, 0.05, np.where(far, 0.30, np.where(beam % 2 == 0, 0.95, 0.55))).astype(np.float32)
    off = np.float32(99)
    half = (np.mod(ang / gap, 1) - 0.5) * gap * r
    lines = [((m - 1) * K, 1.0, 1.0), ((m - 0.86) * K, 0.42, 0.8),
             (np.where(sunny & (r > 16 * PX), half, off), 0.28, 0.5), (np.where(sunny, r - 16 * PX, off), 0.45, 0.85), (np.where(sunny, np.maximum(r - 6 * PX, 0), off), 0.3, 0.95),
             (np.where(far & ~rim, np.minimum(np.abs(x), np.abs(y)), off), 0.28, 0.45), (np.where(far, (m - 0.48) * K, off), 0.38, 0.7), (np.where(far, np.maximum(m - 0.16, 0) * K, off), 0.3, 0.85)]
    return inlay((i2, j2), np.where(far & gem, 1, warm), tone, lines, light, 231)


def petals(light):
    """Лепестки: круги внахлёст дают цветы, между ними — огранённые квадраты."""
    n = 7; s = M / n
    gi, gj = np.floor(X / s), np.floor(Y / s)
    fx, fy = X / s - gi, Y / s - gj
    ds = np.sort(np.stack([np.hypot(fx - ox, fy - oy) for ox in (0, 1) for oy in (0, 1)]), 0)
    pet = (ds[1] - np.sqrt(0.5)) * s     # внутри двух кругов — лепесток
    cx, cy = fx - 0.5, fy - 0.5
    ax, ay = np.abs(cx), np.abs(cy)
    side = ax > ay                       # лепесток у боковой или у верхней стороны клетки
    vein = np.minimum(0.5 - ax, 0.5 - ay) * s
    along = np.where(side, ay, ax)
    sq = np.maximum(ax, ay)
    inside = pet < 0
    quad = (cx > 0) * 1 + (cy > 0) * 2
    half = np.where(side, cx > 0, cy > 0) * 1          # половинки лепестка — разные пластины
    pi = np.where(inside, np.where(side, np.mod(np.round(X / s), n), gi) * 7 + side * 3 + half, gi * 7 + quad + 60)
    pj = np.where(inside, np.where(side, gj, np.mod(np.round(Y / s), n)), gj)
    tone = np.where(inside, np.where(half == 1, 0.28, -0.12), np.array([-0.75, -0.50, -0.45, -0.20], np.float32)[quad])
    warm = np.where(inside, 0.95, 0.10).astype(np.float32)
    di = (ax + ay) * s
    bud = np.hypot(np.minimum(fx, 1 - fx), np.minimum(fy, 1 - fy)) * s
    off = np.float32(99)
    lines = [(pet, 0.85, 1.0), (np.where(inside & (along < 0.40), vein, off), 0.28, 0.55),
             (np.where(inside, off, di - 27 * PX), 0.42, 0.75), (np.where(inside, off, np.maximum(di - 8 * PX, 0)), 0.3, 0.9),
             (np.maximum(bud - 5 * PX, 0), 0.3, 1.0), (bud - 11 * PX, 0.45, 0.85)]
    return inlay((pi, pj), warm, tone, lines, light, 241)


def save(a, name, light):
    a = np.clip(a, 0, 1).reshape(N, SS, N, SS, 3).mean((1, 3))
    im = Image.fromarray((a * 255 + 0.5).astype(np.uint8), 'RGB')
    th = 'light' if light else 'dark'
    # В кабинете схема всегда светлая: её печатают на белом листе.
    dirs = [OUT] if OUT else [f'{ROOT}/{d}' for d in ('assets/hall', 'saas/guest-web/app/hall', *(['saas/console/hall'] if light else []))]
    for d in dirs: im.save(f'{d}/{name}-{th}.webp', quality=84, method=6)
    print(name, th, os.path.getsize(f'{dirs[0]}/{name}-{th}.webp') // 1024, 'КБ', flush=True)


if __name__ == '__main__':
    for draw in (fans, pattern, cubes, deco, petals):
        if sys.argv[1:] and draw.__name__ not in sys.argv[1:]: continue
        for light in (False, True): save(draw(light), draw.__name__, light)
