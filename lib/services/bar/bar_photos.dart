import 'bar_bible.dart';
import 'cocktails.dart';

/// Картинки атласа «Библии бармена» — единый студийный стиль на тёмном фоне
/// (лежат в приложении: assets/bar, работают без интернета). Бокалы —
/// студийные 3D-рендеры ZalPOS, инструменты — снимки, которые прислал
/// владелец платформы. Чужих фото с лицензиями больше нет, подпись автора
/// под картинкой не нужна.
class BarPhoto {
  final String asset;
  const BarPhoto(this.asset);
}

final Map<BarGlass, BarPhoto> kGlassPhotos = {
  for (final g in BarGlass.values) g: BarPhoto('assets/bar/${g.name}.webp'),
};

const Map<BarTool, BarPhoto> kToolPhotos = {
  BarTool.boston: BarPhoto('assets/bar/boston.webp'),
  BarTool.cobbler: BarPhoto('assets/bar/cobbler.webp'),
  BarTool.jigger: BarPhoto('assets/bar/jigger.webp'),
  BarTool.spoon: BarPhoto('assets/bar/spoon.webp'),
  BarTool.hawthorne: BarPhoto('assets/bar/hawthorne.webp'),
  BarTool.julep: BarPhoto('assets/bar/julep.webp'),
  BarTool.fine: BarPhoto('assets/bar/fine.webp'),
  BarTool.muddler: BarPhoto('assets/bar/muddler.webp'),
  BarTool.mixingGlass: BarPhoto('assets/bar/mixing_glass.webp'),
  BarTool.peeler: BarPhoto('assets/bar/peeler.webp'),
  BarTool.press: BarPhoto('assets/bar/press.webp'),
  BarTool.pourer: BarPhoto('assets/bar/pourer.webp'),
};
