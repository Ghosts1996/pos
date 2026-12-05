const { chromium } = require('playwright');
(async () => {
  const b = await chromium.launch();
  const p = await b.newPage({ viewport: { width: 1400, height: 1000 } });
  await p.setContent(`<html><body style="font-family: 'DejaVu Sans', Arial; font-size: 15px; padding: 30px; background: #fbfaf6">
  <div>Поставщик: ООО «Молочный край», ИНН 7701234567, г. Москва, ул. Ленина, 1</div>
  <div>Грузополучатель: ИП Иванов</div>
  <h3>ТОВАРНАЯ НАКЛАДНАЯ № 1245 от 03.12.2026</h3>
  <table border="1" cellspacing="0" cellpadding="4" style="border-collapse:collapse;width:100%">
  <tr><th>№</th><th>Наименование товара</th><th>Ед. изм.</th><th>Кол-во</th><th>Цена, руб.</th><th>Сумма без НДС</th><th>НДС</th><th>Сумма с НДС, руб.</th></tr>
  <tr><td>1</td><td>Молоко 3,2% 1 л</td><td>шт</td><td>12</td><td>81,82</td><td>981,82</td><td>10%</td><td>1 080,00</td></tr>
  <tr><td>2</td><td>Сливки 33% 1 л</td><td>шт</td><td>4</td><td>372,73</td><td>1 490,91</td><td>10%</td><td>1 640,00</td></tr>
  <tr><td>3</td><td>Сыр Пармезан</td><td>кг</td><td>2,5</td><td>1 636,36</td><td>4 090,91</td><td>10%</td><td>4 500,00</td></tr>
  <tr><td>4</td><td>Масло сливочное 82,5%</td><td>кг</td><td>3</td><td>818,18</td><td>2 454,55</td><td>10%</td><td>2 700,00</td></tr>
  <tr><td colspan="5">Итого</td><td>9 018,19</td><td></td><td>9 920,00</td></tr>
  </table><p>Всего наименований 4, на сумму 9 920,00 руб.</p></body></html>`);
  await p.screenshot({ path: process.argv[2] + '/inv1.png' });
  await b.close();
})();
