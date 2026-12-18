"use strict";
// Подкатегории меню («Пиво» → «Светлое»): у категории поле parentId — id
// раздела. Вложенность один уровень. Там, где категории показываются
// плоским списком (киоск, агрегаторы), подкатегория называется
// «Пиво · Светлое», чтобы «Светлое» не висело без раздела.

/** Название категории с разделом. cats — [{id, name, parentId}] или Map id → данные. */
function fullCategoryName(cat, cats) {
  const name = String((cat && cat.name) || "");
  const pid = cat && cat.parentId;
  if (!pid || pid === cat.id) return name;
  const byId = cats instanceof Map ? cats : new Map((cats || []).map((c) => [c.id, c]));
  const parent = byId.get(pid);
  if (!parent || parent.parentId) return name;
  return `${String(parent.name || "")} · ${name}`;
}

module.exports = { fullCategoryName };
