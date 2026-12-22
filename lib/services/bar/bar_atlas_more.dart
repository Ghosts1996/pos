/// Атлас бармена по разделам: бокалы, графины, инструменты — с фото
/// (assets/bar, работают без интернета). Позиции с [glass] / [tool] — те же,
/// что в справочнике коктейлей (kGlassAtlas, kToolAtlas): к ним карточка
/// показывает коктейли. Остальные — дополнительные (фото владельца платформы).
library;

import 'bar_bible.dart';
import 'cocktails.dart';

class AtlasItem {
  /// Имя файла в assets/bar без расширения.
  final String asset;
  final String name;

  /// Объём или размер — может быть пустым.
  final String size;

  /// Для чего нужен.
  final String use;
  final BarGlass? glass;
  final BarTool? tool;
  const AtlasItem(this.asset, this.name, this.size, this.use, {this.glass, this.tool});

  String get path => 'assets/bar/$asset.webp';
}

class AtlasSection {
  final String title;
  final List<AtlasItem> items;
  const AtlasSection(this.title, this.items);
}

AtlasItem _g(BarGlass g) {
  final i = kGlassAtlas.firstWhere((x) => x.glass == g);
  return AtlasItem(g.name, g.label, i.volume, i.use, glass: g);
}

AtlasItem _t(BarTool t, String asset) {
  final i = kToolAtlas.firstWhere((x) => x.tool == t);
  return AtlasItem(asset, i.name, '', i.use, tool: t);
}

/// Бокалы — от коктейльных к пиву и подаче.
final List<AtlasSection> kGlassSections = [
  AtlasSection('Коктейли без льда', [
    _g(BarGlass.martini),
    _g(BarGlass.coupe),
    const AtlasItem('g_nicknora', 'Ник и Нора', '150–180 мл',
        'Маленькая чаша-тюльпан на ножке: Мартинес, Последнее слово, короткие «стир»-коктейли. Высокие края — меньше проливается.'),
    const AtlasItem('g_margarita', 'Бокал для маргариты', '250–350 мл',
        'Широкая ступенчатая чаша: Маргарита, фрозен-коктейли. Край удобно обмакнуть в соль или сахар.'),
    const AtlasItem('g_champagne_coupe', 'Купе для маргариты', '200–250 мл',
        'Современная подача Маргариты и сауэров: чаша-купе с солёным краем и долькой лайма.'),
  ]),
  AtlasSection('Со льдом и лонги', [
    _g(BarGlass.rocks),
    _g(BarGlass.highball),
    _g(BarGlass.collins),
    _g(BarGlass.hurricane),
    _g(BarGlass.tiki),
    _g(BarGlass.mug),
  ]),
  AtlasSection('Крепкое', [
    _g(BarGlass.shot),
    _g(BarGlass.snifter),
    const AtlasItem('g_glencairn', 'Гленкерн', '150–200 мл (наливают 30–50)',
        'Бокал для виски: тюльпан на толстом дне собирает аромат. Для дегустации односолодовых и рома.'),
    const AtlasItem('g_grappa', 'Бокал для граппы', '80–100 мл',
        'Узкий тюльпан на ножке: граппа, чача, фруктовые дистилляты — аромат без спиртового удара.'),
    const AtlasItem('g_sherry', 'Копита (херес, портвейн)', '100–120 мл',
        'Маленький тюльпан для крепленых вин: херес, портвейн, мадера. Наливают на треть.'),
    const AtlasItem('g_absinthe', 'Бокал для абсента', '150–200 мл',
        'Толстостенный, с утолщением внизу — это мерка абсента (30 мл); сверху доливают ледяную воду.'),
  ]),
  AtlasSection('Вино и игристое', [
    _g(BarGlass.wine),
    _g(BarGlass.flute),
  ]),
  AtlasSection('Пиво', [
    const AtlasItem('g_pint', 'Пинта (шейкер-пинта)', '470–570 мл',
        'Прямой стакан для лагера и эля. Его же используют как стеклянную часть бостонского шейкера.'),
    const AtlasItem('g_nonic', 'Пинта ноник', '570 мл',
        'Пинта с выпуклостью у края: не бьются при укладке, удобно держать. Английские эли, стауты, сидр.'),
    const AtlasItem('g_tulip', 'Тюльпан для пива', '400–500 мл',
        'Для ароматных сортов: бельгийские эли, IPA, сауэры. Сужение держит пену и аромат.'),
    const AtlasItem(
        'g_beermug', 'Пивная кружка', '500 мл', 'Толстое стекло с ручкой: лагер, пшеничное. Пиво не греется от руки.'),
  ]),
  AtlasSection('Горячее', [
    _g(BarGlass.irish),
    const AtlasItem('g_toddy', 'Кружка для глинтвейна', '300–350 мл',
        'Термостойкое стекло с ручкой: глинтвейн, грог, горячий пунш, Хот тодди.'),
  ]),
  AtlasSection('Саке', [
    const AtlasItem('g_sake', 'Токкури и тёко', '180–300 мл',
        'Керамический кувшин для саке и маленькая чашка. Саке подают охлаждённым или подогретым.'),
    const AtlasItem('g_ochoko', 'Чашки очоко', '30–60 мл',
        'Маленькие керамические чашки для саке: наливают друг другу, себе — не принято.'),
  ]),
  AtlasSection('Подача: графины и кувшины', [
    const AtlasItem('g_decanter', 'Декантер', '750 мл – 1,5 л',
        'Широкий графин для вина: вино «дышит», осадок старого вина остаётся в бутылке.'),
    const AtlasItem('g_pitcher', 'Питчер (кувшин)', '1–1,5 л',
        'Сангрия, лимонады, пунш на компанию. Наливать через носик, лёд — в кувшин.'),
    const AtlasItem(
        'g_jug', 'Глиняный кувшин', '1 л', 'Подача домашних лимонадов, морсов и сидра на стол — держит прохладу.'),
  ]),
];

