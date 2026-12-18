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
};

const Map<BarTool, BarPhoto> kToolPhotos = {
  BarTool.hawthorne: BarPhoto('assets/bar/hawthorne.webp', 'Cocktailmarler', 'CC BY-SA 4.0'),
  BarTool.julep: BarPhoto('assets/bar/julep.webp', 'Mangomix', 'CC BY-SA 3.0'),
  BarTool.jigger: BarPhoto('assets/bar/jigger.webp', 'JuMiNi', 'CC BY-SA 3.0'),
};
