import 'bar_bible.dart';
import 'cocktails.dart';

/// Фото для атласа «Библии бармена» — снимки со свободными лицензиями
/// из Wikimedia Commons (лежат в приложении: assets/bar, работают без
/// интернета). Лицензии CC BY / CC BY-SA требуют указать автора и
/// лицензию — подпись показывается под фото. Где хорошего свободного
/// снимка нет — рисунок (bar_atlas.dart).
class BarPhoto {
  final String asset;
  final String author;
  final String license;
  const BarPhoto(this.asset, this.author, this.license);

  String get credit => 'Фото: $author · $license · Wikimedia Commons';
}

const Map<BarGlass, BarPhoto> kGlassPhotos = {
  BarGlass.martini: BarPhoto('assets/bar/martini.webp', 'Evan-Amos', 'общественное достояние'),
  BarGlass.rocks: BarPhoto('assets/bar/rocks.webp', 'Andreas Argirakis', 'CC BY-SA 3.0'),
  BarGlass.flute: BarPhoto('assets/bar/flute.webp', 'Stilfehler', 'CC BY-SA 3.0'),
  BarGlass.snifter: BarPhoto('assets/bar/snifter.webp', 'Didier Descouens', 'CC BY-SA 3.0'),
  BarGlass.hurricane: BarPhoto('assets/bar/hurricane.webp', 'Jan Lehnen', 'CC BY-SA 4.0'),
  BarGlass.tiki: BarPhoto('assets/bar/tiki.webp', 'Achim Schleuning', 'CC BY-SA 4.0'),
  BarGlass.irish: BarPhoto('assets/bar/irish.webp', 'jules / stone soup', 'CC BY 2.0'),
  BarGlass.wine: BarPhoto('assets/bar/wine.webp', 'Ryan Salsbury', 'CC BY-SA 3.0'),
  BarGlass.highball: BarPhoto('assets/bar/highball.webp', 'HisSpaceResearch', 'общественное достояние'),
  BarGlass.collins: BarPhoto('assets/bar/collins.webp', 'FrozenMan', 'общественное достояние'),
  BarGlass.shot: BarPhoto('assets/bar/shot.webp', 'Kelly Martin', 'CC BY-SA 2.5'),
  BarGlass.mug: BarPhoto('assets/bar/mug.webp', 'Gordito1869', 'CC BY-SA 4.0'),
};

const Map<BarTool, BarPhoto> kToolPhotos = {
  BarTool.hawthorne: BarPhoto('assets/bar/hawthorne.webp', 'Cocktailmarler', 'CC BY-SA 4.0'),
  BarTool.julep: BarPhoto('assets/bar/julep.webp', 'Mangomix', 'CC BY-SA 3.0'),
  BarTool.jigger: BarPhoto('assets/bar/jigger.webp', 'JuMiNi', 'CC BY-SA 3.0'),
  BarTool.boston: BarPhoto('assets/bar/boston.webp', 'SKopp', 'CC BY 4.0'),
  BarTool.cobbler: BarPhoto('assets/bar/cobbler.webp', 'Clément Bucco-Lechat', 'CC BY-SA 3.0'),
  BarTool.spoon: BarPhoto('assets/bar/spoon.webp', 'Malkoitrek H2O', 'CC BY-SA 3.0'),
  BarTool.fine: BarPhoto('assets/bar/fine.webp', 'Mark Kobayashi-Hillary', 'CC BY 2.0'),
  BarTool.muddler: BarPhoto('assets/bar/muddler.webp', 'Dave Catania', 'общественное достояние'),
  BarTool.mixingGlass: BarPhoto('assets/bar/mixing_glass.webp', 'ks aka 98', 'общественное достояние'),
  BarTool.peeler: BarPhoto('assets/bar/peeler.webp', 'Anna Frodesiak', 'общественное достояние'),
  BarTool.press: BarPhoto('assets/bar/press.webp', 'Ahecht', 'CC BY-SA 4.0'),
};