/// Инструменты — по шагам работы за стойкой.
final List<AtlasSection> kToolSections = [
  AtlasSection('Смешивание', [
    _t(BarTool.boston, 'boston'),
    _t(BarTool.cobbler, 'cobbler'),
    _t(BarTool.mixingGlass, 'mixing_glass'),
    _t(BarTool.spoon, 'spoon'),
    _t(BarTool.muddler, 'muddler'),
  ]),
  AtlasSection('Процеживание', [
    _t(BarTool.hawthorne, 'hawthorne'),
    _t(BarTool.julep, 'julep'),
    _t(BarTool.fine, 'fine'),
  ]),
  AtlasSection('Отмер и розлив', [
    _t(BarTool.jigger, 'jigger'),
    _t(BarTool.pourer, 'pourer'),
    const AtlasItem(
        't_dasher', 'Даш-бутылка', '', 'Флакон с узким носиком: биттеры и настойки точно по каплям («даш»).'),
    const AtlasItem('t_atomizer', 'Атомайзер', '',
        'Распылитель: тонкий слой вермута, абсента или аромата на стенки бокала или поверх напитка.'),
    const AtlasItem('t_syrup_pump', 'Бутылка с дозатором', '',
        'Сиропы для кофе и лимонадов: одно нажатие — одна порция, без липких рук.'),
  ]),
  AtlasSection('Лёд', [
    const AtlasItem(
        't_ice_bucket', 'Ведёрко для льда', '', 'Держит лёд на станции; лёд берут совком или щипцами, не бокалом.'),
    const AtlasItem(
        't_ice_scoop', 'Совок для льда', '', 'Набрать лёд в бокал и шейкер. Бокалом лёд не черпают — сколы стекла.'),
    const AtlasItem('t_tongs', 'Щипцы для льда', '', 'Положить кубик или большой лёд в бокал, не касаясь руками.'),
    const AtlasItem('t_ice_pick', 'Нож-шило для льда', '', 'Колоть большой блок льда на куски и сферы.'),
    const AtlasItem('t_ice_fork', 'Вилка для льда', '', 'Три зубца: раскалывать блок льда ровнее, чем шилом.'),
    const AtlasItem('t_ice_crusher', 'Ледокол (дробилка)', '', 'Колотый лёд для джулепов, тики и фрозен-коктейлей.'),
    const AtlasItem('t_ice_ball', 'Пресс для шара льда', '',
        'Делает прозрачную сферу из куска льда: виски и Олд фэшн медленнее разбавляются.'),
  ]),
  AtlasSection('Цитрусы и украшения', [
    _t(BarTool.press, 'press'),
    _t(BarTool.peeler, 'peeler'),
    const AtlasItem('t_channel_knife', 'Нож-канавка', '', 'Длинная тонкая спираль цедры для украшения (твист).'),
    const AtlasItem('t_zester', 'Зестер', '', 'Мелкая стружка цедры поверх напитка.'),
    const AtlasItem(
        't_microplane', 'Микроплейн (тёрка)', '', 'Натереть мускатный орех, корицу, шоколад, цедру поверх пены.'),
    const AtlasItem('t_bar_knife', 'Барный нож', '',
        'Нарезать лимон, лайм, апельсин на дольки и кружки; зубчик на конце — поддеть.'),
    const AtlasItem('t_serrated_knife', 'Нож с зубчатым лезвием', '',
        'Ровно режет цитрусы и фрукты с плотной кожурой, не давит мякоть.'),
    const AtlasItem('t_board', 'Разделочная доска', '', 'Отдельная доска для фруктов бара — не та, что у кухни.'),
    const AtlasItem('t_rimmer', 'Риммер', '', 'Три яруса: сок, соль, сахар — быстро обмакнуть край бокала.'),
    const AtlasItem(
        't_condiment_tray', 'Контейнер для гарниров', '', 'Нарезанные дольки, ягоды, оливки — под крышкой, на льду.'),
    const AtlasItem(
        't_picks', 'Шпажки для украшений', '', 'Оливки, вишни, цедра на шпажке; хранить в стакане-подставке.'),
    const AtlasItem('t_tweezers', 'Барный пинцет', '', 'Аккуратно положить листик, цветок или цедру на напиток.'),
  ]),
  AtlasSection('Вино и игристое', [
    const AtlasItem(
        't_corkscrew', 'Штопор сомелье', '', 'Нож для фольги, спираль и двойной рычаг — открыть вино у гостя.'),
    const AtlasItem(
        't_opener', 'Открывашка (бар-блейд)', '', 'Плоская открывалка: быстро снять крышку с пива и лимонада.'),
    const AtlasItem('t_aerator', 'Аэратор', '', 'Насыщает вино воздухом прямо при розливе — быстрее декантера.'),
    const AtlasItem(
        't_stopper', 'Пробка для игристого', '', 'Закрыть начатую бутылку игристого: газ держится 1–2 дня.'),
    const AtlasItem(
        't_champagne_bucket', 'Ведро для шампанского', '', 'Бутылка во льду с водой охлаждается за 15–20 минут.'),
    const AtlasItem(
        't_decanter_dryer', 'Сушилка для декантера', '', 'Вымытый декантер сохнет вверх дном без разводов.'),
  ]),
  AtlasSection('Абсент', [
    const AtlasItem('t_absinthe_spoon', 'Ложка для абсента', '',
        'Дырчатая ложка на край бокала: на неё кладут сахар и капают воду.'),
    const AtlasItem(
        't_dripper', 'Капельница для абсента', '', 'Ставится на бокал: ледяная вода медленно капает через сахар.'),
    const AtlasItem('t_fountain', 'Фонтан для абсента', '',
        'Сосуд с ледяной водой и краниками: несколько бокалов сразу, ровная капля.'),
  ]),
  AtlasSection('Особые техники', [
    const AtlasItem('t_smoking_gun', 'Дымогенератор', '',
        'Окуривает коктейль или бокал щепой: аромат дыма в Олд фэшн, Манхэттене.'),
    const AtlasItem('t_torch', 'Горелка', '', 'Опалить цедру, карамелизовать сахар, поджечь веточку розмарина.'),
    const AtlasItem('t_siphon', 'Сифон', '', 'Газирует воду и делает пены и эспумы баллончиками N₂O / CO₂.'),
  ]),
  AtlasSection('Станция', [
    const AtlasItem(
        't_bar_mat', 'Барный коврик', '', 'Резиновый коврик: бокалы не скользят, проливы не растекаются по стойке.'),
    const AtlasItem('t_caddy', 'Органайзер', '', 'Салфетки, трубочки, шпажки под рукой в одном месте.'),
  ]),
];
