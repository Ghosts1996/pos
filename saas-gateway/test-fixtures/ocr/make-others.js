const { chromium } = require('playwright');
(async () => {
  const out = process.argv[2];
  const b = await chromium.launch();
  const p = await b.newPage({ viewport: { width: 900, height: 1100 } });
  await p.setContent(`<html><body style="font-family: Georgia, serif; font-size: 20px; padding: 40px; background: #f4ecdc; color:#2a2018">
  <h1 style="text-align:center;letter-spacing:4px">КАФЕ «ЛИПА»</h1>
  <h2>ЗАВТРАКИ</h2>
  <div style="display:flex;justify-content:space-between"><span>Сырники со сметаной, 180 г</span><span>390 ₽</span></div>
  <div style="font-size:15px;font-style:italic">творог, сметана, ягодный соус</div>
  <div style="display:flex;justify-content:space-between"><span>Омлет с ветчиной, 250 г</span><span>450 ₽</span></div>
  <div style="display:flex;justify-content:space-between"><span>Каша овсяная с бананом, 300 г</span><span>290 ₽</span></div>
  <h2>САЛАТЫ</h2>
  <div style="display:flex;justify-content:space-between"><span>Цезарь с курицей, 240 г</span><span>520 ₽</span></div>
  <div style="display:flex;justify-content:space-between"><span>Греческий, 230 г</span><span>430 ₽</span></div>
  <h2>НАПИТКИ</h2>
  <div style="display:flex;justify-content:space-between"><span>Капучино 0,3 л</span><span>240 ₽</span></div>
  <div style="display:flex;justify-content:space-between"><span>Лимонад домашний 1 л</span><span>590 ₽</span></div>
  </body></html>`);
  await p.screenshot({ path: out + '/menu1.png' });
  // Банка табака — сторона с надписями
  await p.setViewportSize({ width: 600, height: 600 });
  await p.setContent(`<html><body style="margin:0;background:#111;display:flex;align-items:center;justify-content:center;height:100vh">
  <div style="width:420px;height:420px;border-radius:50%;background:#1d1d1d;color:#fff;font-family:Arial;text-align:center;display:flex;flex-direction:column;justify-content:center">
  <div style="font-size:54px;font-weight:900;letter-spacing:3px">BLACK BURN</div>
  <div style="font-size:30px;margin-top:20px;background:#e9c43a;color:#111;padding:8px">Супер кислый</div>
  <div style="font-size:18px;margin-top:10px">табак для кальяна с ароматом «Лимон»</div>
  </div></body></html>`);
  await p.screenshot({ path: out + '/can1.png' });
  // План зала
  await p.setViewportSize({ width: 1000, height: 640 });
  await p.setContent(`<html><body style="margin:0;background:#fff;font-family:Arial">
  <svg width="1000" height="640"><rect x="20" y="20" width="960" height="600" fill="none" stroke="#000" stroke-width="6"/>
  ${[[120,120,1],[300,120,2],[480,120,3],[660,120,4],[120,330,5],[300,330,6],[480,330,7],[660,330,8],[860,500,9]].map(([x,y,n])=>`<rect x="${x}" y="${y}" width="90" height="90" fill="none" stroke="#000" stroke-width="3"/><text x="${x+45}" y="${y+58}" font-size="34" text-anchor="middle">${n}</text>`).join('')}
  <text x="120" y="560" font-size="28">Бар</text><text x="820" y="80" font-size="28">Вход</text></svg></body></html>`);
  await p.screenshot({ path: out + '/hall1.png' });
  await b.close();
})();
