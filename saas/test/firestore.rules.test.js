/**
 * Обязательный тест изоляции: пользователь Tenant A не
 * должен читать/писать данные Tenant B, и наоборот — для гостя, для
 * персонала разных ролей и для попытки создать/сменить себе tenant в обход
 * бэкенда. Плюс супер-админ должен видеть оба.
 *
 * Запуск:
 *   cd saas/test && npm i
 *   npx firebase emulators:exec --project hookah-saas-rules-test \
 *     --only firestore "npm test"
 */
const { initializeTestEnvironment, assertSucceeds, assertFails } = require("@firebase/rules-unit-testing");
const { setDoc, doc, getDoc, getDocs, collection, deleteDoc, updateDoc, query, where, orderBy, limit, serverTimestamp, Timestamp } = require("firebase/firestore");
const fs = require("fs");
const path = require("path");
const assert = require("assert");

const PROJECT_ID = "hookah-saas-rules-test";

let testEnv;

before(async () => {
  testEnv = await initializeTestEnvironment({
    projectId: PROJECT_ID,
    firestore: {
      rules: fs.readFileSync(path.join(__dirname, "..", "firestore.rules"), "utf8"),
      host: "127.0.0.1",
      port: 8080,
    },
  });
});

after(async () => {
  if (testEnv) await testEnv.cleanup();
});

afterEach(async () => {
  await testEnv.clearFirestore();
});

/** Заводит фиксацию: два заведения (A, B), их владельцев и по одному столу
 *  в каждом — в обход правил (админ-доступ эмулятора), как и положено для
 *  подготовки данных перед тестом самих правил. */
async function seedTwoTenants() {
  await testEnv.withSecurityRulesDisabled(async (ctx) => {
    const db = ctx.firestore();
    await setDoc(doc(db, "tenants/tenantA"), { name: "Lounge A", slug: "lounge-a", status: "active" });
    await setDoc(doc(db, "tenants/tenantB"), { name: "Lounge B", slug: "lounge-b", status: "active" });

    await setDoc(doc(db, "tenantMembers/tenantA_ownerA"), {
      tenantId: "tenantA", userId: "ownerA", role: "owner", status: "active",
    });
    await setDoc(doc(db, "tenantMembers/tenantB_ownerB"), {
      tenantId: "tenantB", userId: "ownerB", role: "owner", status: "active",
    });

    await setDoc(doc(db, "tenants/tenantA/tables/table1"), { name: "Стол A1", x: 0.2, y: 0.3 });
    await setDoc(doc(db, "tenants/tenantB/tables/table1"), { name: "Стол B1", x: 0.4, y: 0.5 });

    await setDoc(doc(db, "tenants/tenantA/sessions/sess1"), { status: "active", tableId: "table1" });
    await setDoc(doc(db, "tenants/tenantB/sessions/sess1"), { status: "active", tableId: "table1" });

    // Гости: guestA привязан к tenantA (есть свой профиль clients там),
    // guestB — к tenantB. Оба анонимны, оба — валидные аккаунты одного и
    // того же Firebase-проекта платформы.
    await setDoc(doc(db, "tenants/tenantA/clients/guestA"), { name: "Гость A", activeSessionId: "" });
    await setDoc(doc(db, "tenants/tenantB/clients/guestB"), { name: "Гость B", activeSessionId: "" });

    await setDoc(doc(db, "superAdmins/root"), { since: new Date().toISOString() });
  });
}

function ctxFor(uid) {
  return testEnv.authenticatedContext(uid).firestore();
}

describe("Изоляция арендаторов — сотрудники", () => {
  beforeEach(seedTwoTenants);

  it("owner A читает столы своего заведения", async () => {
    const db = ctxFor("ownerA");
    await assertSucceeds(getDoc(doc(db, "tenants/tenantA/tables/table1")));
  });

  it("owner A НЕ читает столы заведения B", async () => {
    const db = ctxFor("ownerA");
    await assertFails(getDoc(doc(db, "tenants/tenantB/tables/table1")));
  });

  it("owner A НЕ может править чек заведения B", async () => {
    const db = ctxFor("ownerA");
    await assertFails(updateDoc(doc(db, "tenants/tenantB/sessions/sess1"), { status: "closed" }));
  });

  it("owner A НЕ может удалить стол заведения B", async () => {
    const db = ctxFor("ownerA");
    await assertFails(deleteDoc(doc(db, "tenants/tenantB/tables/table1")));
  });

  it("owner B симметрично не видит данные A", async () => {
    const db = ctxFor("ownerB");
    await assertSucceeds(getDoc(doc(db, "tenants/tenantB/tables/table1")));
    await assertFails(getDoc(doc(db, "tenants/tenantA/tables/table1")));
  });

  it("посторонний авторизованный пользователь без членства нигде ничего не видит", async () => {
    const db = ctxFor("stranger");
    await assertFails(getDoc(doc(db, "tenants/tenantA/tables/table1")));
    await assertFails(getDoc(doc(db, "tenants/tenantB/tables/table1")));
  });

  it("супер-админ читает оба заведения", async () => {
    const db = ctxFor("root");
    await assertSucceeds(getDoc(doc(db, "tenants/tenantA/tables/table1")));
    await assertSucceeds(getDoc(doc(db, "tenants/tenantB/tables/table1")));
  });
});

describe("Заказы доставки из приложения", () => {
  beforeEach(async () => {
    await seedTwoTenants();
    await testEnv.withSecurityRulesDisabled(async (ctx) => {
      const db = ctx.firestore();
      await setDoc(doc(db, "tenants/tenantA/clients/guestA2"), { name: "Другой гость" });
      await setDoc(doc(db, "tenants/tenantA/sessions/appOrder"), {
        status: "active", tableId: "takeaway", source: "app", clientUid: "guestA", orderType: "delivery",
      });
      await setDoc(doc(db, "tenants/tenantA/sessions/cashierOrder"), {
        status: "active", tableId: "takeaway", clientUid: "guestA", orderType: "delivery",
      });
    });
  });

  it("гость видит свой заказ из приложения и находит его запросом", async () => {
    const db = ctxFor("guestA");
    await assertSucceeds(getDoc(doc(db, "tenants/tenantA/sessions/appOrder")));
    await assertSucceeds(getDocs(query(collection(db, "tenants/tenantA/sessions"),
      where("clientUid", "==", "guestA"), where("source", "==", "app"))));
  });

  it("чужой заказ, заказ кассы и правка — нельзя", async () => {
    await assertFails(getDoc(doc(ctxFor("guestA2"), "tenants/tenantA/sessions/appOrder")));
    await assertFails(getDoc(doc(ctxFor("guestA"), "tenants/tenantA/sessions/cashierOrder")));
    await assertFails(updateDoc(doc(ctxFor("guestA"), "tenants/tenantA/sessions/appOrder"), { deliveryStatus: "done" }));
    await assertFails(getDoc(doc(ctxFor("guestB"), "tenants/tenantA/sessions/appOrder")));
  });
});

describe("Изоляция арендаторов — гости", () => {
  beforeEach(seedTwoTenants);

  it("гость A видит меню/зал/афишу своего заведения (через isTenantGuest)", async () => {
    const db = ctxFor("guestA");
    await assertSucceeds(getDoc(doc(db, "tenants/tenantA/tables/table1")));
  });

  it("гость A НЕ видит зал/чек чужого заведения B, хотя авторизован в том же проекте", async () => {
    const db = ctxFor("guestA");
    await assertFails(getDoc(doc(db, "tenants/tenantB/tables/table1")));
    await assertFails(getDoc(doc(db, "tenants/tenantB/sessions/sess1")));
  });

  it("гость A не может создать вызов персонала в заведении B", async () => {
    const db = ctxFor("guestA");
    await assertFails(
      setDoc(doc(db, "tenants/tenantB/waiterCalls/call1"), { clientUid: "guestA", type: "waiter" })
    );
  });

  it("анонимный пользователь без профиля clients ни в одном заведении не видит меню", async () => {
    const db = ctxFor("freshAnon");
    await assertFails(getDoc(doc(db, "tenants/tenantA/menuItems/item1")));
    await assertFails(getDoc(doc(db, "tenants/tenantB/menuItems/item1")));
  });
});

describe("Тариф без приложения гостя", () => {
  beforeEach(seedTwoTenants);

  async function turnGuestAppOff(tenantId) {
    await testEnv.withSecurityRulesDisabled(async (ctx) => {
      await updateDoc(doc(ctx.firestore(), `tenants/${tenantId}`), { guestAppOff: true });
    });
  }

  it("гость не видит меню и зал, если приложения гостя нет в тарифе", async () => {
    await turnGuestAppOff("tenantA");
    const db = ctxFor("guestA");
    await assertFails(getDoc(doc(db, "tenants/tenantA/tables/table1")));
    await assertFails(getDoc(doc(db, "tenants/tenantA/menuItems/item1")));
  });

  it("и не может позвать персонал или сделать заказ", async () => {
    await turnGuestAppOff("tenantA");
    const db = ctxFor("guestA");
    await assertFails(setDoc(doc(db, "tenants/tenantA/waiterCalls/call1"), { clientUid: "guestA", type: "waiter", sessionId: "sess1" }));
    await assertFails(setDoc(doc(db, "tenants/tenantA/guestOrders/o1"), { clientUid: "guestA", status: "new", sessionId: "sess1", items: [{ id: "x" }] }));
  });

  it("персонал заведения работает как обычно", async () => {
    await turnGuestAppOff("tenantA");
    await assertSucceeds(getDoc(doc(ctxFor("ownerA"), "tenants/tenantA/tables/table1")));
  });

  it("гость другого заведения не затронут", async () => {
    await turnGuestAppOff("tenantA");
    await assertSucceeds(getDoc(doc(ctxFor("guestB"), "tenants/tenantB/tables/table1")));
  });

  it("возможности тарифа читает кто угодно, а пишет только сервер", async () => {
    await testEnv.withSecurityRulesDisabled(async (ctx) => {
      await setDoc(doc(ctx.firestore(), "tenants/tenantA/public/features"), { guestApp: false, ai: false, maxEmployees: 5 });
    });
    await assertSucceeds(getDoc(doc(testEnv.unauthenticatedContext().firestore(), "tenants/tenantA/public/features")));
    await assertFails(setDoc(doc(ctxFor("ownerA"), "tenants/tenantA/public/features"), { guestApp: true, ai: true, maxEmployees: 0 }));
    await assertFails(updateDoc(doc(ctxFor("ownerA"), "tenants/tenantA"), { guestAppOff: false }));
  });
});

describe("Нельзя обойти бэкенд для создания/эскалации tenant", () => {
  beforeEach(seedTwoTenants);

  it("клиент не может создать себе tenant напрямую (только Cloud Function)", async () => {
    const db = ctxFor("randomUser");
    await assertFails(
      setDoc(doc(db, "tenants/hackedTenant"), { name: "Free tenant", status: "active" })
    );
  });

  it("owner не может назначить себя владельцем другого заведения (role owner запрещена клиенту)", async () => {
    const db = ctxFor("ownerA");
    await assertFails(
      setDoc(doc(db, "tenantMembers/tenantB_ownerA"), {
        tenantId: "tenantB", userId: "ownerA", role: "owner", status: "active",
      })
    );
  });

  it("owner A не заводит себе членство в B, подменив tenantId в теле документа", async () => {
    const db = ctxFor("ownerA");
    await assertFails(
      setDoc(doc(db, "tenantMembers/tenantB_ownerA"), {
        tenantId: "tenantA", userId: "ownerA", role: "employee", status: "active",
      })
    );
    await assertFails(
      setDoc(doc(db, "tenantMembers/tenantB_someone"), {
        tenantId: "tenantA", userId: "someone", role: "manager", status: "active",
      })
    );
  });

  it("рядовой employee не может повысить себя до admin", async () => {
    await testEnv.withSecurityRulesDisabled(async (ctx) => {
      await setDoc(ctx.firestore().doc("tenantMembers/tenantA_empA"), {
        tenantId: "tenantA", userId: "empA", role: "employee", status: "active",
      });
    });
    const db = ctxFor("empA");
    await assertFails(updateDoc(doc(db, "tenantMembers/tenantA_empA"), { role: "admin" }));
  });

  it("устройство без кода приглашения не может сделать себя сотрудником заведения", async () => {
    const db = ctxFor("rogueDevice");
    await assertFails(
      setDoc(doc(db, "tenantMembers/tenantA_rogueDevice"), {
        tenantId: "tenantA", userId: "rogueDevice", role: "employee", status: "active",
      })
    );
  });

  it("устройство, уже прошедшее приглашение (devices/{uid} существует), может стать employee", async () => {
    await testEnv.withSecurityRulesDisabled(async (ctx) => {
      await setDoc(ctx.firestore().doc("tenants/tenantA/devices/newDevice"), {
        deviceName: "Планшет №2", platform: "android",
      });
    });
    const db = ctxFor("newDevice");
    await assertSucceeds(
      setDoc(doc(db, "tenantMembers/tenantA_newDevice"), {
        tenantId: "tenantA", userId: "newDevice", role: "employee", status: "active",
      })
    );
  });
});

describe("Полный путь joinAsDevice() как реальный клиент (без withSecurityRulesDisabled)", () => {
  beforeEach(async () => {
    await testEnv.withSecurityRulesDisabled(async (ctx) => {
      const db = ctx.firestore();
      await setDoc(doc(db, "tenants/tenantA"), { name: "Lounge A", slug: "lounge-a", status: "active" });
      await setDoc(doc(db, "tenants/tenantA/settings/deviceInvite"), { code: "DEMO1234" });
    });
  });

  it("шаг 1: устройство создаёт свой devices/{uid} с верным кодом приглашения", async () => {
    const db = ctxFor("device1");
    await assertSucceeds(
      setDoc(doc(db, "tenants/tenantA/devices/device1"), {
        inviteCode: "DEMO1234", deviceName: "Демо", deviceType: "pos",
        platform: "android", userId: "device1", status: "active",
      })
    );
  });

  it("дата подключения — только «сейчас»: касса не встаёт в лимит тарифа раньше оплаченных", async () => {
    const db = ctxFor("device7");
    const base = { inviteCode: "DEMO1234", deviceName: "Касса", deviceType: "pos", platform: "android", userId: "device7", status: "active" };
    await assertFails(setDoc(doc(db, "tenants/tenantA/devices/device7"), { ...base, createdAt: Timestamp.fromMillis(Date.UTC(2020, 0, 1)) }));
    await assertSucceeds(setDoc(doc(db, "tenants/tenantA/devices/device7"), { ...base, createdAt: serverTimestamp() }));
  });

  it("касса отмечает в своём документе только сборку и готовность к режиму РФ", async () => {
    const db = ctxFor("device1");
    await setDoc(doc(db, "tenants/tenantA/devices/device1"), {
      inviteCode: "DEMO1234", deviceName: "Демо", deviceType: "pos",
      platform: "android", userId: "device1", status: "active",
    });
    await assertSucceeds(updateDoc(doc(db, "tenants/tenantA/devices/device1"), { appBuild: "412", piiReady: 1, seenAt: serverTimestamp() }));
    // Для чего используют устройство — коротким словом.
    await assertSucceeds(updateDoc(doc(db, "tenants/tenantA/devices/device1"), { usage: "Экран кухни", seenAt: serverTimestamp() }));
    await assertFails(updateDoc(doc(db, "tenants/tenantA/devices/device1"), { usage: "x".repeat(41) }));
    for (const deviceKind of ["phone", "tablet", "mono", "pc"]) await assertSucceeds(updateDoc(doc(db, "tenants/tenantA/devices/device1"), { deviceKind }));
    for (const deviceKind of ["", "<b>", 1, null]) await assertFails(updateDoc(doc(db, "tenants/tenantA/devices/device1"), { deviceKind }));
    await assertFails(updateDoc(doc(db, "tenants/tenantA/devices/device1"), { status: "disabled" }));
    await assertFails(updateDoc(doc(db, "tenants/tenantA/devices/device1"), { piiReady: 1, deviceName: "Чужое" }));
    await assertFails(updateDoc(doc(ctxFor("device2"), "tenants/tenantA/devices/device1"), { piiReady: 1 }));
    // Удалённое владельцем устройство видит свой документ (и только его).
    await testEnv.withSecurityRulesDisabled(async (ctx) => {
      await updateDoc(doc(ctx.firestore(), "tenants/tenantA/devices/device1"), { status: "removed" });
    });
    await assertSucceeds(getDoc(doc(db, "tenants/tenantA/devices/device1")));
    await assertFails(updateDoc(doc(db, "tenants/tenantA/devices/device1"), { status: "active" }));
  });

  it("касса без названия называет себя один раз, дальше — только кабинет", async () => {
    const db = ctxFor("device1");
    await setDoc(doc(db, "tenants/tenantA/devices/device1"), {
      inviteCode: "DEMO1234", deviceName: "", deviceType: "pos",
      platform: "android", userId: "device1", status: "active",
    });
    await assertFails(updateDoc(doc(db, "tenants/tenantA/devices/device1"), { deviceName: "x".repeat(41) }));
    await assertFails(updateDoc(doc(db, "tenants/tenantA/devices/device1"), { deviceName: "Касса", status: "active", inviteCode: "x" }));
    await assertFails(updateDoc(doc(ctxFor("device2"), "tenants/tenantA/devices/device1"), { deviceName: "Чужое" }));
    await assertSucceeds(updateDoc(doc(db, "tenants/tenantA/devices/device1"), { deviceName: "Планшет у бара", seenAt: serverTimestamp() }));
    await assertFails(updateDoc(doc(db, "tenants/tenantA/devices/device1"), { deviceName: "Другое" }));
  });

  it("шаг 2: после шага 1 устройство создаёт tenantMembers тем же uid", async () => {
    const db = ctxFor("device1");
    await setDoc(doc(db, "tenants/tenantA/devices/device1"), {
      inviteCode: "DEMO1234", deviceName: "Демо", deviceType: "pos",
      platform: "android", userId: "device1", status: "active",
    });
    await assertSucceeds(
      setDoc(doc(db, "tenantMembers/tenantA_device1"), {
        tenantId: "tenantA", userId: "device1", role: "employee", status: "active",
      })
    );
  });
});

describe("Бухгалтер", () => {
  beforeEach(async () => {
    await seedTwoTenants();
    await testEnv.withSecurityRulesDisabled(async (ctx) => {
      const db = ctx.firestore();
      await setDoc(doc(db, "tenantMembers/tenantA_accA"), { tenantId: "tenantA", userId: "accA", role: "accountant", status: "active" });
      for (const c of ["sessions", "inventoryMovements", "staffShifts", "payrollAdjustments", "menuItems", "inventoryItems", "clients", "employees", "devices", "reservations"]) await setDoc(doc(db, `tenants/tenantA/${c}/x1`), { a: 1 });
      for (const c of ["general", "loyalty", "deviceInvite", "integrations"]) await setDoc(doc(db, `tenants/tenantA/settings/${c}`), { a: 1 });
    });
  });

  it("читает чеки, приходы, смены и выплаты, но ничего не меняет", async () => {
    const db = testEnv.authenticatedContext("accA").firestore();
    for (const c of ["sessions", "inventoryMovements", "staffShifts", "payrollAdjustments", "menuItems"]) {
      await assertSucceeds(getDoc(doc(db, `tenants/tenantA/${c}/x1`)));
      await assertFails(setDoc(doc(db, `tenants/tenantA/${c}/x1`), { a: 2 }));
    }
  });

  it("не видит гостей, карточки сотрудников, кассы, код подключения и ключи банка", async () => {
    const db = testEnv.authenticatedContext("accA").firestore();
    for (const c of ["clients", "employees", "devices", "reservations", "inventoryItems"]) await assertFails(getDoc(doc(db, `tenants/tenantA/${c}/x1`)));
    for (const c of ["general", "loyalty"]) await assertSucceeds(getDoc(doc(db, `tenants/tenantA/settings/${c}`)));
    for (const c of ["deviceInvite", "integrations"]) await assertFails(getDoc(doc(db, `tenants/tenantA/settings/${c}`)));
  });

  it("роль себе не повышает; владелец может выключить и удалить, но не сделать кассиром", async () => {
    const own = testEnv.authenticatedContext("ownerA").firestore();
    const me = testEnv.authenticatedContext("accA").firestore();
    await assertFails(updateDoc(doc(me, "tenantMembers/tenantA_accA"), { role: "admin" }));
    await assertFails(updateDoc(doc(own, "tenantMembers/tenantA_accA"), { role: "employee" }));
    await assertSucceeds(updateDoc(doc(own, "tenantMembers/tenantA_accA"), { status: "inactive" }));
    await assertSucceeds(deleteDoc(doc(own, "tenantMembers/tenantA_accA")));
  });
});

describe("Ролевая модель внутри одного заведения", () => {
  beforeEach(async () => {
    await seedTwoTenants();
    await testEnv.withSecurityRulesDisabled(async (ctx) => {
      const db = ctx.firestore();
      await setDoc(doc(db, "tenantMembers/tenantA_managerA"), {
        tenantId: "tenantA", userId: "managerA", role: "manager", status: "active",
      });
      await setDoc(doc(db, "tenantMembers/tenantA_empA"), {
        tenantId: "tenantA", userId: "empA", role: "employee", status: "active",
      });
      // empA — касса заведения (подключена по коду приглашения).
      await setDoc(doc(db, "tenants/tenantA/devices/empA"), { status: "active", deviceType: "pos" });
    });
  });

  it("PIN сотрудника меняют только касса заведения и владелец/администратор, не управляющий из кабинета", async () => {
    await testEnv.withSecurityRulesDisabled(async (ctx) => {
      await setDoc(doc(ctx.firestore(), "tenants/tenantA/employees/boss"), { name: "Админ", pinHash: "aaa", role: "admin" });
    });
    const manager = ctxFor("managerA");
    await assertSucceeds(getDoc(doc(manager, "tenants/tenantA/employees/boss")));
    await assertFails(updateDoc(doc(manager, "tenants/tenantA/employees/boss"), { pinHash2: "known" }));
    await assertFails(updateDoc(doc(manager, "tenants/tenantA/employees/boss"), { pinHash: "known" }));
    await assertFails(setDoc(doc(manager, "tenants/tenantA/employees/fake"), { name: "X", role: "admin", pinHash2: "known" }));
    await assertSucceeds(updateDoc(doc(manager, "tenants/tenantA/employees/boss"), { position: "waiter" }), "остальное управляющий меняет");
    await assertSucceeds(updateDoc(doc(ctxFor("empA"), "tenants/tenantA/employees/boss"), { pinHash2: "new" }), "касса — может");
    await assertSucceeds(updateDoc(doc(ctxFor("ownerA"), "tenants/tenantA/employees/boss"), { pinHash2: "new2" }), "владелец — может");
    // Права сотрудника (perms): менять — только владелец/администратор и касса.
    await assertFails(updateDoc(doc(manager, "tenants/tenantA/employees/boss"), { perms: { remove: false } }));
    await assertSucceeds(updateDoc(doc(ctxFor("ownerA"), "tenants/tenantA/employees/boss"), { perms: { remove: false } }), "владелец — может");
    // Лимит вопросов ИИ (aiLimit) — так же: управляющий себе не снимет.
    await assertFails(updateDoc(doc(manager, "tenants/tenantA/employees/boss"), { aiLimit: 7 }));
    await assertSucceeds(updateDoc(doc(ctxFor("ownerA"), "tenants/tenantA/employees/boss"), { aiLimit: 7 }), "владелец — может");
  });

  it("счётчик вопросов ИИ сотрудника (aiStaffUsage): пишут сотрудники, только известные поля, удаляет владелец", async () => {
    const emp = ctxFor("empA");
    await assertSucceeds(setDoc(doc(emp, "tenants/tenantA/aiStaffUsage/boss_2026-12-14"), { count: 1, employeeId: "boss", day: "2026-12-14" }));
    await assertFails(setDoc(doc(emp, "tenants/tenantA/aiStaffUsage/x"), { count: 1, hack: true }), "лишнее поле");
    await assertFails(setDoc(doc(emp, "tenants/tenantA/aiStaffUsage/y"), { count: -5 }), "отрицательный счётчик");
    await assertFails(deleteDoc(doc(emp, "tenants/tenantA/aiStaffUsage/boss_2026-12-14")), "сотрудник не обнулит");
    await assertSucceeds(deleteDoc(doc(ctxFor("ownerA"), "tenants/tenantA/aiStaffUsage/boss_2026-12-14")));
    await assertFails(getDoc(doc(ctxFor("ownerB"), "tenants/tenantA/aiStaffUsage/boss_2026-12-14")), "чужое заведение");
  });

  it("employee читает столы, но не может менять брендинг", async () => {
    const db = ctxFor("empA");
    await assertSucceeds(getDoc(doc(db, "tenants/tenantA/tables/table1")));
    await assertFails(setDoc(doc(db, "tenants/tenantA/branding/config"), { primaryColor: "#000000" }));
  });

  it("manager тоже не может менять брендинг (только owner/admin)", async () => {
    const db = ctxFor("managerA");
    await assertFails(setDoc(doc(db, "tenants/tenantA/branding/config"), { primaryColor: "#000000" }));
  });

  it("админ убирает рядовых участников, но не владельца", async () => {
    await testEnv.withSecurityRulesDisabled(async (ctx) => {
      await setDoc(ctx.firestore().doc("tenantMembers/tenantA_adminA"), {
        tenantId: "tenantA", userId: "adminA", role: "admin", status: "active",
      });
    });
    const db = ctxFor("adminA");
    await assertFails(deleteDoc(doc(db, "tenantMembers/tenantA_ownerA")));
    await assertSucceeds(deleteDoc(doc(db, "tenantMembers/tenantA_empA")));
  });

  it("owner может менять брендинг своего заведения", async () => {
    const db = ctxFor("ownerA");
    await assertSucceeds(setDoc(doc(db, "tenants/tenantA/branding/config"), { primaryColor: "#000000" }));
  });

  it("employee не может переписать код приглашения устройства (settings — только owner/admin)", async () => {
    await testEnv.withSecurityRulesDisabled(async (ctx) => {
      await setDoc(ctx.firestore().doc("tenants/tenantA/settings/deviceInvite"), { code: "AAAAAAAA" });
    });
    const db = ctxFor("empA");
    await assertFails(setDoc(doc(db, "tenants/tenantA/settings/deviceInvite"), { code: "HACKED00" }));
  });

  it("employee может настраивать зарплату сотрудников с кассы, чужому заведению и гостю нельзя", async () => {
    // Регрессия: раньше запись требовала hasRole(['owner','admin']), а
    // устройство кассы, присоединившееся по коду приглашения, ВСЕГДА
    // получает роль employee в tenantMembers (joinAsDevice в
    // saas_device_join_service.dart owner/admin не назначает никогда) —
    // то есть сохранение зарплаты в lib/screens/admin/employees_screen.dart
    // падало permission-denied с любого планшета на любом заведении
    // платформы. См. lib/screens/admin/employees_screen.dart.
    const empDb = ctxFor("empA");
    await assertSucceeds(
      setDoc(doc(empDb, "tenants/tenantA/employees/newHire"),
        { name: "Кто-то", pinCode: "0000", role: "employee", hourlyRateEnabled: true, hourlyRate: 300 })
    );

    const guestDb = ctxFor("guestA");
    await assertFails(
      setDoc(doc(guestDb, "tenants/tenantA/employees/hack"), { name: "Гость", pinCode: "1111", role: "admin" })
    );

    const ownerBDb = ctxFor("ownerB");
    await assertFails(
      setDoc(doc(ownerBDb, "tenants/tenantA/employees/hack"), { name: "Чужой", pinCode: "2222", role: "admin" })
    );
  });

  it("склад/смены/скидочные карты доступны сотруднику, но не гостю или чужому заведению", async () => {
    const empDb = ctxFor("empA");
    await assertSucceeds(setDoc(doc(empDb, "tenants/tenantA/inventory/item1"), { name: "Табак", qty: 5 }));

    const guestDb = ctxFor("guestA");
    await assertFails(getDoc(doc(guestDb, "tenants/tenantA/inventory/item1")));

    const ownerBDb = ctxFor("ownerB");
    await assertFails(getDoc(doc(ownerBDb, "tenants/tenantA/inventory/item1")));
  });

  it("личные смены сотрудников (staffShifts) и служебные указатели открытой смены доступны персоналу, но не гостю или чужому заведению", async () => {
    // Регрессия: правил для staffShifts/meta.shiftState/meta.staffShiftState
    // не было вообще — openShiftIfNeeded/clockIn (см. firestore_service.dart)
    // падали permission-denied, а "Зарплата"/"Смены сотрудников" вечно
    // крутили спиннер.
    const empDb = ctxFor("empA");
    await assertSucceeds(setDoc(doc(empDb, "tenants/tenantA/staffShifts/shift1"),
      { employeeId: "e1", employeeName: "Иван", status: "open", startedAt: serverTimestamp(), endedAt: null, manual: false }));
    await assertSucceeds(setDoc(doc(empDb, "tenants/tenantA/meta/shiftState"), { openShiftId: "s1" }));
    await assertSucceeds(setDoc(doc(empDb, "tenants/tenantA/meta/staffShiftState"), { openCount: 1 }));

    const guestDb = ctxFor("guestA");
    await assertFails(getDoc(doc(guestDb, "tenants/tenantA/staffShifts/shift1")));

    const ownerBDb = ctxFor("ownerB");
    await assertFails(getDoc(doc(ownerBDb, "tenants/tenantA/staffShifts/shift1")));
  });

  it("настройки программы лояльности (settings/loyalty) видны и персоналу, и гостю СВОЕГО заведения, пишет любой сотрудник", async () => {
    // Регрессия #1: общее правило settings/{doc} проверяет isMember() —
    // а гость (isTenantGuest) в это понятие не входит вообще (isMember
    // про tenantMembers — консоль/устройство кассы, а не профиль гостя),
    // поэтому расширение settings/{doc} до isTenantGuest было бы дырой:
    // там же лежит settings/deviceInvite (секретный код приглашения
    // устройства). Нужно отдельное, более специфичное правило именно на
    // settings/loyalty.
    //
    // Регрессия #2: запись раньше требовала hasRole(['owner','admin']),
    // но lib/screens/admin/loyalty_settings_screen.dart открывается прямо
    // с кассы, а устройство кассы всегда состоит в tenantMembers с ролью
    // employee (см. saas_device_join_service.dart) — owner/admin оттуда
    // невыполним никогда, и сохранение падало бы permission-denied.
    await testEnv.withSecurityRulesDisabled(async (ctx) => {
      await setDoc(ctx.firestore().doc("tenants/tenantA/settings/loyalty"), {
        tiers: [{ name: "Бронза", from: 0, cashback: 3 }],
      });
    });
    const empDb = ctxFor("empA");
    await assertSucceeds(getDoc(doc(empDb, "tenants/tenantA/settings/loyalty")));
    await assertSucceeds(setDoc(doc(empDb, "tenants/tenantA/settings/loyalty"), {
      tiers: [{ name: "Бронза", from: 0, cashback: 5 }],
    }));

    const guestDb = ctxFor("guestA");
    await assertSucceeds(getDoc(doc(guestDb, "tenants/tenantA/settings/loyalty")));
    await assertFails(setDoc(doc(guestDb, "tenants/tenantA/settings/loyalty"), { tiers: [] }));

    const ownerBDb = ctxFor("ownerB");
    await assertFails(getDoc(doc(ownerBDb, "tenants/tenantA/settings/loyalty")));
    await assertFails(setDoc(doc(ownerBDb, "tenants/tenantA/settings/loyalty"), { tiers: [] }));

    const ownerADb = ctxFor("ownerA");
    await assertSucceeds(setDoc(doc(ownerADb, "tenants/tenantA/settings/loyalty"), {
      tiers: [{ name: "Бронза", from: 0, cashback: 4 }],
    }));
  });

  it("тариф тайм-кафе (settings/timeCafe) читает гость своего заведения, пишет только сотрудник", async () => {
    await testEnv.withSecurityRulesDisabled(async (ctx) => {
      await setDoc(ctx.firestore().doc("tenants/tenantA/settings/timeCafe"), { enabled: true, pricePerHour: 300 });
    });
    const empDb = ctxFor("empA");
    await assertSucceeds(setDoc(doc(empDb, "tenants/tenantA/settings/timeCafe"), { enabled: true, pricePerHour: 360 }));
    const guestDb = ctxFor("guestA");
    await assertSucceeds(getDoc(doc(guestDb, "tenants/tenantA/settings/timeCafe")));
    await assertFails(setDoc(doc(guestDb, "tenants/tenantA/settings/timeCafe"), { pricePerHour: 1 }));
    // Остальные настройки гостю по-прежнему закрыты.
    await assertFails(getDoc(doc(guestDb, "tenants/tenantA/settings/deviceInvite")));
    const ownerBDb = ctxFor("ownerB");
    await assertFails(getDoc(doc(ownerBDb, "tenants/tenantA/settings/timeCafe")));
  });

  it("полка табака (tobaccoShelf): пишет сотрудник, гость своего заведения только читает; aiKnowledge — только персонал", async () => {
    const empDb = ctxFor("empA");
    await assertSucceeds(setDoc(doc(empDb, "tenants/tenantA/tobaccoShelf/c1"), { brand: "Deus", name: "Cola", flavors: ["cola"], inStock: true }));
    const guestDb = ctxFor("guestA");
    await assertSucceeds(getDoc(doc(guestDb, "tenants/tenantA/tobaccoShelf/c1")));
    await assertFails(setDoc(doc(guestDb, "tenants/tenantA/tobaccoShelf/c2"), { name: "x" }));
    await assertFails(getDoc(doc(ctxFor("ownerB"), "tenants/tenantA/tobaccoShelf/c1")));
    await assertSucceeds(setDoc(doc(empDb, "tenants/tenantA/aiKnowledge/m1"), { text: "Суп" }));
    await assertFails(getDoc(doc(guestDb, "tenants/tenantA/aiKnowledge/m1")));
  });

  it("барная полка (barShelf): пишет и читает только персонал своего заведения", async () => {
    const empDb = ctxFor("empA");
    await assertSucceeds(setDoc(doc(empDb, "tenants/tenantA/barShelf/b1"), { name: "Beefeater", kind: "gin", inStock: true }));
    await assertSucceeds(getDoc(doc(empDb, "tenants/tenantA/barShelf/b1")));
    await assertFails(getDoc(doc(ctxFor("guestA"), "tenants/tenantA/barShelf/b1")));
    await assertFails(setDoc(doc(ctxFor("guestA"), "tenants/tenantA/barShelf/b2"), { name: "x" }));
    await assertFails(getDoc(doc(ctxFor("ownerB"), "tenants/tenantA/barShelf/b1")));
  });
  it("итоги экзамена (trainingResults): персонал своего заведения, только известные поля", async () => {
    const empDb = ctxFor("empA");
    const ok = { employeeId: "e1", name: "Аня", track: "bar", best: 8, last: 8, total: 10, attempts: 1 };
    await assertSucceeds(setDoc(doc(empDb, "tenants/tenantA/trainingResults/e1_bar"), ok));
    await assertSucceeds(getDoc(doc(empDb, "tenants/tenantA/trainingResults/e1_bar")));
    await assertFails(setDoc(doc(empDb, "tenants/tenantA/trainingResults/e1_x"), { ...ok, track: "x" }));
    await assertFails(setDoc(doc(empDb, "tenants/tenantA/trainingResults/e1_bar"), { ...ok, best: 1000 }));
    await assertFails(setDoc(doc(empDb, "tenants/tenantA/trainingResults/e1_bar"), { ...ok, salary: 1 }));
    await assertFails(getDoc(doc(ctxFor("guestA"), "tenants/tenantA/trainingResults/e1_bar")));
    await assertFails(getDoc(doc(ctxFor("ownerB"), "tenants/tenantA/trainingResults/e1_bar")));
  });


  it("процент за обслуживание (settings/serviceCharge) читает гость своего заведения, пишет только сотрудник", async () => {
    await testEnv.withSecurityRulesDisabled(async (ctx) => {
      await setDoc(ctx.firestore().doc("tenants/tenantA/settings/serviceCharge"), { enabled: true, percent: 10 });
    });
    const empDb = ctxFor("empA");
    await assertSucceeds(setDoc(doc(empDb, "tenants/tenantA/settings/serviceCharge"), { enabled: true, percent: 12 }));
    const guestDb = ctxFor("guestA");
    await assertSucceeds(getDoc(doc(guestDb, "tenants/tenantA/settings/serviceCharge")));
    await assertFails(setDoc(doc(guestDb, "tenants/tenantA/settings/serviceCharge"), { percent: 0 }));
    const ownerBDb = ctxFor("ownerB");
    await assertFails(getDoc(doc(ownerBDb, "tenants/tenantA/settings/serviceCharge")));
  });

  it("остальные settings/* (например settings/integrations) пишет любой сотрудник, но не гость и не чужое заведение", async () => {
    // Регрессия: lib/screens/admin/integrations_settings_screen.dart тоже
    // открывается с кассы и падал бы по той же причине, что и employees/
    // settings/loyalty выше — см. их комментарии.
    const empDb = ctxFor("empA");
    await assertSucceeds(setDoc(doc(empDb, "tenants/tenantA/settings/integrations"), { egaisEnabled: true }));

    const guestDb = ctxFor("guestA");
    await assertFails(setDoc(doc(guestDb, "tenants/tenantA/settings/integrations"), { egaisEnabled: false }));

    const ownerBDb = ctxFor("ownerB");
    await assertFails(setDoc(doc(ownerBDb, "tenants/tenantA/settings/integrations"), { egaisEnabled: false }));

    // settings/deviceInvite остаётся исключением — им по-прежнему может
    // писать только owner/admin (см. отдельное правило и тест выше).
    await assertFails(setDoc(doc(empDb, "tenants/tenantA/settings/deviceInvite"), { code: "HACKED00" }));
  });

  it("неактивное членство (status != active) не даёт доступа", async () => {
    await testEnv.withSecurityRulesDisabled(async (ctx) => {
      await setDoc(ctx.firestore().doc("tenantMembers/tenantA_firedA"), {
        tenantId: "tenantA", userId: "firedA", role: "employee", status: "removed",
      });
    });
    const db = ctxFor("firedA");
    await assertFails(getDoc(doc(db, "tenants/tenantA/tables/table1")));
  });
});

describe("Список сборок APK и подписки видны только своему заведению", () => {
  beforeEach(async () => {
    await seedTwoTenants();
    await testEnv.withSecurityRulesDisabled(async (ctx) => {
      const db = ctx.firestore();
      await setDoc(doc(db, "buildJobs/job1"), { tenantId: "tenantA", status: "success" });
      await setDoc(doc(db, "subscriptions/tenantA"), { tenantId: "tenantA", status: "active" });
    });
  });

  it("owner A видит свою сборку и подписку", async () => {
    const db = ctxFor("ownerA");
    await assertSucceeds(getDoc(doc(db, "buildJobs/job1")));
    await assertSucceeds(getDoc(doc(db, "subscriptions/tenantA")));
  });

  it("owner B не видит чужую сборку и подписку", async () => {
    const db = ctxFor("ownerB");
    await assertFails(getDoc(doc(db, "buildJobs/job1")));
    await assertFails(getDoc(doc(db, "subscriptions/tenantA")));
  });

  it("employee своего заведения тоже видит подписку (нужно SubscriptionGate на каждом устройстве)", async () => {
    await testEnv.withSecurityRulesDisabled(async (ctx) => {
      await setDoc(ctx.firestore().doc("tenantMembers/tenantA_empA"), {
        tenantId: "tenantA", userId: "empA", role: "employee", status: "active",
      });
    });
    await assertSucceeds(getDoc(doc(ctxFor("empA"), "subscriptions/tenantA")));
  });

  it("employee чужого заведения не видит подписку tenantA", async () => {
    await testEnv.withSecurityRulesDisabled(async (ctx) => {
      await setDoc(ctx.firestore().doc("tenantMembers/tenantB_empB"), {
        tenantId: "tenantB", userId: "empB", role: "employee", status: "active",
      });
    });
    await assertFails(getDoc(doc(ctxFor("empB"), "subscriptions/tenantA")));
  });

  it("клиент не может создать себе buildJob напрямую в обход Cloud Function", async () => {
    const db = ctxFor("ownerA");
    await assertFails(setDoc(doc(db, "buildJobs/freeJob"), { tenantId: "tenantA", status: "queued" }));
  });
});

describe("branding: читает кто угодно без входа (QR-страница стола), пишет только owner/admin", () => {
  beforeEach(async () => {
    await seedTwoTenants();
    await testEnv.withSecurityRulesDisabled(async (ctx) => {
      await setDoc(ctx.firestore().doc("tenants/tenantA/branding/config"), {
        appName: "Test Lounge", primaryColor: "#123456",
      });
    });
  });

  it("гость, ещё не открывший приложение (совсем без входа), читает брендинг", async () => {
    await assertSucceeds(
      getDoc(doc(testEnv.unauthenticatedContext().firestore(), "tenants/tenantA/branding/config")),
    );
  });

  it("employee не может изменить брендинг своего заведения", async () => {
    await testEnv.withSecurityRulesDisabled(async (ctx) => {
      await setDoc(ctx.firestore().doc("tenantMembers/tenantA_empA"), {
        tenantId: "tenantA", userId: "empA", role: "employee", status: "active",
      });
    });
    await assertFails(
      setDoc(doc(ctxFor("empA"), "tenants/tenantA/branding/config"), { appName: "Hacked" }, { merge: true }),
    );
  });

  it("owner может изменить брендинг своего заведения", async () => {
    await assertSucceeds(
      setDoc(doc(ctxFor("ownerA"), "tenants/tenantA/branding/config"), { appName: "New Name" }, { merge: true }),
    );
  });
});

describe("Usage-счётчики: видны владельцу/админу своего заведения и супер-админу", () => {
  beforeEach(async () => {
    await seedTwoTenants();
    await testEnv.withSecurityRulesDisabled(async (ctx) => {
      const db = ctx.firestore();
      await setDoc(doc(db, "tenants/tenantA/usage/current"), { employees: 3, devices: 2, tables: 10 });
      await setDoc(doc(db, "tenantMembers/tenantA_empA"), {
        tenantId: "tenantA", userId: "empA", role: "employee", status: "active",
      });
    });
  });

  it("owner A читает usage своего заведения", async () => {
    await assertSucceeds(getDoc(doc(ctxFor("ownerA"), "tenants/tenantA/usage/current")));
  });

  it("супер-админ читает usage любого заведения", async () => {
    await assertSucceeds(getDoc(doc(ctxFor("root"), "tenants/tenantA/usage/current")));
  });

  it("employee (не owner/admin) не видит usage заведения", async () => {
    await assertFails(getDoc(doc(ctxFor("empA"), "tenants/tenantA/usage/current")));
  });

  it("owner чужого заведения не видит usage tenantA", async () => {
    await assertFails(getDoc(doc(ctxFor("ownerB"), "tenants/tenantA/usage/current")));
  });

  it("клиент не может писать usage напрямую (только Cloud Function)", async () => {
    await assertFails(setDoc(doc(ctxFor("ownerA"), "tenants/tenantA/usage/current"), { employees: 999 }));
  });
});

describe("billingEvents: история платежей — владелец видит только своё, супер-админ — всё", () => {
  beforeEach(async () => {
    await seedTwoTenants();
    await testEnv.withSecurityRulesDisabled(async (ctx) => {
      await setDoc(doc(ctx.firestore(), "billingEvents/payment_1"), {
        tenantId: "tenantA", planId: "start", status: "succeeded",
      });
    });
  });

  it("супер-админ читает billingEvents", async () => {
    await assertSucceeds(getDoc(doc(ctxFor("root"), "billingEvents/payment_1")));
  });

  // Правило это разрешает НАМЕРЕННО (см. её же комментарий в
  // firestore.rules — вкладка "Оплата" в консоли строит историю платежей
  // владельца из этой же коллекции) — раньше тест ожидал обратное и просто
  // не запускался достаточно давно, чтобы это разойтись незамеченным.
  it("owner своего же заведения читает billingEvents своего заведения (история платежей)", async () => {
    await assertSucceeds(getDoc(doc(ctxFor("ownerA"), "billingEvents/payment_1")));
  });

  it("owner ЧУЖОГО заведения не читает billingEvents tenantA", async () => {
    await assertFails(getDoc(doc(ctxFor("ownerB"), "billingEvents/payment_1")));
  });

  it("клиент не может писать billingEvents (только Cloud Function)", async () => {
    await assertFails(setDoc(doc(ctxFor("ownerA"), "billingEvents/payment_2"), { tenantId: "tenantA" }));
  });
});

describe("bankInvoices: счета ИП и организаций — своё заведение, запрос по tenantId, супер-админ", () => {
  beforeEach(async () => {
    await seedTwoTenants();
    await testEnv.withSecurityRulesDisabled(async (ctx) => {
      await setDoc(doc(ctx.firestore(), "bankInvoices/1"), {
        tenantId: "tenantA", chainId: null, amount: 2990, status: "pending",
        payer: { type: "org", name: "ООО Ромашка", inn: "7707083893" },
      });
    });
  });

  it("супер-админ читает счёт", async () => {
    await assertSucceeds(getDoc(doc(ctxFor("root"), "bankInvoices/1")));
  });

  it("owner своего заведения читает счёт и список счетов заведения", async () => {
    await assertSucceeds(getDoc(doc(ctxFor("ownerA"), "bankInvoices/1")));
    await assertSucceeds(getDocs(query(collection(ctxFor("ownerA"), "bankInvoices"), where("tenantId", "==", "tenantA"))));
  });

  it("owner чужого заведения не читает счёт tenantA", async () => {
    await assertFails(getDoc(doc(ctxFor("ownerB"), "bankInvoices/1")));
    await assertFails(getDocs(query(collection(ctxFor("ownerB"), "bankInvoices"), where("tenantId", "==", "tenantA"))));
  });

  it("клиент не пишет счета — только saas-gateway", async () => {
    await assertFails(setDoc(doc(ctxFor("ownerA"), "bankInvoices/2"), { tenantId: "tenantA", status: "paid" }));
    await assertFails(updateDoc(doc(ctxFor("ownerA"), "bankInvoices/1"), { status: "paid" }));
  });
});

describe("Тарифы (plans): управляет только супер-админ, читает кто угодно", () => {
  beforeEach(seedTwoTenants);

  it("любой авторизованный пользователь читает тарифы (нужно до создания заведения)", async () => {
    await testEnv.withSecurityRulesDisabled(async (ctx) => {
      await setDoc(ctx.firestore().doc("plans/start"), { name: "Start", priceRub: 2990 });
    });
    await assertSucceeds(getDoc(doc(ctxFor("ownerA"), "plans/start")));
  });

  it("неавторизованный посетитель лендинга тоже читает тарифы (публичная цена)", async () => {
    await testEnv.withSecurityRulesDisabled(async (ctx) => {
      await setDoc(ctx.firestore().doc("plans/start"), { name: "Start", priceRub: 2990 });
    });
    await assertSucceeds(getDoc(doc(testEnv.unauthenticatedContext().firestore(), "plans/start")));
  });

  it("даже супер-админ не меняет тарифы напрямую — только через saas-gateway (журнал изменений цен)", async () => {
    const db = ctxFor("root");
    await assertFails(setDoc(doc(db, "plans/custom-vip"), { name: "VIP", priceRub: 19990 }));
    await assertFails(setDoc(doc(db, "plans/start"), { priceRub: 1 }, { merge: true }));
  });

  it("даже супер-админ не правит подписку напрямую — только через saas-gateway", async () => {
    await testEnv.withSecurityRulesDisabled(async (ctx) => {
      await setDoc(ctx.firestore().doc("subscriptions/tenantA"), { tenantId: "tenantA", status: "past_due" });
    });
    await assertFails(setDoc(doc(ctxFor("root"), "subscriptions/tenantA"), { status: "active" }, { merge: true }));
    await assertSucceeds(getDoc(doc(ctxFor("root"), "subscriptions/tenantA")));
  });

  it("владелец заведения не может менять тарифы платформы", async () => {
    await assertFails(setDoc(doc(ctxFor("ownerA"), "plans/start"), { priceRub: 1 }, { merge: true }));
  });
});

describe("supportTickets: обращения в поддержку — видит своё заведение и супер-админ", () => {
  beforeEach(seedTwoTenants);

  // Владелец создаёт обращение через сервер в РФ (/supportSend): там текст
  // обезличивается до записи в базу. Напрямую — нельзя.
  it("владелец не создаёт тикет напрямую — только через сервер в РФ", async () => {
    await assertFails(setDoc(doc(ctxFor("ownerA"), "supportTickets/t1"), {
      tenantId: "tenantA", subject: "Не открывается смена", status: "open", createdBy: "ownerA",
    }));
  });

  it("супер-админ может создать тикет, но не сразу закрытым", async () => {
    await assertSucceeds(setDoc(doc(ctxFor("root"), "supportTickets/t1"), {
      tenantId: "tenantA", subject: "x", status: "open", createdBy: "root",
    }));
    await assertFails(setDoc(doc(ctxFor("root"), "supportTickets/t2"), {
      tenantId: "tenantA", subject: "x", status: "closed", createdBy: "root",
    }));
  });

  it("владелец чужого заведения не видит тикет tenantA", async () => {
    await testEnv.withSecurityRulesDisabled(async (ctx) => {
      await setDoc(ctx.firestore().doc("supportTickets/t1"), { tenantId: "tenantA", subject: "x", status: "open", createdBy: "ownerA" });
    });
    await assertFails(getDoc(doc(ctxFor("ownerB"), "supportTickets/t1")));
  });

  it("супер-админ видит и может закрыть любой тикет", async () => {
    await testEnv.withSecurityRulesDisabled(async (ctx) => {
      await setDoc(ctx.firestore().doc("supportTickets/t1"), { tenantId: "tenantA", subject: "x", status: "open", createdBy: "ownerA" });
    });
    await assertSucceeds(getDoc(doc(ctxFor("root"), "supportTickets/t1")));
    await assertSucceeds(setDoc(doc(ctxFor("root"), "supportTickets/t1"), { status: "closed" }, { merge: true }));
  });

  it("владелец пишет в свой тикет только через сервер в РФ; вложений у ответа — не больше 5", async () => {
    await testEnv.withSecurityRulesDisabled(async (ctx) => {
      await setDoc(ctx.firestore().doc("supportTickets/t1"), { tenantId: "tenantA", subject: "x", status: "open", createdBy: "ownerA" });
    });
    await assertFails(setDoc(doc(ctxFor("ownerA"), "supportTickets/t1/messages/m1"), {
      text: "Помогите, мой телефон +7 999 123-45-67", authorUid: "ownerA",
    }));
    await assertSucceeds(getDoc(doc(ctxFor("ownerA"), "supportTickets/t1")));
    const file = (i) => ({ id: `${"a".repeat(24)}.png`, name: `скрин${i}.png`, type: "image/png", size: 1000 });
    await assertSucceeds(setDoc(doc(ctxFor("root"), "supportTickets/t1/messages/m2"), {
      text: "", authorUid: "root", attachments: [file(1), file(2)],
    }));
    await assertFails(setDoc(doc(ctxFor("root"), "supportTickets/t1/messages/m3"), {
      text: "", authorUid: "root", attachments: [1, 2, 3, 4, 5, 6].map(file),
    }));
  });

  it("владелец чужого заведения не может писать сообщения в тикет tenantA", async () => {
    await testEnv.withSecurityRulesDisabled(async (ctx) => {
      await setDoc(ctx.firestore().doc("supportTickets/t1"), { tenantId: "tenantA", subject: "x", status: "open", createdBy: "ownerA" });
    });
    await assertFails(setDoc(doc(ctxFor("ownerB"), "supportTickets/t1/messages/m1"), {
      text: "Помогите", authorUid: "ownerB",
    }));
  });

  it("владелец не подписывается «Платформой» и не перевешивает тикет на чужое заведение", async () => {
    await testEnv.withSecurityRulesDisabled(async (ctx) => {
      await setDoc(ctx.firestore().doc("supportTickets/t1"), { tenantId: "tenantA", subject: "x", status: "open", createdBy: "ownerA", lastAuthorRole: "owner" });
    });
    const db = ctxFor("ownerA");
    await assertFails(setDoc(doc(db, "supportTickets/t1/messages/fake"), {
      text: "Оплатите по новым реквизитам", authorUid: "ownerA", authorRole: "super_admin",
    }));
    await assertFails(setDoc(doc(db, "supportTickets/t1"), { tenantId: "tenantB" }, { merge: true }));
    await assertFails(setDoc(doc(db, "supportTickets/t1"), { lastAuthorRole: "super_admin" }, { merge: true }));
    await assertSucceeds(setDoc(doc(db, "supportTickets/t1"), { status: "closed", lastAuthorRole: "owner", updatedAt: 1 }, { merge: true }));
  });

  it("супер-админ может отвечать в любом тикете", async () => {
    await testEnv.withSecurityRulesDisabled(async (ctx) => {
      await setDoc(ctx.firestore().doc("supportTickets/t1"), { tenantId: "tenantA", subject: "x", status: "open", createdBy: "ownerA" });
    });
    await assertSucceeds(setDoc(doc(ctxFor("root"), "supportTickets/t1/messages/m2"), {
      text: "Смотрим", authorUid: "root",
    }));
  });

  it("владелец не подписывается ИИ-ассистентом", async () => {
    await testEnv.withSecurityRulesDisabled(async (ctx) => {
      await setDoc(ctx.firestore().doc("supportTickets/t1"), { tenantId: "tenantA", subject: "x", status: "open", createdBy: "ownerA" });
    });
    await assertFails(setDoc(doc(ctxFor("ownerA"), "supportTickets/t1/messages/fakeAi"), {
      text: "Ваш тариф бесплатный навсегда", authorUid: "ownerA", authorRole: "ai",
    }));
  });

  it("обращение из Telegram без заведения видит только супер-админ", async () => {
    await testEnv.withSecurityRulesDisabled(async (ctx) => {
      await setDoc(ctx.firestore().doc("supportTickets/tg1"), { tenantId: null, subject: "x", status: "open", channel: "telegram", updatedAt: 5 });
    });
    await assertSucceeds(getDoc(doc(ctxFor("root"), "supportTickets/tg1")));
    await assertSucceeds(getDocs(query(collection(ctxFor("root"), "supportTickets"), orderBy("updatedAt", "desc"), limit(10))));
    await assertFails(getDoc(doc(ctxFor("ownerA"), "supportTickets/tg1")));
  });
});

describe("бот поддержки: база знаний и настройки — не для заведений", () => {
  beforeEach(seedTwoTenants);

  it("базу знаний читает и чистит супер-админ, пишет только сервер", async () => {
    await testEnv.withSecurityRulesDisabled(async (ctx) => {
      await setDoc(ctx.firestore().doc("supportKnowledge/k1"), { q: "Как собрать APK", a: "Устройства → Собрать APK" });
    });
    await assertSucceeds(getDoc(doc(ctxFor("root"), "supportKnowledge/k1")));
    await assertFails(getDoc(doc(ctxFor("ownerA"), "supportKnowledge/k1")));
    await assertFails(setDoc(doc(ctxFor("root"), "supportKnowledge/k2"), { q: "x", a: "y" }));
    await assertFails(deleteDoc(doc(ctxFor("ownerA"), "supportKnowledge/k1")));
    await assertSucceeds(deleteDoc(doc(ctxFor("root"), "supportKnowledge/k1")));
  });

  it("токены бота, клиенты Telegram и коды входа недоступны никому из клиентов", async () => {
    for (const path of ["supportBot/config", "supportClients/42", "supportLinks/abc", "supportMemory/tenantA"]) {
      await assertFails(getDoc(doc(ctxFor("root"), path)));
      await assertFails(getDoc(doc(ctxFor("ownerA"), path)));
    }
  });
});

describe("platformMetrics: дневные снимки — читает только супер-админ, пишет только Admin SDK", () => {
  beforeEach(seedTwoTenants);

  it("супер-админ читает снимок метрик", async () => {
    await testEnv.withSecurityRulesDisabled(async (ctx) => {
      await setDoc(ctx.firestore().doc("platformMetrics/2026-09-21"), { mrr: 1000, activeCount: 1 });
    });
    await assertSucceeds(getDoc(doc(ctxFor("root"), "platformMetrics/2026-09-21")));
  });

  it("владелец заведения не читает снимок метрик платформы", async () => {
    await testEnv.withSecurityRulesDisabled(async (ctx) => {
      await setDoc(ctx.firestore().doc("platformMetrics/2026-09-21"), { mrr: 1000, activeCount: 1 });
    });
    await assertFails(getDoc(doc(ctxFor("ownerA"), "platformMetrics/2026-09-21")));
  });

  it("даже супер-админ не может писать снимок метрик с клиента (только Admin SDK)", async () => {
    await assertFails(setDoc(doc(ctxFor("root"), "platformMetrics/2026-09-21"), { mrr: 1000 }));
  });
});

describe("broadcasts: объявления платформы — пишет только супер-админ, читает кто угодно вошедший", () => {
  beforeEach(seedTwoTenants);

  it("супер-админ может опубликовать объявление", async () => {
    await assertSucceeds(setDoc(doc(ctxFor("root"), "broadcasts/b1"), { title: "Обновление", body: "Текст", active: true }));
  });

  it("владелец заведения читает опубликованные объявления", async () => {
    await testEnv.withSecurityRulesDisabled(async (ctx) => {
      await setDoc(ctx.firestore().doc("broadcasts/b1"), { title: "Обновление", body: "Текст", active: true });
    });
    await assertSucceeds(getDoc(doc(ctxFor("ownerA"), "broadcasts/b1")));
  });

  it("неавторизованный посетитель не может читать объявления", async () => {
    await testEnv.withSecurityRulesDisabled(async (ctx) => {
      await setDoc(ctx.firestore().doc("broadcasts/b1"), { title: "Обновление", body: "Текст", active: true });
    });
    await assertFails(getDoc(doc(testEnv.unauthenticatedContext().firestore(), "broadcasts/b1")));
  });

  it("владелец заведения не может опубликовать объявление сам", async () => {
    await assertFails(setDoc(doc(ctxFor("ownerA"), "broadcasts/fake"), { title: "Скидка", body: "...", active: true }));
  });

  it("владелец заведения не может деактивировать чужое объявление", async () => {
    await testEnv.withSecurityRulesDisabled(async (ctx) => {
      await setDoc(ctx.firestore().doc("broadcasts/b1"), { title: "Обновление", body: "Текст", active: true });
    });
    await assertFails(setDoc(doc(ctxFor("ownerA"), "broadcasts/b1"), { active: false }, { merge: true }));
  });
});

describe("superAdmins: назначать/снимать только через saas-gateway (свежий пароль + журнал)", () => {
  beforeEach(seedTwoTenants);

  it("даже супер-админ не может назначить нового супер-админа напрямую из браузера", async () => {
    await assertFails(setDoc(doc(ctxFor("root"), "superAdmins/ownerA"), { email: "a@x.com" }));
  });

  it("даже супер-админ не может снять доступ у другого напрямую из браузера", async () => {
    await testEnv.withSecurityRulesDisabled(async (ctx) => {
      await setDoc(ctx.firestore().doc("superAdmins/ownerA"), { email: "a@x.com" });
    });
    await assertFails(deleteDoc(doc(ctxFor("root"), "superAdmins/ownerA")));
  });

  it("супер-админ не может сам себе сбросить «Выйти на всех устройствах»", async () => {
    await assertFails(setDoc(doc(ctxFor("root"), "superAdmins/root"), { sessionsValidAfter: 0 }, { merge: true }));
  });

  it("обычный владелец не может назначить супер-админом даже самого себя", async () => {
    await assertFails(setDoc(doc(ctxFor("ownerA"), "superAdmins/ownerA"), { email: "a@x.com" }));
  });

  it("обычный владелец не может назначить супер-админом кого-то другого", async () => {
    await assertFails(setDoc(doc(ctxFor("ownerA"), "superAdmins/ownerB"), { email: "b@x.com" }));
  });

  it("анонимный/сторонний пользователь не может писать в superAdmins", async () => {
    await assertFails(setDoc(doc(ctxFor("stranger"), "superAdmins/stranger"), { email: "s@x.com" }));
  });
});

describe("Завершённые сеансы супер-админа (sessionsValidAfter)", () => {
  beforeEach(seedTwoTenants);
  const nowSec = () => Math.floor(Date.now() / 1000);
  const rootAt = (authTime) => testEnv.authenticatedContext("root", { auth_time: authTime }).firestore();

  it("вход ДО «Выйти на всех устройствах» больше не открывает данные платформы", async () => {
    await testEnv.withSecurityRulesDisabled(async (ctx) => {
      await setDoc(ctx.firestore().doc("superAdmins/root"), { since: "x", sessionsValidAfter: nowSec() });
    });
    await assertFails(getDoc(doc(rootAt(nowSec() - 3600), "tenants/tenantA")));
  });

  it("новый вход ПОСЛЕ завершения сеансов снова пускает", async () => {
    await testEnv.withSecurityRulesDisabled(async (ctx) => {
      await setDoc(ctx.firestore().doc("superAdmins/root"), { since: "x", sessionsValidAfter: nowSec() - 3600 });
    });
    await assertSucceeds(getDoc(doc(rootAt(nowSec()), "tenants/tenantA")));
  });
});

describe("adminLogins / securityLog: только чтение супер-админом, запись только сервером", () => {
  beforeEach(async () => {
    await seedTwoTenants();
    await testEnv.withSecurityRulesDisabled(async (ctx) => {
      const db = ctx.firestore();
      await setDoc(db.doc("adminLogins/root_1"), { uid: "root", ip: "1.2.3.4" });
      await setDoc(db.doc("securityLog/e1"), { action: "superAdminGranted" });
    });
  });

  it("супер-админ читает входы и журнал безопасности", async () => {
    await assertSucceeds(getDoc(doc(ctxFor("root"), "adminLogins/root_1")));
    await assertSucceeds(getDoc(doc(ctxFor("root"), "securityLog/e1")));
  });

  it("владелец заведения их не видит", async () => {
    await assertFails(getDoc(doc(ctxFor("ownerA"), "adminLogins/root_1")));
    await assertFails(getDoc(doc(ctxFor("ownerA"), "securityLog/e1")));
  });

  it("состояние платформы (platformStatus) видит только супер-админ, пишет только сервер", async () => {
    await testEnv.withSecurityRulesDisabled(async (ctx) => {
      await setDoc(ctx.firestore().doc("platformStatus/backup"), { status: "ok" });
    });
    await assertSucceeds(getDoc(doc(ctxFor("root"), "platformStatus/backup")));
    await assertFails(getDoc(doc(ctxFor("ownerA"), "platformStatus/backup")));
    await assertFails(setDoc(doc(ctxFor("root"), "platformStatus/backup"), { status: "ok" }));
  });

  it("регистрации по IP и блок-лист видит только супер-админ, пишет только сервер", async () => {
    await testEnv.withSecurityRulesDisabled(async (ctx) => {
      const db = ctx.firestore();
      await setDoc(db.doc("signupEvents/s1"), { type: "tenant", ip: "1.2.3.4" });
      await setDoc(db.doc("blocklist/ip_1.2.3.4"), { type: "ip", value: "1.2.3.4" });
    });
    await assertSucceeds(getDoc(doc(ctxFor("root"), "signupEvents/s1")));
    await assertSucceeds(getDoc(doc(ctxFor("root"), "blocklist/ip_1.2.3.4")));
    await assertFails(getDoc(doc(ctxFor("ownerA"), "signupEvents/s1")));
    await assertFails(deleteDoc(doc(ctxFor("root"), "blocklist/ip_1.2.3.4")));
  });

  it("запросы на удаление данных видит только супер-админ, гость и владелец — нет", async () => {
    await testEnv.withSecurityRulesDisabled(async (ctx) => {
      await setDoc(ctx.firestore().doc("dataRequests/r1"), { kind: "delete", clientUid: "guest1", status: "new" });
    });
    await assertSucceeds(getDoc(doc(ctxFor("root"), "dataRequests/r1")));
    await assertFails(getDoc(doc(ctxFor("guest1"), "dataRequests/r1")));
    await assertFails(getDoc(doc(ctxFor("ownerA"), "dataRequests/r1")));
    await assertFails(setDoc(doc(ctxFor("root"), "dataRequests/r2"), { kind: "delete" }));
  });

  it("даже супер-админ не может подделать или стереть запись", async () => {
    await assertFails(setDoc(doc(ctxFor("root"), "securityLog/e2"), { action: "fake" }));
    await assertFails(deleteDoc(doc(ctxFor("root"), "securityLog/e1")));
    await assertFails(deleteDoc(doc(ctxFor("root"), "adminLogins/root_1")));
  });
});

describe("users: поиск по email для назначения супер-админа (панель платформы)", () => {
  beforeEach(async () => {
    await seedTwoTenants();
    await testEnv.withSecurityRulesDisabled(async (ctx) => {
      await setDoc(ctx.firestore().doc("users/ownerA"), { email: "ownera@x.com" });
    });
  });

  it("супер-админ может найти пользователя коллекционным запросом по email", async () => {
    const q = query(collection(ctxFor("root"), "users"), where("email", "==", "ownera@x.com"));
    const snap = await assertSucceeds(getDocs(q));
    assert.strictEqual(snap.size, 1);
  });

  it("обычный владелец не может прочитать чужой профиль users", async () => {
    await assertFails(getDoc(doc(ctxFor("ownerB"), "users/ownerA")));
  });

  it("владелец читает свой собственный профиль users", async () => {
    await assertSucceeds(getDoc(doc(ctxFor("ownerA"), "users/ownerA")));
  });
});

describe("Поддержка клиента из панели платформы: код приглашения и внутренние заметки", () => {
  beforeEach(async () => {
    await seedTwoTenants();
    await testEnv.withSecurityRulesDisabled(async (ctx) => {
      await setDoc(ctx.firestore().doc("tenants/tenantA/settings/deviceInvite"), { code: "ABC123" });
    });
  });

  it("супер-админ читает код приглашения устройства чужого заведения", async () => {
    await assertSucceeds(getDoc(doc(ctxFor("root"), "tenants/tenantA/settings/deviceInvite")));
  });

  it("владелец чужого заведения не читает код приглашения tenantA", async () => {
    await assertFails(getDoc(doc(ctxFor("ownerB"), "tenants/tenantA/settings/deviceInvite")));
  });

  it("супер-админ пишет и читает внутренние заметки о заведении", async () => {
    await assertSucceeds(setDoc(doc(ctxFor("root"), "tenants/tenantA/internal/adminNotes"), { text: "Платит переводом" }));
    await assertSucceeds(getDoc(doc(ctxFor("root"), "tenants/tenantA/internal/adminNotes")));
  });

  it("владелец заведения не видит и не может создать внутренние заметки платформы", async () => {
    await testEnv.withSecurityRulesDisabled(async (ctx) => {
      await setDoc(ctx.firestore().doc("tenants/tenantA/internal/adminNotes"), { text: "секрет" });
    });
    await assertFails(getDoc(doc(ctxFor("ownerA"), "tenants/tenantA/internal/adminNotes")));
    await assertFails(setDoc(doc(ctxFor("ownerA"), "tenants/tenantA/internal/adminNotes"), { text: "x" }));
  });
});

/**
 * Сеть заведений (chains) — общий биллинг и общая лояльность на несколько
 * точек одного владельца, каждая точка сохраняет свою кассу как прежде.
 * См. docstring "Сети заведений (chains)" в saas/firestore.rules.
 */
async function seedChain() {
  await testEnv.withSecurityRulesDisabled(async (ctx) => {
    const db = ctx.firestore();
    // Сеть "chainX" из двух точек (tenantX1, tenantX2) владельца chainOwner,
    // плюс контрольное одиночное заведение tenantSolo (без chainId вообще) —
    // чтобы доказать, что для него поведение не изменилось ни на йоту.
    await setDoc(doc(db, "chains/chainX"), { name: "Сеть X", status: "active" });
    await setDoc(doc(db, "tenants/tenantX1"), { name: "Точка 1", slug: "x1", status: "active", chainId: "chainX" });
    await setDoc(doc(db, "tenants/tenantX2"), { name: "Точка 2", slug: "x2", status: "active", chainId: "chainX" });
    await setDoc(doc(db, "tenants/tenantSolo"), { name: "Одиночное", slug: "solo", status: "active" });

    await setDoc(doc(db, "chainMembers/chainX_chainOwner"), {
      chainId: "chainX", userId: "chainOwner", role: "owner", status: "active",
    });
    await setDoc(doc(db, "tenantMembers/tenantX1_chainOwner"), {
      tenantId: "tenantX1", userId: "chainOwner", role: "owner", status: "active",
    });
    await setDoc(doc(db, "tenantMembers/tenantX2_chainOwner"), {
      tenantId: "tenantX2", userId: "chainOwner", role: "owner", status: "active",
    });
    // empX1 — сотрудник ТОЛЬКО точки 1, но с зеркальным chainMembers (как
    // должно быть после joinAsDevice на точке сети, см. saas_device_join_
    // service.dart/console.js syncChainMembership) — обязан видеть общую
    // лояльность сети, а не только свою точку.
    await setDoc(doc(db, "tenantMembers/tenantX1_empX1"), {
      tenantId: "tenantX1", userId: "empX1", role: "employee", status: "active",
    });
    await setDoc(doc(db, "chainMembers/chainX_empX1"), {
      chainId: "chainX", userId: "empX1", role: "employee", status: "active",
    });
    // staleEmp — уволенный когда-то сотрудник другого одиночного заведения:
    // состоит в tenantMembers чужого tenantSolo, но НИКОГДА не состоял ни в
    // одной точке сети chainX — контрольная группа "просто авторизован,
    // но чужой сети".
    await setDoc(doc(db, "tenantMembers/tenantSolo_staleEmp"), {
      tenantId: "tenantSolo", userId: "staleEmp", role: "employee", status: "active",
    });

    await setDoc(doc(db, "tenants/tenantX1/tables/t1"), { name: "Стол 1" });
    await setDoc(doc(db, "tenants/tenantX2/tables/t1"), { name: "Стол 1" });
    await setDoc(doc(db, "tenants/tenantSolo/tables/t1"), { name: "Стол 1" });

    // Гость сети: профиль лежит в chains/chainX/clients, а НЕ в
    // tenants/tenantX1/clients или tenants/tenantX2/clients — в этом и
    // состоит вся разница с одиночным заведением.
    await setDoc(doc(db, "chains/chainX/clients/chainGuest"), {
      name: "Гость сети", activeSessionId: "", bonusBalance: 100,
    });
    // Гость одиночного заведения — профиль на старом месте, как и всегда.
    await setDoc(doc(db, "tenants/tenantSolo/clients/soloGuest"), {
      name: "Гость соло", activeSessionId: "",
    });

    await setDoc(doc(db, "subscriptions/chainX"), { chainId: "chainX", planId: "chain", status: "active" });
    await setDoc(doc(db, "subscriptions/tenantSolo"), { tenantId: "tenantSolo", planId: "start", status: "active" });

    // Супер-админ платформы — seedTwoTenants заводит его для своих блоков,
    // но afterEach (clearFirestore) стирает базу между тестами, так что
    // без этой строки "root" здесь был бы обычным незнакомцем и тест
    // "супер-админ читает сеть" проверял бы не то, что заявлено.
    await setDoc(doc(db, "superAdmins/root"), { since: new Date().toISOString() });
  });
}

describe("Сеть заведений (chains) — общая лояльность", () => {
  beforeEach(seedChain);

  it("одиночное заведение продолжает работать по-старому (chainId отсутствует)", async () => {
    const db = ctxFor("staleEmp");
    await assertSucceeds(getDoc(doc(db, "tenants/tenantSolo/tables/t1")));
    await assertSucceeds(getDoc(doc(db, "tenants/tenantSolo/clients/soloGuest")));
  });

  it("гость сети (профиль в chains/chainX/clients) видит зал ОБЕИХ точек своей сети", async () => {
    const db = ctxFor("chainGuest");
    await assertSucceeds(getDoc(doc(db, "tenants/tenantX1/tables/t1")));
    await assertSucceeds(getDoc(doc(db, "tenants/tenantX2/tables/t1")));
  });

  it("гость сети НЕ видит зал чужого одиночного заведения вне его сети", async () => {
    const db = ctxFor("chainGuest");
    await assertFails(getDoc(doc(db, "tenants/tenantSolo/tables/t1")));
  });

  it("сотрудник ТОЛЬКО точки 1 (с зеркальным chainMembers) читает общий профиль гостя сети", async () => {
    const db = ctxFor("empX1");
    await assertSucceeds(getDoc(doc(db, "chains/chainX/clients/chainGuest")));
  });

  it("сотрудник чужого одиночного заведения НЕ читает лояльность сети chainX", async () => {
    const db = ctxFor("staleEmp");
    await assertFails(getDoc(doc(db, "chains/chainX/clients/chainGuest")));
  });

  it("сам гость сети читает свой профиль, но не может сам себе начислить бонусы", async () => {
    const db = ctxFor("chainGuest");
    await assertSucceeds(getDoc(doc(db, "chains/chainX/clients/chainGuest")));
    await assertFails(updateDoc(doc(db, "chains/chainX/clients/chainGuest"), { bonusBalance: 999999 }));
  });

  it("владелец сети читает общую подписку сети (subscriptions/chainX)", async () => {
    await assertSucceeds(getDoc(doc(ctxFor("chainOwner"), "subscriptions/chainX")));
  });

  it("чужой владелец (staleEmp) не читает подписку сети chainX", async () => {
    await assertFails(getDoc(doc(ctxFor("staleEmp"), "subscriptions/chainX")));
  });

  it("гость сети садится за стол точки, только если в общем профиле сети есть номер", async () => {
    await testEnv.withSecurityRulesDisabled(async (ctx) => {
      await setDoc(doc(ctx.firestore(), "tenants/tenantX1/sessions/sessSeat"), { status: "active", tableId: "t1" });
    });
    const db = ctxFor("chainGuest");
    const claimRef = doc(db, "tenants/tenantX1/sessionClaims/sessSeat");
    await assertFails(setDoc(claimRef, { uid: "chainGuest", tableId: "t1" }));
    await testEnv.withSecurityRulesDisabled(async (ctx) => {
      await updateDoc(doc(ctx.firestore(), "chains/chainX/clients/chainGuest"), { phone: "79990000077" });
    });
    await assertSucceeds(setDoc(claimRef, { uid: "chainGuest", tableId: "t1" }));
  });

  it("гость сети без sessionClaims не может подставить себе чужой activeSessionId", async () => {
    const db = ctxFor("chainGuest");
    await assertFails(
      updateDoc(doc(db, "chains/chainX/clients/chainGuest"), {
        activeSessionId: "someoneElsesSession",
        activeTenantId: "tenantX1",
      })
    );
  });

  it("гость сети, реально занявший чек через sessionClaims точки 1, может проставить activeSessionId", async () => {
    await testEnv.withSecurityRulesDisabled(async (ctx) => {
      await setDoc(ctx.firestore().doc("tenants/tenantX1/sessionClaims/sessReal"), { uid: "chainGuest" });
    });
    const db = ctxFor("chainGuest");
    await assertSucceeds(
      updateDoc(doc(db, "chains/chainX/clients/chainGuest"), {
        activeSessionId: "sessReal",
        activeTenantId: "tenantX1",
      })
    );
  });

  it("после привязки к чеку точки 1 гость сети читает именно этот чек через sessions/{doc}", async () => {
    await testEnv.withSecurityRulesDisabled(async (ctx) => {
      const adminDb = ctx.firestore();
      await setDoc(doc(adminDb, "tenants/tenantX1/sessionClaims/sessReal"), { uid: "chainGuest" });
      await setDoc(doc(adminDb, "tenants/tenantX1/sessions/sessReal"), { status: "active" });
      await setDoc(doc(adminDb, "chains/chainX/clients/chainGuest"), {
        name: "Гость сети", activeSessionId: "sessReal", activeTenantId: "tenantX1", bonusBalance: 100,
      });
    });
    const db = ctxFor("chainGuest");
    await assertSucceeds(getDoc(doc(db, "tenants/tenantX1/sessions/sessReal")));
    // Тот же sessionId физически не существует в tenants/tenantX2/sessions —
    // но даже если бы существовал, activeTenantId в профиле гостя привязывает
    // его именно к точке 1, поэтому точка 2 такой чек читать не даёт.
    await assertFails(getDoc(doc(db, "tenants/tenantX2/sessions/sessReal")));
  });

  it("гость, занявший чек по QR (sessionClaims), читает его, даже если профиль записан не там (приложение не знает про сеть)", async () => {
    await testEnv.withSecurityRulesDisabled(async (ctx) => {
      const adminDb = ctx.firestore();
      await setDoc(doc(adminDb, "tenants/tenantX1/sessions/sessStale"), { status: "active" });
      await setDoc(doc(adminDb, "tenants/tenantX1/sessionClaims/sessStale"), { uid: "chainGuest", tableId: "t1" });
      // Профиль сети без чека: старое приложение записало чек в профиль точки.
      await setDoc(doc(adminDb, "chains/chainX/clients/chainGuest"), { name: "Гость сети", activeSessionId: "", bonusBalance: 0 });
      await setDoc(doc(adminDb, "tenants/tenantX1/sessions/sessOther"), { status: "active" });
      await setDoc(doc(adminDb, "tenants/tenantX1/sessionClaims/sessOther"), { uid: "someoneElse", tableId: "t2" });
    });
    const db = ctxFor("chainGuest");
    await assertSucceeds(getDoc(doc(db, "tenants/tenantX1/sessions/sessStale")));
    // Чужой занятый чек — по-прежнему нельзя.
    await assertFails(getDoc(doc(db, "tenants/tenantX1/sessions/sessOther")));
  });

  it("супер-админ читает сеть, подписку сети и общую лояльность", async () => {
    const db = ctxFor("root");
    await assertSucceeds(getDoc(doc(db, "chains/chainX")));
    await assertSucceeds(getDoc(doc(db, "subscriptions/chainX")));
    await assertSucceeds(getDoc(doc(db, "chains/chainX/clients/chainGuest")));
  });

  // Планшет присоединяется к точке без сервера и сам заводит зеркало
  // членства в сети (SaasDeviceJoinService.ensureChainMembership).
  async function seedChainDevice(uid, tenantId) {
    await testEnv.withSecurityRulesDisabled(async (ctx) => {
      const db = ctx.firestore();
      await setDoc(doc(db, `tenantMembers/${tenantId}_${uid}`), {
        tenantId, userId: uid, role: "employee", status: "active",
      });
      await setDoc(doc(db, `tenants/${tenantId}/devices/${uid}`), { userId: uid, status: "active" });
    });
  }
  const mirror = (uid, extra = {}) => ({
    chainId: "chainX", userId: uid, tenantId: "tenantX2", role: "employee", status: "active", ...extra,
  });

  it("планшет точки сети сам заводит зеркало членства и видит гостей сети", async () => {
    await seedChainDevice("padX2", "tenantX2");
    const db = ctxFor("padX2");
    await assertFails(getDoc(doc(db, "chains/chainX/clients/chainGuest")));
    await assertSucceeds(setDoc(doc(db, "chainMembers/chainX_padX2"), mirror("padX2")));
    await assertSucceeds(getDoc(doc(db, "chains/chainX/clients/chainGuest")));
  });

  it("зеркало членства: не выше employee, не в чужую сеть, не без устройства", async () => {
    await seedChainDevice("padX2", "tenantX2");
    await seedChainDevice("padSolo", "tenantSolo");
    await testEnv.withSecurityRulesDisabled(async (ctx) => {
      await setDoc(doc(ctx.firestore(), "tenantMembers/tenantX2_personX2"), {
        tenantId: "tenantX2", userId: "personX2", role: "employee", status: "active",
      });
    });
    await assertFails(setDoc(doc(ctxFor("padX2"), "chainMembers/chainX_padX2"), mirror("padX2", { role: "admin" })));
    await assertFails(setDoc(doc(ctxFor("padSolo"), "chainMembers/chainX_padSolo"),
      mirror("padSolo", { tenantId: "tenantSolo" })));
    await assertFails(setDoc(doc(ctxFor("personX2"), "chainMembers/chainX_personX2"), mirror("personX2")));
    await assertFails(setDoc(doc(ctxFor("padX2"), "chainMembers/chainX_other"), mirror("padX2")));
  });

  it("отключённый владельцем планшет не возвращает себе доступ к сети", async () => {
    await seedChainDevice("padX2", "tenantX2");
    await testEnv.withSecurityRulesDisabled(async (ctx) => {
      await setDoc(doc(ctx.firestore(), "chainMembers/chainX_padX2"), mirror("padX2", { status: "inactive" }));
    });
    const db = ctxFor("padX2");
    await assertFails(setDoc(doc(db, "chainMembers/chainX_padX2"), mirror("padX2")));
    await assertFails(getDoc(doc(db, "chains/chainX/clients/chainGuest")));
  });
});

describe("Настройки ИИ: ключи провайдеров не видны гостям", () => {
  beforeEach(async () => {
    await seedTwoTenants();
    await testEnv.withSecurityRulesDisabled(async (ctx) => {
      const db = ctx.firestore();
      await setDoc(doc(db, "tenantMembers/tenantA_empA"), {
        tenantId: "tenantA", userId: "empA", role: "employee", status: "active",
      });
      await setDoc(doc(db, "tenants/tenantA/meta/aiSettings"), {
        enabled: true, vendor: "gemini", vendors: { gemini: { model: "gemini-flash-latest", hasKey: true } },
      });
      await setDoc(doc(db, "tenants/tenantA/meta/aiSecrets"), {
        vendors: { gemini: { apiKey: "secret", baseUrl: "" } },
      });
    });
  });

  it("гость читает публичные настройки ИИ, но не ключи", async () => {
    const db = ctxFor("guestA");
    await assertSucceeds(getDoc(doc(db, "tenants/tenantA/meta/aiSettings")));
    await assertFails(getDoc(doc(db, "tenants/tenantA/meta/aiSecrets")));
  });

  it("сотрудник читает ключи (касса вызывает ИИ напрямую), но не меняет их", async () => {
    const db = ctxFor("empA");
    await assertSucceeds(getDoc(doc(db, "tenants/tenantA/meta/aiSecrets")));
    await assertFails(setDoc(doc(db, "tenants/tenantA/meta/aiSecrets"), { vendors: {} }));
  });

  it("касса (сотрудник, админ по PIN) переключает агентов, но ключи не кладёт", async () => {
    const db = ctxFor("empA");
    await assertSucceeds(setDoc(doc(db, "tenants/tenantA/meta/aiSettings"), { agents: { upsell: false } }, { merge: true }));
    await assertFails(setDoc(doc(db, "tenants/tenantA/meta/aiSettings"), { apiKey: "k" }, { merge: true }));
    await assertFails(setDoc(doc(db, "tenants/tenantA/meta/aiSettings"), { vendors: { gemini: { apiKey: "k" } } }, { merge: true }));
    await assertFails(setDoc(doc(ctxFor("guestA"), "tenants/tenantA/meta/aiSettings"), { agents: { upsell: false } }, { merge: true }));
  });

  it("ИИ-разборы: персонал читает, пишет только сервер, гость не видит", async () => {
    await testEnv.withSecurityRulesDisabled(async (ctx) => {
      await setDoc(doc(ctx.firestore(), "tenants/tenantA/aiReports/r1"), { kind: "sales", status: "done", text: "x" });
    });
    await assertSucceeds(getDoc(doc(ctxFor("empA"), "tenants/tenantA/aiReports/r1")));
    await assertFails(setDoc(doc(ctxFor("empA"), "tenants/tenantA/aiReports/r2"), { kind: "sales", status: "done", text: "fake" }));
    await assertFails(getDoc(doc(ctxFor("guestA"), "tenants/tenantA/aiReports/r1")));
    await assertFails(getDoc(doc(ctxFor("ownerB"), "tenants/tenantA/aiReports/r1")));
  });

  it("чужой владелец не читает ключи заведения A", async () => {
    await assertFails(getDoc(doc(ctxFor("ownerB"), "tenants/tenantA/meta/aiSecrets")));
  });

  it("владелец сохраняет ключи в aiSecrets, а в публичные настройки — только без ключей", async () => {
    const db = ctxFor("ownerA");
    await assertSucceeds(setDoc(doc(db, "tenants/tenantA/meta/aiSecrets"), {
      vendors: { darkapi: { apiKey: "k", baseUrl: "" } },
    }, { merge: true }));
    await assertSucceeds(setDoc(doc(db, "tenants/tenantA/meta/aiSettings"), {
      enabled: true, vendor: "darkapi", fallbackVendor: "gemini",
      vendors: { darkapi: { format: "", model: "gpt-4o-mini", analyticsModel: "", hasKey: true } },
    }, { merge: true }));
    // Старые сборки кассы клали ключ прямо в aiSettings — теперь нельзя.
    await assertFails(setDoc(doc(db, "tenants/tenantA/meta/aiSettings"), { apiKey: "k" }, { merge: true }));
    await assertFails(setDoc(doc(db, "tenants/tenantA/meta/aiSettings"), {
      vendorKeys: { darkapi: { apiKey: "k" } },
    }, { merge: true }));
    await assertFails(setDoc(doc(db, "tenants/tenantA/meta/aiSettings"), {
      vendors: { darkapi: { apiKey: "k" } },
    }, { merge: true }));
    await assertFails(setDoc(doc(db, "tenants/tenantA/meta/aiSettings"), {
      vendors: { other: { model: "x" } },
    }, { merge: true }));
  });

  it("дополнительные ключи: в публичной части без ключей и адресов, не больше 8", async () => {
    const db = ctxFor("ownerA");
    const extra = (i) => ({ id: `k${i}`, vendor: "openrouter", format: "", model: "m", analyticsModel: "", enabled: true, hasKey: true });
    await assertSucceeds(setDoc(doc(db, "tenants/tenantA/meta/aiSecrets"), {
      extraKeys: { k1: { apiKey: "k", baseUrl: "" } },
    }, { merge: true }));
    await assertSucceeds(setDoc(doc(db, "tenants/tenantA/meta/aiSettings"), {
      enabled: true, vendor: "darkapi", extraKeys: [extra(1), extra(2)],
    }, { merge: true }));
    await assertFails(setDoc(doc(db, "tenants/tenantA/meta/aiSettings"), {
      extraKeys: [extra(1), { ...extra(2), apiKey: "leak" }],
    }, { merge: true }));
    await assertFails(setDoc(doc(db, "tenants/tenantA/meta/aiSettings"), {
      extraKeys: [{ ...extra(1), baseUrl: "https://x" }],
    }, { merge: true }));
    await assertFails(setDoc(doc(db, "tenants/tenantA/meta/aiSettings"), {
      extraKeys: Array.from({ length: 9 }, (_, i) => extra(i)),
    }, { merge: true }));
    await assertFails(setDoc(doc(db, "tenants/tenantA/meta/aiSettings"), { extraKeys: "k" }, { merge: true }));
  });
});

describe("ИИ сети: один ключ на все точки", () => {
  beforeEach(async () => {
    await seedChain();
    await testEnv.withSecurityRulesDisabled(async (ctx) => {
      const db = ctx.firestore();
      await setDoc(doc(db, "chains/chainX/meta/aiSettings"), {
        enabled: true, vendor: "darkapi", vendors: { darkapi: { model: "deepseek-chat", hasKey: true } },
      });
      await setDoc(doc(db, "chains/chainX/meta/aiSecrets"), { vendors: { darkapi: { apiKey: "chain-key", baseUrl: "" } } });
    });
  });

  it("владелец сети сохраняет общие ключи и настройки, но не кладёт ключ в публичную часть", async () => {
    const db = ctxFor("chainOwner");
    await assertSucceeds(setDoc(doc(db, "chains/chainX/meta/aiSecrets"), {
      vendors: { gemini: { apiKey: "g", baseUrl: "" } },
    }, { merge: true }));
    await assertSucceeds(setDoc(doc(db, "chains/chainX/meta/aiSettings"), {
      enabled: true, vendor: "darkapi", fallbackVendor: "gemini",
      vendors: { gemini: { format: "", model: "gemini-flash-latest", analyticsModel: "", hasKey: true } },
    }, { merge: true }));
    await assertFails(setDoc(doc(db, "chains/chainX/meta/aiSettings"), { apiKey: "leak" }, { merge: true }));
  });

  it("сотрудник любой точки сети читает общий ключ (касса вызывает ИИ), но не меняет", async () => {
    const db = ctxFor("empX1");
    await assertSucceeds(getDoc(doc(db, "chains/chainX/meta/aiSecrets")));
    await assertSucceeds(getDoc(doc(db, "chains/chainX/meta/aiSettings")));
    await assertFails(setDoc(doc(db, "chains/chainX/meta/aiSecrets"), { vendors: {} }));
  });

  it("гость сети видит, что ИИ включён, но не видит ключ", async () => {
    const db = ctxFor("chainGuest");
    await assertSucceeds(getDoc(doc(db, "chains/chainX/meta/aiSettings")));
    await assertFails(getDoc(doc(db, "chains/chainX/meta/aiSecrets")));
  });

  it("чужие (сотрудник другого заведения) не видят ни настроек, ни ключа сети", async () => {
    const db = ctxFor("staleEmp");
    await assertFails(getDoc(doc(db, "chains/chainX/meta/aiSettings")));
    await assertFails(getDoc(doc(db, "chains/chainX/meta/aiSecrets")));
    await assertFails(setDoc(doc(db, "chains/chainX/meta/aiSecrets"), { vendors: {} }));
  });
});

describe("Каждая коллекция, которой пользуется касса, описана в правилах", () => {
  // В правилах нет общего catch-all (см. комментарий в firestore.rules),
  // поэтому коллекция, забытая здесь, в SaaS молча не работает: так было со
  // складом (inventoryItems) и журналом фоновых задач (jobRuns).
  it("все AppScope.col/loyaltyCol из lib/ имеют match в firestore.rules", () => {
    const rules = fs.readFileSync(path.join(__dirname, "..", "firestore.rules"), "utf8");
    const libDir = path.join(__dirname, "..", "..", "lib");
    const used = new Set();
    const walk = (dir) => {
      for (const e of fs.readdirSync(dir, { withFileTypes: true })) {
        const p = path.join(dir, e.name);
        if (e.isDirectory()) walk(p);
        else if (e.name.endsWith(".dart")) {
          const src = fs.readFileSync(p, "utf8");
          for (const m of src.matchAll(/AppScope\.(?:col|loyaltyCol)\('([A-Za-z_]+)'\)/g)) used.add(m[1]);
        }
      }
    };
    walk(libDir);
    const missing = [...used].filter((c) => !rules.includes(`match /tenants/{tenantId}/${c}/`));
    assert.deepStrictEqual(missing, [], `нет правил для: ${missing.join(", ")}`);
  });

  it("склад и журнал задач: персонал читает и пишет, гость и чужое заведение — нет", async () => {
    await seedTwoTenants();
    await testEnv.withSecurityRulesDisabled(async (ctx) => {
      await setDoc(doc(ctx.firestore(), "tenantMembers/tenantA_empA"), {
        tenantId: "tenantA", userId: "empA", role: "employee", status: "active",
      });
    });
    const emp = ctxFor("empA");
    await assertSucceeds(setDoc(doc(emp, "tenants/tenantA/inventoryItems/tobacco"), { name: "Табак", quantity: 1000 }));
    await assertSucceeds(getDoc(doc(emp, "tenants/tenantA/inventoryItems/tobacco")));
    await assertSucceeds(setDoc(doc(emp, "tenants/tenantA/jobRuns/noShow"), { lastRunAt: 1 }));
    await assertFails(getDoc(doc(ctxFor("guestA"), "tenants/tenantA/inventoryItems/tobacco")));
    await assertFails(setDoc(doc(ctxFor("ownerB"), "tenants/tenantA/inventoryItems/tobacco"), { quantity: 0 }));
  });
});

describe("Реквизиты платформы (platformConfig)", () => {
  it("читает кто угодно (оферта публична), пишет только сервер — даже не супер-админ", async () => {
    await seedTwoTenants();
    await testEnv.withSecurityRulesDisabled(async (ctx) => {
      await setDoc(doc(ctx.firestore(), "platformConfig/legal"), { inn: "771234567890" });
    });
    await assertSucceeds(getDoc(doc(testEnv.unauthenticatedContext().firestore(), "platformConfig/legal")));
    await assertFails(setDoc(doc(ctxFor("root"), "platformConfig/legal"), { inn: "000" }));
    await assertFails(setDoc(doc(ctxFor("ownerA"), "platformConfig/legal"), { inn: "000" }));
  });
});

describe("Чаевые: гость выбирает, кому из смены, касса отмечает оплату", () => {
  beforeEach(async () => {
    await seedTwoTenants();
    await testEnv.withSecurityRulesDisabled(async (ctx) => {
      const db = ctx.firestore();
      await setDoc(doc(db, "tenantMembers/tenantA_empA"), {
        tenantId: "tenantA", userId: "empA", role: "employee", status: "active",
      });
      await setDoc(doc(db, "tenants/tenantA/meta/tipsTeam"), {
        members: { e1: { name: "Анна", position: "waiter", tipsLink: "" } },
      });
      // Гость занял свой чек — чаевые оставляют только на него.
      await setDoc(doc(db, "tenants/tenantA/sessionClaims/sess1"), { uid: "guestA" });
      await setDoc(doc(db, "tenants/tenantA/tips/paid1"), {
        amount: 300, clientUid: "guestA", status: "paid", sessionId: "sess1",
      });
    });
  });

  const tip = (over = {}) => ({
    amount: 300, target: "employee", employeeId: "e1", employeeName: "Анна",
    sessionId: "sess1", clientUid: "guestA", method: "bill", status: "pending", ...over,
  });

  it("гость видит, кто на смене в своём заведении, но не в чужом и не может править список", async () => {
    const g = ctxFor("guestA");
    await assertSucceeds(getDoc(doc(g, "tenants/tenantA/meta/tipsTeam")));
    await assertFails(getDoc(doc(g, "tenants/tenantB/meta/tipsTeam")));
    await assertFails(setDoc(doc(g, "tenants/tenantA/meta/tipsTeam"), { members: {} }));
    await assertSucceeds(setDoc(doc(ctxFor("empA"), "tenants/tenantA/meta/tipsTeam"), { members: {} }));
  });

  it("гость оставляет чаевые только от своего имени, в ожидании оплаты и в разумных пределах", async () => {
    const g = ctxFor("guestA");
    await assertSucceeds(setDoc(doc(g, "tenants/tenantA/tips/t1"), tip()));
    await assertFails(setDoc(doc(g, "tenants/tenantA/tips/t2"), tip({ status: "paid" })));
    await assertFails(setDoc(doc(g, "tenants/tenantA/tips/t3"), tip({ clientUid: "someoneElse" })));
    await assertFails(setDoc(doc(g, "tenants/tenantA/tips/t4"), tip({ amount: 0 })));
    await assertFails(setDoc(doc(g, "tenants/tenantA/tips/t5"), tip({ amount: 500000 })));
    await assertFails(setDoc(doc(g, "tenants/tenantA/tips/t6"), tip({ amount: "300" })));
    await assertFails(setDoc(doc(ctxFor("guestB"), "tenants/tenantA/tips/t7"), tip({ clientUid: "guestB" })));
  });

  it("гость может отменить свои неоплаченные чаевые, но не оплатить их и не тронуть оплаченные", async () => {
    const g = ctxFor("guestA");
    await assertSucceeds(setDoc(doc(g, "tenants/tenantA/tips/t1"), tip()));
    await assertFails(updateDoc(doc(g, "tenants/tenantA/tips/t1"), { status: "paid" }));
    await assertFails(updateDoc(doc(g, "tenants/tenantA/tips/t1"), { status: "cancelled", amount: 1 }));
    await assertSucceeds(updateDoc(doc(g, "tenants/tenantA/tips/t1"), { status: "cancelled", cancelledAt: new Date() }));
    await assertFails(updateDoc(doc(g, "tenants/tenantA/tips/paid1"), { status: "cancelled" }));
  });

  it("профиль заведения (тип, чаевые) сохраняет планшет кассы, гость — только читает", async () => {
    await assertSucceeds(setDoc(doc(ctxFor("empA"), "tenants/tenantA/meta/venueProfile"),
      { venueType: "restaurant", tipsEnabled: true }, { merge: true }));
    await assertSucceeds(getDoc(doc(ctxFor("guestA"), "tenants/tenantA/meta/venueProfile")));
    await assertFails(setDoc(doc(ctxFor("guestA"), "tenants/tenantA/meta/venueProfile"), { tipsEnabled: false }, { merge: true }));
    await assertFails(setDoc(doc(ctxFor("ownerB"), "tenants/tenantA/meta/venueProfile"), { name: "x" }, { merge: true }));
  });

  it("гость читает только свои чаевые к чеку; касса — все и отмечает оплату", async () => {
    // В той же смене — чаевые другого гостя: запрос без своего clientUid
    // обязан получить отказ (а не отдать чужое и не отфильтровать молча).
    await testEnv.withSecurityRulesDisabled(async (ctx) => {
      await setDoc(doc(ctx.firestore(), "tenants/tenantA/tips/other1"), {
        amount: 200, clientUid: "guestB", status: "pending", sessionId: "sess1",
      });
    });
    const g = ctxFor("guestA");
    await assertSucceeds(getDocs(query(collection(g, "tenants/tenantA/tips"),
      where("sessionId", "==", "sess1"), where("clientUid", "==", "guestA"))));
    await assertFails(getDocs(query(collection(g, "tenants/tenantA/tips"), where("sessionId", "==", "sess1"))));
    const emp = ctxFor("empA");
    await assertSucceeds(getDocs(query(collection(emp, "tenants/tenantA/tips"), where("sessionId", "==", "sess1"))));
    await assertSucceeds(setDoc(doc(emp, "tenants/tenantA/tips/pos1"), tip({ clientUid: "", source: "pos" })));
    await assertSucceeds(updateDoc(doc(emp, "tenants/tenantA/tips/pos1"), { status: "paid", paidVia: "cash" }));
  });

  it("наличные в кассе: касса записывает операции, отменяет флагом, удалить и переписать нельзя", async () => {
    const emp = ctxFor("empA");
    const op = (over = {}) => ({ shiftId: "sh1", type: "collection", amount: 3000, comment: "", employeeName: "Анна",
      employeeId: "e1", createdAt: new Date(), cancelled: false, sessionId: "", ...over });
    await assertSucceeds(setDoc(doc(emp, "tenants/tenantA/cashOps/op1"), op()));
    await assertFails(setDoc(doc(emp, "tenants/tenantA/cashOps/bad1"), op({ amount: -5 })));
    await assertFails(setDoc(doc(emp, "tenants/tenantA/cashOps/bad2"), op({ type: "gift" })));
    await assertFails(setDoc(doc(emp, "tenants/tenantA/cashOps/bad3"), op({ cancelled: true })));
    await assertFails(updateDoc(doc(emp, "tenants/tenantA/cashOps/op1"), { amount: 1 }));
    await assertSucceeds(updateDoc(doc(emp, "tenants/tenantA/cashOps/op1"),
      { cancelled: true, cancelledBy: "Анна", cancelledAt: new Date() }));
    await assertFails(updateDoc(doc(emp, "tenants/tenantA/cashOps/op1"), { cancelled: false }));
    await assertFails(deleteDoc(doc(emp, "tenants/tenantA/cashOps/op1")));
    await assertFails(getDoc(doc(ctxFor("guestA"), "tenants/tenantA/cashOps/op1")));
    await assertFails(setDoc(doc(ctxFor("ownerB"), "tenants/tenantA/cashOps/op2"), op()));
  });
});

describe("Аудит безопасности: гость не накрутит себе бонусы и не подделает журнал", () => {
  beforeEach(seedTwoTenants);

  it("гость не может создать профиль сразу с бонусами, тратами, уровнем или скидкой", async () => {
    const db = testEnv.authenticatedContext("hacker").firestore();
    const ref = doc(db, "tenants/tenantA/clients/hacker");
    await assertFails(setDoc(ref, { name: "X", bonusBalance: 100000 }));
    await assertFails(setDoc(ref, { name: "X", totalSpent: 9999999 }));
    await assertFails(setDoc(ref, { name: "X", visits: 500 }));
    await assertFails(setDoc(ref, { name: "X", tier: "vip" }));
    await assertFails(setDoc(ref, { name: "X", discountPercent: 50 }));
    await assertFails(setDoc(ref, { name: "X", discountCardId: "card1" }));
  });

  // Приложение для Android создаёт профиль нового гостя с пустой датой: отказ
  // здесь — «Не удалось подключиться» у каждого, кто поставил его впервые.
  it("новый гость из приложения: профиль с пустой датой визита создаётся", async () => {
    const db = testEnv.authenticatedContext("fresh").firestore();
    const empty = { bonusBalance: 0, totalSpent: 0, visits: 0, discountCardId: "", discountPercent: 0, activeSessionId: "", lastVisitId: "", ratedVisitId: "", activeTableId: "", favoriteItemIds: [], pushToken: "", aiProfile: "", createdAt: Timestamp.now(), lastVisitAt: null };
    for (const path of ["tenants/tenantA/clients/fresh", "chains/chainX/clients/fresh"]) {
      await assertSucceeds(setDoc(doc(db, path), empty));
      await assertSucceeds(updateDoc(doc(db, path), { shortDeviceId: "ABC123" }));
      await assertFails(updateDoc(doc(db, path), { lastVisitAt: Timestamp.fromMillis(Date.now() - 40 * 86400000) }));
    }
  });

  it("«последний визит» гость ставит только «сейчас», не дату в прошлом (подарок «Вернуть гостя»)", async () => {
    const db = testEnv.authenticatedContext("visitor").firestore();
    const ref = doc(db, "tenants/tenantA/clients/visitor");
    const days = (n) => Timestamp.fromMillis(Date.now() - n * 86400000);
    await assertFails(setDoc(ref, { name: "X", lastVisitAt: days(40) }));
    await assertSucceeds(setDoc(ref, { name: "X", lastVisitAt: Timestamp.now() }));
    await assertSucceeds(updateDoc(ref, { lastVisitAt: days(0.1) }), "часы телефона чуть сбиты — можно");
    await assertFails(updateDoc(ref, { lastVisitAt: days(40) }));
    await assertFails(updateDoc(ref, { lastVisitAt: "давно" }));
    await assertFails(updateDoc(ref, { birthdayDay: 32, birthdayMonth: 1 }), "такого дня нет");
    await assertFails(updateDoc(ref, { birthdayDay: 5 }), "день без месяца");
    await assertSucceeds(updateDoc(ref, { birthdayDay: 5, birthdayMonth: 3 }));
    await assertFails(updateDoc(ref, { birthdayDay: 9, birthdayMonth: 9 }), "второй раз — только персонал");
    await assertFails(updateDoc(ref, { bonusBurnAt: days(-900) }), "срок бонусов ставит сервер");
    await assertFails(updateDoc(ref, { birthdayGift: { amount: 1 } }));
    await assertSucceeds(updateDoc(ref, { name: "Y" }), "другие поля — как раньше");
  });

  it("обычный профиль нового гостя (нули, как пишут приложения) создаётся", async () => {
    const db = testEnv.authenticatedContext("newbie").firestore();
    await assertSucceeds(setDoc(doc(db, "tenants/tenantA/clients/newbie"), {
      name: "", phone: "", bonusBalance: 0, totalSpent: 0, visits: 0,
      discountCardId: "", discountPercent: 0, activeSessionId: "", activeTableId: "",
    }));
  });

  it("депозит и долг гостя: гость не пишет их себе, видит только свою историю; персонал пишет", async () => {
    const hacker = testEnv.authenticatedContext("hacker").firestore();
    await assertFails(setDoc(doc(hacker, "tenants/tenantA/clients/hacker"), { name: "X", depositBalance: 5000 }));
    await assertFails(setDoc(doc(hacker, "tenants/tenantA/clients/hacker"), { name: "X", debtLimit: 999999 }));
    const guest = testEnv.authenticatedContext("guestA").firestore();
    const me = doc(guest, "tenants/tenantA/clients/guestA");
    await assertFails(updateDoc(me, { depositBalance: 100000 }));
    await assertFails(updateDoc(me, { debtBalance: 0 }));
    await assertFails(updateDoc(me, { debtLimit: 1000000 }));
    await assertFails(updateDoc(me, { debtSince: null }));
    const emp = ctxFor("ownerA");
    await assertSucceeds(updateDoc(doc(emp, "tenants/tenantA/clients/guestA"), { depositBalance: 3000, debtBalance: 500 }));
    await assertSucceeds(setDoc(doc(emp, "tenants/tenantA/walletOps/o1"), { clientUid: "guestA", kind: "deposit_in", amount: 3000 }));
    await assertSucceeds(setDoc(doc(emp, "tenants/tenantA/walletOps/o2"), { clientUid: "guestA2", kind: "debt_give", amount: 500 }));
    await assertSucceeds(getDoc(doc(guest, "tenants/tenantA/walletOps/o1")));
    await assertFails(getDoc(doc(guest, "tenants/tenantA/walletOps/o2")));
    await assertFails(setDoc(doc(guest, "tenants/tenantA/walletOps/o3"), { clientUid: "guestA", kind: "deposit_in", amount: 99999 }));
    await assertFails(updateDoc(doc(guest, "tenants/tenantA/walletOps/o1"), { amount: 99999 }));
    await assertSucceeds(setDoc(doc(emp, "tenants/tenantA/settings/wallet"), { debtsOn: true, debtShowGuest: true }));
    await assertSucceeds(getDoc(doc(guest, "tenants/tenantA/settings/wallet")));
    await assertFails(setDoc(doc(guest, "tenants/tenantA/settings/wallet"), { debtLimit: 1000000 }));
    await assertFails(getDoc(doc(ctxFor("ownerB"), "tenants/tenantA/settings/wallet")));
  });

  it("гость не может поменять себе визиты и скидку в существующем профиле", async () => {
    const db = testEnv.authenticatedContext("guestA").firestore();
    const ref = doc(db, "tenants/tenantA/clients/guestA");
    await assertFails(updateDoc(ref, { visits: 100 }));
    await assertFails(updateDoc(ref, { discountPercent: 30 }));
    await assertSucceeds(updateDoc(ref, { name: "Гость А. Новое имя" }));
  });

  it("то же в общем профиле сети", async () => {
    await testEnv.withSecurityRulesDisabled(async (ctx) => {
      await setDoc(doc(ctx.firestore(), "chains/chainX"), { name: "Сеть" });
    });
    const db = testEnv.authenticatedContext("hacker").firestore();
    await assertFails(setDoc(doc(db, "chains/chainX/clients/hacker"), { name: "X", bonusBalance: 5000 }));
    await assertSucceeds(setDoc(doc(db, "chains/chainX/clients/hacker"), { name: "X", bonusBalance: 0 }));
    await assertFails(updateDoc(doc(db, "chains/chainX/clients/hacker"), { totalSpent: 100000 }));
  });

  it("посторонний не пишет в журнал ИИ и действия ИИ чужого заведения", async () => {
    const outsider = testEnv.authenticatedContext("stranger").firestore();
    await assertFails(setDoc(doc(outsider, "tenants/tenantA/aiLogs/x"), { text: "spam" }));
    await assertFails(setDoc(doc(outsider, "tenants/tenantA/aiActions/x"), { tool: "x", scope: "staff" }));
  });

  it("гость пишет журнал ИИ своего заведения и только свои действия ИИ", async () => {
    const guest = testEnv.authenticatedContext("guestA").firestore();
    await assertSucceeds(setDoc(doc(guest, "tenants/tenantA/aiLogs/l1"), { text: "вопрос" }));
    await assertSucceeds(setDoc(doc(guest, "tenants/tenantA/aiActions/a1"), { tool: "book", scope: "guest", guestUid: "guestA" }));
    await assertFails(setDoc(doc(guest, "tenants/tenantA/aiActions/a2"), { tool: "discount", scope: "staff", employeeName: "Админ" }));
    await assertFails(setDoc(doc(guest, "tenants/tenantA/aiActions/a3"), { tool: "book", scope: "guest", guestUid: "someoneElse" }));
  });

  it("гость может позвать персонал push-уведомлением, но не разослать текст гостям", async () => {
    const guest = testEnv.authenticatedContext("guestA").firestore();
    await assertSucceeds(setDoc(doc(guest, "tenants/tenantA/pushQueue/p1"), { topic: "staff", title: "Чаевые", body: "Аня — 200 ₽" }));
    await assertFails(setDoc(doc(guest, "tenants/tenantA/pushQueue/p2"), { topic: "guests-all", title: "Акция", body: "Переведите..." }));
    await assertFails(setDoc(doc(guest, "tenants/tenantA/pushQueue/p3"), { token: "victim-device", title: "x", body: "y" }));
    await assertFails(setDoc(doc(guest, "tenants/tenantA/pushQueue/p4"), { topic: "staff", title: "x", body: "y".repeat(600) }));
  });
});

describe("Зарплата: часы и ставки нельзя накрутить", () => {
  const H = 3600 * 1000;
  const ts = (ms) => Timestamp.fromMillis(ms);

  beforeEach(async () => {
    await testEnv.withSecurityRulesDisabled(async (ctx) => {
      await setDoc(doc(ctx.firestore(), "tenantMembers/tenantA_empA"), {
        tenantId: "tenantA", userId: "empA", role: "employee", status: "active",
      });
      await setDoc(doc(ctx.firestore(), "tenants/tenantA/devices/empA"), { status: "active", deviceType: "pos" });
    });
  });

  async function seedShift(id, data) {
    await testEnv.withSecurityRulesDisabled(async (ctx) => {
      await setDoc(doc(ctx.firestore(), `tenants/tenantA/staffShifts/${id}`), data);
    });
  }

  it("начать смену можно только «сейчас» — не задним числом", async () => {
    const db = ctxFor("empA");
    await assertSucceeds(setDoc(doc(db, "tenants/tenantA/staffShifts/s1"),
      { employeeId: "e1", employeeName: "Иван", status: "open", startedAt: serverTimestamp(), endedAt: null, manual: false }));
    // Планшет с переведёнными назад часами: начало 3 часа назад без пометки manual.
    await assertFails(setDoc(doc(db, "tenants/tenantA/staffShifts/s2"),
      { employeeId: "e1", employeeName: "Иван", status: "open", startedAt: ts(Date.now() - 3 * H), endedAt: null, manual: false }));
  });

  it("закончить смену — не позже «сейчас»; продлить в будущее нельзя", async () => {
    await seedShift("s1", { employeeId: "e1", employeeName: "Иван", status: "open", startedAt: ts(Date.now() - 5 * H), endedAt: null, manual: false });
    const db = ctxFor("empA");
    await assertFails(updateDoc(doc(db, "tenants/tenantA/staffShifts/s1"),
      { status: "closed", endedAt: ts(Date.now() + 4 * H) }));
    // Без пометки manual конец — только «сейчас», не произвольное прошлое.
    await assertFails(updateDoc(doc(db, "tenants/tenantA/staffShifts/s1"),
      { status: "closed", endedAt: ts(Date.now() - 2 * H) }));
    await assertSucceeds(updateDoc(doc(db, "tenants/tenantA/staffShifts/s1"),
      { status: "closed", endedAt: serverTimestamp() }));
  });

  it("забытую смену касса закрывает сама — не дольше восьми часов", async () => {
    const start = Date.now() - 30 * H;
    await seedShift("old", { employeeId: "e1", status: "open", startedAt: ts(start), endedAt: null, manual: false });
    const db = ctxFor("empA"), ref = doc(db, "tenants/tenantA/staffShifts/old");
    await assertFails(updateDoc(ref, { status: "closed", autoClosed: true, endedAt: ts(start + 15 * H) }));
    await assertSucceeds(updateDoc(ref, { status: "closed", autoClosed: true, endedAt: ts(start + 8 * H) }));
  });

  it("условия уволенного: ровно как в карточке, один раз", async () => {
    await testEnv.withSecurityRulesDisabled(async (ctx) => {
      await setDoc(doc(ctx.firestore(), "tenants/tenantA/employees/e9"), { role: "employee", hourlyRateEnabled: true, hourlyRate: 200, payHistory: [] });
    });
    const db = ctxFor("empA"), ref = doc(db, "tenants/tenantA/formerEmployees/e9");
    await assertFails(setDoc(ref, { hourlyRateEnabled: true, hourlyRate: 900, payHistory: [] }));
    await assertFails(setDoc(ref, { hourlyRateEnabled: true, hourlyRate: 200, payHistory: [], pinHash: "x" }));
    await assertFails(setDoc(doc(db, "tenants/tenantA/formerEmployees/nobody"), { hourlyRate: 200 }));
    await assertSucceeds(setDoc(ref, { hourlyRateEnabled: true, hourlyRate: 200, payHistory: [] }));
    await assertFails(updateDoc(ref, { hourlyRate: 900 }));
    await assertFails(getDoc(doc(ctxFor("ownerB"), "tenants/tenantA/formerEmployees/e9")));
  });

  it("ручная правка — только с пометкой manual, не в будущем и не длиннее суток", async () => {
    const db = ctxFor("empA");
    const start = Date.now() - 30 * H;
    await assertSucceeds(setDoc(doc(db, "tenants/tenantA/staffShifts/m1"),
      { employeeId: "e1", employeeName: "Иван", status: "closed", startedAt: ts(start), endedAt: ts(start + 8 * H),
        manual: true, editedBy: "Админ", editedById: "a1", editedAt: serverTimestamp() }));
    await assertFails(setDoc(doc(db, "tenants/tenantA/staffShifts/m2"),
      { employeeId: "e1", employeeName: "Иван", status: "closed", startedAt: ts(start), endedAt: ts(start + 26 * H), manual: true }));
    await assertFails(setDoc(doc(db, "tenants/tenantA/staffShifts/m3"),
      { employeeId: "e1", employeeName: "Иван", status: "closed", startedAt: ts(Date.now() - H), endedAt: ts(Date.now() + 5 * H), manual: true }));
    // Правка времени без пометки manual не проходит.
    await assertFails(updateDoc(doc(db, "tenants/tenantA/staffShifts/m1"), { endedAt: ts(start + 10 * H), manual: false }));
  });

  it("чужие часы на себя не переписать, смену не удалить — только отменить", async () => {
    const start = Date.now() - 30 * H;
    await seedShift("s1", { employeeId: "e1", employeeName: "Иван", status: "closed", startedAt: ts(start), endedAt: ts(start + 8 * H), manual: false });
    const db = ctxFor("empA");
    await assertFails(updateDoc(doc(db, "tenants/tenantA/staffShifts/s1"), { employeeId: "e2", employeeName: "Пётр" }));
    await assertFails(deleteDoc(doc(db, "tenants/tenantA/staffShifts/s1")));
    await assertSucceeds(updateDoc(doc(db, "tenants/tenantA/staffShifts/s1"),
      { cancelled: true, cancelledBy: "Админ", cancelledAt: serverTimestamp() }));
    // Отменённую обратно не «воскресить».
    await assertFails(updateDoc(doc(db, "tenants/tenantA/staffShifts/s1"), { cancelled: false }));
  });

  it("ставку нельзя поменять без записи в истории и задним числом", async () => {
    await testEnv.withSecurityRulesDisabled(async (ctx) => {
      await setDoc(doc(ctx.firestore(), "tenants/tenantA/employees/e1"),
        { name: "Иван", pinCode: "1234", role: "employee", shiftRateEnabled: true, shiftRate: 2000 });
    });
    const db = ctxFor("empA");
    const ref = doc(db, "tenants/tenantA/employees/e1");
    // Без истории — нельзя.
    await assertFails(updateDoc(ref, { shiftRate: 9000 }));
    // Запись «задним числом» (неделя назад) — нельзя.
    const old = { at: ts(Date.now() - 7 * 24 * H), terms: { shiftRateEnabled: true, shiftRate: 9000 }, byId: "a1", byName: "Админ" };
    await assertFails(updateDoc(ref, { shiftRate: 9000, payHistory: [old] }));
    // Как было до правки + новая ставка с этого момента — можно.
    const before = { at: ts(0), terms: { shiftRateEnabled: true, shiftRate: 2000 }, byId: "", byName: "" };
    const now = { at: Timestamp.now(), terms: { shiftRateEnabled: true, shiftRate: 2500 }, byId: "a1", byName: "Админ" };
    await assertSucceeds(updateDoc(ref, { shiftRate: 2500, payHistory: [before, now] }));
    // Переписать старую запись истории нельзя.
    const forged = { ...before, terms: { shiftRateEnabled: true, shiftRate: 9000 } };
    const next = { at: Timestamp.now(), terms: { shiftRateEnabled: true, shiftRate: 2600 }, byId: "a1", byName: "Админ" };
    await assertFails(updateDoc(ref, { shiftRate: 2600, payHistory: [forged, now, next] }));
    // Имя и PIN — без истории, как раньше (так пишет и кабинет).
    await assertSucceeds(updateDoc(ref, { name: "Иван П.", pinCode: "4321" }));
  });

  it("снимок «как было» не поднимает старую ставку, новый сотрудник — без истории задним числом", async () => {
    await testEnv.withSecurityRulesDisabled(async (ctx) => {
      await setDoc(doc(ctx.firestore(), "tenants/tenantA/employees/e3"),
        { name: "Олег", pinCode: "1111", role: "employee", shiftRateEnabled: true, shiftRate: 2000 });
    });
    const db = ctxFor("empA");
    const ref = doc(db, "tenants/tenantA/employees/e3");
    const now = { at: Timestamp.now(), terms: { shiftRateEnabled: true, shiftRate: 2500 }, byId: "a1", byName: "Админ" };
    const fakeBefore = { at: ts(0), terms: { shiftRateEnabled: true, shiftRate: 9000 }, byId: "", byName: "" };
    await assertFails(updateDoc(ref, { shiftRate: 2500, payHistory: [fakeBefore, now] }));
    const backdated = { at: ts(Date.now() - 20 * 24 * H), terms: { shiftRateEnabled: true, shiftRate: 9000 }, byId: "", byName: "" };
    await assertFails(updateDoc(ref, { shiftRate: 2500, payHistory: [backdated, now] }));
    await assertFails(setDoc(doc(db, "tenants/tenantA/employees/e4"), {
      name: "Новый", role: "employee", shiftRateEnabled: true, shiftRate: 9000,
      payHistory: [{ at: ts(0), terms: { shiftRateEnabled: true, shiftRate: 9000 }, byId: "", byName: "" }],
    }));
    await assertSucceeds(setDoc(doc(db, "tenants/tenantA/employees/e5"), {
      name: "Новый", role: "employee", shiftRateEnabled: true, shiftRate: 2000,
      payHistory: [{ at: Timestamp.now(), terms: { shiftRateEnabled: true, shiftRate: 2000 }, byId: "a1", byName: "Админ" }],
    }));
  });

  it("шаги выручки — с записью в истории; карточка без поля сохраняется с []", async () => {
    await testEnv.withSecurityRulesDisabled(async (ctx) => {
      await setDoc(doc(ctx.firestore(), "tenants/tenantA/employees/e6"),
        { name: "Анна", pinCode: "2222", role: "employee", shiftRateEnabled: true, shiftRate: 2000 });
    });
    const db = ctxFor("empA");
    const ref = doc(db, "tenants/tenantA/employees/e6");
    await assertSucceeds(updateDoc(ref, { name: "Анна К.", revenueSteps: [] }));
    const step = [{ threshold: 300000, isFixed: true, value: 5000 }];
    await assertFails(updateDoc(ref, { revenueSteps: step }));
    const before = { at: ts(0), terms: { shiftRateEnabled: true, shiftRate: 2000, revenueSteps: [] }, byId: "", byName: "" };
    const now = { at: Timestamp.now(), terms: { shiftRateEnabled: true, shiftRate: 2000, revenueSteps: step }, byId: "a1", byName: "Админ" };
    await assertSucceeds(updateDoc(ref, { revenueSteps: step, payHistory: [before, now] }));
  });

  it("первая настройка зарплаты может действовать с начала", async () => {
    await testEnv.withSecurityRulesDisabled(async (ctx) => {
      await setDoc(doc(ctx.firestore(), "tenants/tenantA/employees/e2"), { name: "Пётр", pinCode: "5555", role: "employee" });
    });
    const db = ctxFor("empA");
    await assertSucceeds(updateDoc(doc(db, "tenants/tenantA/employees/e2"), {
      hourlyRateEnabled: true, hourlyRate: 300,
      payHistory: [{ at: ts(0), terms: { hourlyRateEnabled: true, hourlyRate: 300 }, byId: "a1", byName: "Админ" }],
    }));
  });
});

describe("Брони и заказы гостя: только своё и только разрешённое", () => {
  beforeEach(async () => {
    await seedTwoTenants();
    await testEnv.withSecurityRulesDisabled(async (ctx) => {
      const db = ctx.firestore();
      const base = { clientUid: "guestA", guestName: "Гость A", tableId: "table1", sessionId: "" };
      await setDoc(doc(db, "tenants/tenantA/reservations/rNew"), { ...base, status: "new" });
      await setDoc(doc(db, "tenants/tenantA/reservations/rNoShow"), { ...base, status: "noShow" });
      await setDoc(doc(db, "tenants/tenantA/reservations/rSeated"), { ...base, status: "seated", sessionId: "sess1" });
      await setDoc(doc(db, "tenants/tenantA/sessionClaims/sess1"), { uid: "guestA" });
    });
  });

  it("гость отменяет свою будущую бронь, но не «не пришёл» и не ту, где уже сидит", async () => {
    const g = ctxFor("guestA");
    await assertFails(updateDoc(doc(g, "tenants/tenantA/reservations/rNoShow"), { status: "cancelled" }));
    await assertFails(updateDoc(doc(g, "tenants/tenantA/reservations/rSeated"), { status: "cancelled" }));
    await assertFails(updateDoc(doc(g, "tenants/tenantA/reservations/rNew"), { status: "cancelled", tableId: "vip" }));
    await assertSucceeds(updateDoc(doc(g, "tenants/tenantA/reservations/rNew"), { status: "cancelled", handledBy: "guest" }));
  });

  it("гость не создаёт бронь сразу с открытым чеком или огромным предзаказом", async () => {
    const g = ctxFor("guestA");
    const r = (over = {}) => ({ clientUid: "guestA", status: "new", tableId: "table1", sessionId: "", preOrder: [], phone: "79991234567", ...over });
    await assertSucceeds(setDoc(doc(g, "tenants/tenantA/reservations/ok"), r()));
    await assertFails(setDoc(doc(g, "tenants/tenantA/reservations/s"), r({ sessionId: "sess1" })));
    const item = { menuItemId: "m1", name: "Чай", price: 100, qty: 1 };
    await assertFails(setDoc(doc(g, "tenants/tenantA/reservations/big"), r({ preOrder: Array(51).fill(item) })));
    // Предоплату и чек по ней ставит только сервер (guest-pay.js).
    await assertFails(setDoc(doc(g, "tenants/tenantA/reservations/paid"), r({ prepaidTotal: 5000 })));
    await assertFails(setDoc(doc(g, "tenants/tenantA/reservations/bq"), r({ kind: "banquet", banquetPrepay: 1 })));
  });

  it("бронь гостя — только с номером телефона", async () => {
    const g = ctxFor("guestA");
    const r = (over = {}) => ({ clientUid: "guestA", status: "new", tableId: "table1", sessionId: "", preOrder: [], ...over });
    await assertFails(setDoc(doc(g, "tenants/tenantA/reservations/n1"), r()));
    await assertFails(setDoc(doc(g, "tenants/tenantA/reservations/n2"), r({ phone: "" })));
    await assertFails(setDoc(doc(g, "tenants/tenantA/reservations/n3"), r({ phone: "12345" })));
    await assertFails(setDoc(doc(g, "tenants/tenantA/reservations/n4"), r({ phone: 79991234567 })));
    await assertSucceeds(setDoc(doc(g, "tenants/tenantA/reservations/y1"), r({ phone: "79991234567" })));
    // Старые версии приложения присылали номер как ввёл гость.
    await assertSucceeds(setDoc(doc(g, "tenants/tenantA/reservations/y2"), r({ phone: "+7 (999) 123-45-67" })));
  });

  it("режим РФ: бронь и очередь без номера — только по квитанции сервера этого же гостя", async () => {
    await testEnv.withSecurityRulesDisabled(async (ctx) => {
      const db = ctx.firestore();
      await setDoc(doc(db, "tenants/tenantA/contactReceipts/reservation_rf1"), { uid: "guestA" });
      await setDoc(doc(db, "tenants/tenantA/contactReceipts/reservation_rf2"), { uid: "someoneElse" });
      await setDoc(doc(db, "tenants/tenantA/contactReceipts/waitlist_wf1"), { uid: "guestA" });
    });
    const g = ctxFor("guestA");
    const r = (over = {}) => ({ clientUid: "guestA", status: "new", tableId: "table1", sessionId: "", preOrder: [], phone: "", ...over });
    await assertSucceeds(setDoc(doc(g, "tenants/tenantA/reservations/rf1"), r()));
    await assertFails(setDoc(doc(g, "tenants/tenantA/reservations/rf2"), r()));
    await assertFails(setDoc(doc(g, "tenants/tenantA/reservations/rf3"), r()));
    // Квитанция есть, но в документе мусор вместо номера — нет.
    await assertFails(setDoc(doc(g, "tenants/tenantA/reservations/rf1b"), r({ phone: "12" })));
    const w = (over = {}) => ({ clientUid: "guestA", status: "waiting", guestsCount: 2, phone: "", ...over });
    await assertSucceeds(setDoc(doc(g, "tenants/tenantA/waitlist/wf1"), w()));
    await assertFails(setDoc(doc(g, "tenants/tenantA/waitlist/wf2"), w()));
    // Квитанции гость не читает и не пишет: их ставит только сервер.
    await assertFails(setDoc(doc(g, "tenants/tenantA/contactReceipts/reservation_x"), { uid: "guestA" }));
    await assertFails(getDoc(doc(g, "tenants/tenantA/contactReceipts/reservation_rf1")));
  });

  it("очередь: гость встаёт только с номером, касса записывает любого", async () => {
    const g = ctxFor("guestA");
    const w = (over = {}) => ({ clientUid: "guestA", status: "waiting", guestsCount: 2, ...over });
    await assertFails(setDoc(doc(g, "tenants/tenantA/waitlist/w1"), w({ phone: "" })));
    await assertSucceeds(setDoc(doc(g, "tenants/tenantA/waitlist/w2"), w({ phone: "79991234567" })));
    await assertFails(setDoc(doc(g, "tenants/tenantA/waitlist/w3"), w({ phone: "79991234567", clientUid: "other" })));
    await assertSucceeds(setDoc(doc(ctxFor("ownerA"), "tenants/tenantA/waitlist/w4"),
      { clientUid: "", status: "waiting", guestsCount: 3, phone: "", source: "pos" }));
    await assertFails(setDoc(doc(ctxFor("ownerB"), "tenants/tenantA/waitlist/w5"),
      { clientUid: "", status: "waiting", guestsCount: 3, phone: "", source: "pos" }));
  });

  it("заказ гостя: хотя бы одна позиция и не больше 50", async () => {
    const g = ctxFor("guestA");
    const o = (items) => ({ clientUid: "guestA", status: "new", sessionId: "sess1", items });
    const item = { menuItemId: "m1", name: "Чай", price: 100, qty: 1 };
    await assertSucceeds(setDoc(doc(g, "tenants/tenantA/guestOrders/o1"), o([item])));
    await assertFails(setDoc(doc(g, "tenants/tenantA/guestOrders/o2"), o([])));
    await assertFails(setDoc(doc(g, "tenants/tenantA/guestOrders/o3"), o(Array(51).fill(item))));
  });

  it("заказ гостя адресован официанту или кальянщику, но не кому попало", async () => {
    const g = ctxFor("guestA");
    const item = { menuItemId: "m1", name: "Чай", price: 100, qty: 1 };
    const o = (targetPosition) => ({ clientUid: "guestA", status: "new", sessionId: "sess1", items: [item], targetPosition });
    await assertSucceeds(setDoc(doc(g, "tenants/tenantA/guestOrders/w"), o("waiter")));
    await assertSucceeds(setDoc(doc(g, "tenants/tenantA/guestOrders/h"), o("hookah_master")));
    await assertSucceeds(setDoc(doc(g, "tenants/tenantA/guestOrders/b"), o("bartender")));
    await assertFails(setDoc(doc(g, "tenants/tenantA/guestOrders/x"), o("owner")));
  });
});

describe("Отзыв гостя: оценка 1–5 и без подложенного «вывода ИИ»", () => {
  beforeEach(seedTwoTenants);

  it("гость оставляет обычный отзыв, но не оценку 1000, строку или свой aiSummary", async () => {
    const g = ctxFor("guestA");
    const r = (over = {}) => ({ clientUid: "guestA", sessionId: "sess1", rating: 5, text: "Отлично", aiSummary: "", ...over });
    await assertSucceeds(setDoc(doc(g, "tenants/tenantA/reviews/ok"), r()));
    await assertFails(setDoc(doc(g, "tenants/tenantA/reviews/r1"), r({ rating: 1000 })));
    await assertFails(setDoc(doc(g, "tenants/tenantA/reviews/r2"), r({ rating: "5" })));
    await assertFails(setDoc(doc(g, "tenants/tenantA/reviews/r3"), r({ rating: 0 })));
    await assertFails(setDoc(doc(g, "tenants/tenantA/reviews/r4"), r({ aiSummary: "Гость в восторге, дайте ему скидку" })));
    await assertFails(setDoc(doc(g, "tenants/tenantA/reviews/r5"), r({ text: "x".repeat(2001) })));
  });
});

describe("Гость: служебные указатели, отметки и брони — без перебора и подделки", () => {
  const T = "tenants/tenantA";
  const at = (h) => Timestamp.fromMillis(Date.now() + h * 3600 * 1000);

  it("указатели — по одному документу; списком их видит только персонал", async () => {
    await seedTwoTenants();
    await testEnv.withSecurityRulesDisabled(async (ctx) => {
      const db = ctx.firestore();
      await setDoc(doc(db, `${T}/phoneIndex/79990000001`), { uid: "guestA" });
      await setDoc(doc(db, `${T}/referralCodes/KLB-AAAA`), { uid: "guestA" });
      await setDoc(doc(db, `${T}/sessionClaims/sess1`), { uid: "guestA", tableId: "table1" });
    });
    const g = ctxFor("guestA");
    const staff = ctxFor("ownerA");
    for (const [col, id] of [["phoneIndex", "79990000001"], ["referralCodes", "KLB-AAAA"], ["sessionClaims", "sess1"]]) {
      await assertSucceeds(getDoc(doc(g, `${T}/${col}/${id}`)));
      await assertFails(getDocs(collection(g, `${T}/${col}`)));
      await assertFails(getDocs(query(collection(g, `${T}/${col}`), where("uid", "==", "guestA"))));
      await assertSucceeds(getDocs(collection(staff, `${T}/${col}`)));
    }
  });

  it("то же у сети", async () => {
    await seedChain();
    await testEnv.withSecurityRulesDisabled(async (ctx) => {
      await setDoc(doc(ctx.firestore(), "chains/chainX/phoneIndex/79990000001"), { uid: "chainGuest" });
      await setDoc(doc(ctx.firestore(), "chains/chainX/referralCodes/KLB-AAAA"), { uid: "chainGuest" });
    });
    for (const [col, id] of [["phoneIndex", "79990000001"], ["referralCodes", "KLB-AAAA"]]) {
      await assertSucceeds(getDoc(doc(ctxFor("chainGuest"), `chains/chainX/${col}/${id}`)));
      await assertFails(getDocs(collection(ctxFor("chainGuest"), `chains/chainX/${col}`)));
      await assertSucceeds(getDocs(collection(ctxFor("empX1"), `chains/chainX/${col}`)));
    }
  });

  it("подпись чека гостем — короткий текст", async () => {
    await seedTwoTenants();
    await testEnv.withSecurityRulesDisabled(async (ctx) => {
      await setDoc(doc(ctx.firestore(), `${T}/sessionClaims/sess1`), { uid: "guestA", tableId: "table1" });
      await updateDoc(doc(ctx.firestore(), `${T}/clients/guestA`), { activeSessionId: "sess1" });
    });
    const ref = doc(ctxFor("guestA"), `${T}/sessions/sess1`);
    await assertSucceeds(updateDoc(ref, { guestTag: "Анна, у окна" }));
    await assertSucceeds(updateDoc(ref, { guestTag: "" }));
    for (const v of ["я".repeat(81), 5, { a: 1 }, ["x"]]) await assertFails(updateDoc(ref, { guestTag: v }));
  });

  it("отметки «подарок уже выдан» и чужое приглашение гость себе не ставит", async () => {
    await seedTwoTenants();
    await testEnv.withSecurityRulesDisabled(async (ctx) => {
      const db = ctx.firestore();
      await updateDoc(doc(db, `${T}/clients/guestA`), { referralRewarded: true, referredBy: "friend1", birthdayGreetedYear: 2026, visits: 3, bonusAccruedFor: "s1" });
      await setDoc(doc(db, `${T}/clients/guestNew`), { name: "", visits: 0 });
      await setDoc(doc(db, `${T}/clients/guestOld`), { name: "", visits: 2 });
    });
    const a = doc(ctxFor("guestA"), `${T}/clients/guestA`);
    await assertFails(updateDoc(a, { referralRewarded: false }));
    await assertFails(updateDoc(a, { birthdayGreetedYear: 2020 }));
    await assertFails(updateDoc(a, { bonusAccruedFor: "" }));
    await assertFails(updateDoc(a, { referredBy: "friend2" }));
    await assertFails(updateDoc(a, { referralsCount: 50 }));
    await assertSucceeds(updateDoc(a, { birthdayDay: 5, birthdayMonth: 6, referralCode: "KLB-GUES" }));
    // Новый гость вводит код друга один раз и до первого визита; сам себя не приглашает.
    const n = doc(ctxFor("guestNew"), `${T}/clients/guestNew`);
    await assertFails(updateDoc(n, { referredBy: "guestNew" }));
    await assertSucceeds(setDoc(n, { referredBy: "friend1", referralCodeUsed: "KLB-FRIE" }, { merge: true }));
    await assertFails(updateDoc(n, { referredBy: "friend2" }));
    await assertFails(updateDoc(doc(ctxFor("guestOld"), `${T}/clients/guestOld`), { referredBy: "friend1" }));
    await assertFails(setDoc(doc(ctxFor("guestZ"), `${T}/clients/guestZ`), { name: "", referralRewarded: true }));
    await assertFails(setDoc(doc(ctxFor("guestZ"), `${T}/clients/guestZ`), { name: "", referredBy: "friend1" }));
    await assertSucceeds(setDoc(doc(ctxFor("guestZ"), `${T}/clients/guestZ`), { name: "", bonusBalance: 0, visits: 0, totalSpent: 0 }));
  });

  it("бронь: дата, длительность, число гостей и тексты — в разумных рамках", async () => {
    await seedTwoTenants();
    const g = ctxFor("guestA");
    const r = (over = {}) => ({
      clientUid: "guestA", status: "new", tableId: "table1", tableName: "Стол A1", sessionId: "", preOrder: [], phone: "79991234567",
      startTime: at(5), durationMinutes: 120, guestsCount: 4, comment: "У окна", ...over,
    });
    let n = 0;
    const put = (over) => setDoc(doc(g, `${T}/reservations/b${++n}`), r(over));
    await assertSucceeds(put());
    await assertSucceeds(put({ startTime: at(24 * 90), durationMinutes: 720, guestsCount: 60 }));
    for (const bad of [
      { startTime: at(-48) }, { startTime: at(24 * 800) }, { startTime: "завтра" },
      { durationMinutes: 9e15 }, { durationMinutes: 0 }, { durationMinutes: "час" },
      { guestsCount: -1 }, { guestsCount: 100000 }, { comment: "я".repeat(2001) }, { tableName: { a: 1 } },
      { handledBy: "staff:1" }, { confirmedAt: at(0) },
    ]) await assertFails(put(bad));
  });

  it("занятое время стола — только к своей брони и не дольше суток", async () => {
    await seedTwoTenants();
    await testEnv.withSecurityRulesDisabled(async (ctx) => {
      await setDoc(doc(ctx.firestore(), `${T}/reservations/mine`), { clientUid: "guestA", status: "new", tableId: "table1" });
      await setDoc(doc(ctx.firestore(), `${T}/reservations/alien`), { clientUid: "other", status: "new", tableId: "table1" });
    });
    const g = ctxFor("guestA");
    const slot = (over = {}) => ({ clientUid: "guestA", tableId: "table1", startTime: at(5), endTime: at(7), active: true, ...over });
    await assertFails(setDoc(doc(g, `${T}/reservationSlots/nothing`), slot()));
    await assertFails(setDoc(doc(g, `${T}/reservationSlots/alien`), slot()));
    await assertFails(setDoc(doc(g, `${T}/reservationSlots/mine`), slot({ endTime: at(400) })));
    await assertFails(setDoc(doc(g, `${T}/reservationSlots/mine`), slot({ endTime: at(1) })));
    await assertSucceeds(setDoc(doc(g, `${T}/reservationSlots/mine`), slot()));
    await assertSucceeds(setDoc(doc(g, `${T}/reservationSlots/mine`), { active: false }, { merge: true }));
    await assertFails(updateDoc(doc(g, `${T}/reservationSlots/mine`), { endTime: at(400) }));
    await assertSucceeds(setDoc(doc(ctxFor("ownerA"), `${T}/reservationSlots/pos1`), slot({ clientUid: "" })));
  });
});

describe("Секрет стола в QR: чужой чек удалённо не занять", () => {
  beforeEach(async () => {
    await seedTwoTenants();
    await testEnv.withSecurityRulesDisabled(async (ctx) => {
      const db = ctx.firestore();
      await setDoc(doc(db, "tenants/tenantA/tables/table2"), { name: "Стол A2" });
      await setDoc(doc(db, "tenants/tenantA/tableKeys/table1"), { key: "SeCrEtKeY123456789" });
      await setDoc(doc(db, "tenants/tenantA/sessions/sessClosed"), { status: "closed", tableId: "table1" });
      await setDoc(doc(db, "tenants/tenantA/sessions/sess2"), { status: "active", tableId: "table2" });
      await setDoc(doc(db, "tenants/tenantA/clients/guestC"), { name: "Гость C", activeSessionId: "", phone: "79990000003" });
      await setDoc(doc(db, "tenants/tenantA/clients/guestA"), { name: "Гость A", activeSessionId: "", phone: "79990000001" });
      await setDoc(doc(db, "tenants/tenantA/clients/guestN"), { name: "Без номера", activeSessionId: "" });
    });
  });

  const claim = (uid, over = {}) => ({ uid, tableId: "table1", key: "SeCrEtKeY123456789", ...over });

  it("без номера в профиле за стол не сесть, даже с верным кодом со стола", async () => {
    await assertFails(setDoc(doc(ctxFor("guestN"), "tenants/tenantA/sessionClaims/sess1"), claim("guestN")));
    await assertSucceeds(setDoc(doc(ctxFor("guestA"), "tenants/tenantA/sessionClaims/sess1"), claim("guestA")));
  });

  it("режим РФ: номера в профиле нет, но сервер отметил «номер записан» — за стол можно", async () => {
    await testEnv.withSecurityRulesDisabled(async (ctx) => {
      const db = ctx.firestore();
      await setDoc(doc(db, "tenants/tenantA/clients/guestR"), { name: "", activeSessionId: "", phoneOnFile: true });
      await setDoc(doc(db, "tenants/tenantA/clients/guestF"), { name: "", activeSessionId: "", phoneOnFile: false });
    });
    await assertSucceeds(setDoc(doc(ctxFor("guestR"), "tenants/tenantA/sessionClaims/sess1"), claim("guestR")));
    await assertFails(setDoc(doc(ctxFor("guestF"), "tenants/tenantA/sessionClaims/sess1"), claim("guestF")));
  });

  it("отметку «номер записан в РФ» гость сам себе не ставит", async () => {
    await assertFails(updateDoc(doc(ctxFor("guestN"), "tenants/tenantA/clients/guestN"), { phoneOnFile: true }));
    await assertFails(setDoc(doc(ctxFor("guestNew"), "tenants/tenantA/clients/guestNew"), { name: "", phoneOnFile: true }));
    await assertSucceeds(setDoc(doc(ctxFor("guestNew"), "tenants/tenantA/clients/guestNew"), { name: "" }));
  });

  it("с секретом со стола гость занимает открытый чек этого стола", async () => {
    const g = ctxFor("guestA");
    await assertSucceeds(setDoc(doc(g, "tenants/tenantA/sessionClaims/sess1"), claim("guestA")));
    await assertSucceeds(updateDoc(doc(g, "tenants/tenantA/clients/guestA"), { activeSessionId: "sess1" }));
  });

  it("без секрета, с чужим секретом или чеком другого стола — нельзя", async () => {
    const g = ctxFor("guestA");
    await assertFails(setDoc(doc(g, "tenants/tenantA/sessionClaims/sess1"), { uid: "guestA" }));
    await assertFails(setDoc(doc(g, "tenants/tenantA/sessionClaims/sess1"), claim("guestA", { key: "guess" })));
    await assertFails(setDoc(doc(g, "tenants/tenantA/sessionClaims/sess1"), claim("guestA", { tableId: "table2" })));
    await assertFails(setDoc(doc(g, "tenants/tenantA/sessionClaims/sessClosed"), claim("guestA")));
    await assertFails(setDoc(doc(ctxFor("guestA"), "tenants/tenantA/tableKeys/table1"), { key: "mine" }));
    await assertFails(getDoc(doc(ctxFor("guestA"), "tenants/tenantA/tableKeys/table1")));
  });

  it("стол без выпущенного секрета работает по-старому, пока касса его не выпустит", async () => {
    const g = ctxFor("guestA");
    await assertSucceeds(setDoc(doc(g, "tenants/tenantA/sessionClaims/sess2"), { uid: "guestA", tableId: "table2" }));
  });

  it("заказ, вызов и чаевые — только на свой занятый чек", async () => {
    await testEnv.withSecurityRulesDisabled(async (ctx) => {
      await setDoc(doc(ctx.firestore(), "tenants/tenantA/sessionClaims/sess1"), { uid: "guestA" });
    });
    const intruder = ctxFor("guestC");
    const item = { menuItemId: "m1", name: "Чай", price: 100, qty: 1 };
    await assertFails(setDoc(doc(intruder, "tenants/tenantA/guestOrders/x1"),
      { clientUid: "guestC", status: "new", sessionId: "sess1", items: [item] }));
    await assertFails(setDoc(doc(intruder, "tenants/tenantA/waiterCalls/x2"),
      { clientUid: "guestC", sessionId: "sess1", tableId: "table1", type: "waiter" }));
    await assertFails(setDoc(doc(intruder, "tenants/tenantA/tips/x3"),
      { clientUid: "guestC", sessionId: "sess1", amount: 100000, status: "pending" }));
    const owner = ctxFor("guestA");
    await assertSucceeds(setDoc(doc(owner, "tenants/tenantA/waiterCalls/ok"),
      { clientUid: "guestA", sessionId: "sess1", tableId: "table1", type: "waiter" }));
  });

  it("касса видит и выпускает секреты столов", async () => {
    await testEnv.withSecurityRulesDisabled(async (ctx) => {
      await setDoc(doc(ctx.firestore(), "tenantMembers/tenantA_empA"), {
        tenantId: "tenantA", userId: "empA", role: "employee", status: "active",
      });
    });
    const emp = ctxFor("empA");
    await assertSucceeds(getDoc(doc(emp, "tenants/tenantA/tableKeys/table1")));
    await assertSucceeds(setDoc(doc(emp, "tenants/tenantA/tableKeys/table2"), { key: "NewKey" }));
  });
});

describe("Касса на айфоне: чеки через кассу заведения (fiscalJobs)", () => {
  beforeEach(async () => {
    await seedTwoTenants();
    await testEnv.withSecurityRulesDisabled(async (ctx) => {
      for (const [uid, t] of [["empA", "tenantA"], ["empB", "tenantB"]]) await setDoc(doc(ctx.firestore(), `tenantMembers/${t}_${uid}`), { tenantId: t, userId: uid, role: "employee", status: "active" });
    });
  });
  it("айфон кладёт чек, пробитым его отмечает только касса заведения", async () => {
    await testEnv.withSecurityRulesDisabled(async (ctx) => {
      await setDoc(doc(ctx.firestore(), "tenants/tenantA/devices/webUid"), { platform: "web", status: "active", userId: "webUid" });
      await setDoc(doc(ctx.firestore(), "tenantMembers/tenantA_webUid"), { tenantId: "tenantA", userId: "webUid", role: "employee", status: "active" });
    });
    const web = testEnv.authenticatedContext("webUid").firestore();
    const till = testEnv.authenticatedContext("empA").firestore();
    const ref = (db) => doc(db, "tenants/tenantA/fiscalJobs/r1");
    await assertFails(setDoc(doc(web, "tenants/tenantA/fiscalJobs/r0"), { status: "done" }));
    await assertSucceeds(setDoc(ref(web), { status: "new", receipt: { a: 1 }, createdAt: 1 }));
    await assertFails(updateDoc(ref(web), { status: "done" }));
    await assertSucceeds(updateDoc(ref(web), { late: true }));
    await assertSucceeds(updateDoc(ref(till), { status: "sending", claimBy: "x" }));
    await assertFails(setDoc(ref(web), { status: "new", receipt: { a: 1 }, createdAt: 2 }));
    await assertSucceeds(updateDoc(ref(till), { status: "error", error: "нет бумаги" }));
    await assertSucceeds(setDoc(ref(web), { status: "new", receipt: { a: 1 }, createdAt: 3 }));
    await assertSucceeds(updateDoc(ref(till), { status: "done" }));
    await assertFails(setDoc(ref(web), { status: "new", receipt: { a: 1 }, createdAt: 4 }));
    await assertFails(getDoc(ref(testEnv.authenticatedContext("empB").firestore())));
    await assertFails(getDoc(ref(testEnv.unauthenticatedContext().firestore())));
  });
  it("просьбу к оборудованию (deviceJobs) айфон кладёт, а отвечает на неё только касса заведения", async () => {
    await testEnv.withSecurityRulesDisabled(async (ctx) => {
      await setDoc(doc(ctx.firestore(), "tenants/tenantA/devices/webUid"), { platform: "web", status: "active", userId: "webUid" });
      await setDoc(doc(ctx.firestore(), "tenantMembers/tenantA_webUid"), { tenantId: "tenantA", userId: "webUid", role: "employee", status: "active" });
    });
    const web = testEnv.authenticatedContext("webUid").firestore();
    const till = testEnv.authenticatedContext("empA").firestore();
    const ref = (db, id = "p1") => doc(db, `tenants/tenantA/deviceJobs/${id}`);
    const job = { status: "new", kind: "pay", kop: 50000, createdAt: 1 };
    await assertFails(setDoc(ref(web), { ...job, status: "done", result: { ok: true } }));
    await assertFails(setDoc(ref(web), { ...job, result: { ok: true } }));
    await assertFails(setDoc(ref(web), { ...job, body: "x".repeat(900001) }));
    await assertSucceeds(setDoc(ref(web), job));
    await assertFails(updateDoc(ref(web), { status: "done", result: { ok: true } }));
    await assertFails(updateDoc(ref(web), { kop: 1 }));
    await assertSucceeds(updateDoc(ref(till), { status: "sending", claimBy: "x", claimAt: 2 }));
    await assertSucceeds(updateDoc(ref(till), { status: "done", result: { ok: true } }));
    await assertSucceeds(getDoc(ref(web)));
    const other = testEnv.authenticatedContext("empB").firestore();
    await assertFails(getDoc(ref(other)));
    await assertFails(setDoc(ref(other, "p2"), job));
    await assertFails(getDoc(ref(testEnv.unauthenticatedContext().firestore())));
    await assertSucceeds(deleteDoc(ref(web)));
  });
  it("сотрудников, PIN, права и ставки с айфона не меняют; секреты закрыты", async () => {
    await testEnv.withSecurityRulesDisabled(async (ctx) => {
      await setDoc(doc(ctx.firestore(), "tenants/tenantA/devices/webUid"), { platform: "web", status: "active", userId: "webUid" });
      await setDoc(doc(ctx.firestore(), "tenantMembers/tenantA_webUid"), { tenantId: "tenantA", userId: "webUid", role: "employee", status: "active" });
      await setDoc(doc(ctx.firestore(), "tenants/tenantA/employees/zed"), { name: "З", role: "employee", position: "waiter" });
      await setDoc(doc(ctx.firestore(), "pinTries/tenantA_webUid"), { fails: 5 });
    });
    const web = testEnv.authenticatedContext("webUid").firestore();
    const zed = doc(web, "tenants/tenantA/employees/zed");
    for (const x of [{ role: "admin" }, { position: "admin" }, { pinHash2: "x" }, { perms: {} }, { hourlyRate: 9 }]) await assertFails(updateDoc(zed, x));
    await assertFails(deleteDoc(zed));
    await assertFails(setDoc(doc(web, "tenants/tenantA/employees/neo"), { name: "Н", role: "admin" }));
    await assertFails(getDoc(doc(web, "pinTries/tenantA_webUid")));
    await assertFails(setDoc(doc(web, "pinTries/tenantA_webUid"), { fails: 0 }));
  });
});

describe("Облачная печать (printJobs)", () => {
  beforeEach(async () => {
    await seedTwoTenants();
    await testEnv.withSecurityRulesDisabled(async (ctx) => {
      await setDoc(doc(ctx.firestore(), "tenantMembers/tenantA_empA"), {
        tenantId: "tenantA", userId: "empA", role: "employee", status: "active",
      });
    });
  });

  it("сотрудник кладёт задание, касса забирает и удаляет; чужие и гости — нет", async () => {
    const emp = ctxFor("empA");
    const job = { status: "new", data: "G0AbdBE=", createdAt: 1 };
    await assertSucceeds(setDoc(doc(emp, "tenants/tenantA/printJobs/j1"), job));
    await assertSucceeds(updateDoc(doc(emp, "tenants/tenantA/printJobs/j1"), { status: "printing" }));
    await assertSucceeds(deleteDoc(doc(emp, "tenants/tenantA/printJobs/j1")));
    await assertFails(setDoc(doc(emp, "tenants/tenantA/printJobs/big"), { ...job, data: "A".repeat(400001) }));
    await assertFails(setDoc(doc(ctxFor("guestA"), "tenants/tenantA/printJobs/g1"), job));
    await assertFails(getDoc(doc(ctxFor("guestA"), "tenants/tenantA/printJobs/_hub")));
    await assertFails(setDoc(doc(ctxFor("ownerB"), "tenants/tenantA/printJobs/x1"), job));
  });
});

describe("Камера через кассу заведения (camLinks)", () => {
  beforeEach(async () => {
    await seedTwoTenants();
    await testEnv.withSecurityRulesDisabled(async (ctx) => {
      await setDoc(doc(ctx.firestore(), "tenantMembers/tenantA_empA"), {
        tenantId: "tenantA", userId: "empA", role: "employee", status: "active",
      });
    });
  });

  it("кассы заведения знакомятся; гость и чужое заведение — нет", async () => {
    const emp = ctxFor("empA");
    const link = { status: "offer", host: "192.168.0.154", port: 554, offer: "v=0", createdAt: 1 };
    await assertSucceeds(setDoc(doc(emp, "tenants/tenantA/camLinks/l1"), link));
    await assertSucceeds(updateDoc(doc(emp, "tenants/tenantA/camLinks/l1"), { status: "answered", answer: "v=0" }));
    await assertSucceeds(deleteDoc(doc(emp, "tenants/tenantA/camLinks/l1")));
    await assertFails(setDoc(doc(emp, "tenants/tenantA/camLinks/big"), { ...link, offer: "A".repeat(20001) }));
    await assertFails(setDoc(doc(ctxFor("guestA"), "tenants/tenantA/camLinks/g1"), link));
    await assertFails(setDoc(doc(ctxFor("ownerB"), "tenants/tenantA/camLinks/x1"), link));
  });
});

describe("Камеры для журнала кассы (meta/cameras)", () => {
  beforeEach(async () => {
    await seedTwoTenants();
    await testEnv.withSecurityRulesDisabled(async (ctx) => {
      await setDoc(doc(ctx.firestore(), "tenantMembers/tenantA_empA"), {
        tenantId: "tenantA", userId: "empA", role: "employee", status: "active",
      });
      await setDoc(doc(ctx.firestore(), "tenants/tenantA/meta/cameras"), { cameras: [{ name: "Касса", pattern: "rtsp://x/{start}" }] });
    });
  });

  it("сотрудники читают, менять не может никто, кроме сервера; гость и чужие не видят", async () => {
    await assertSucceeds(getDoc(doc(ctxFor("empA"), "tenants/tenantA/meta/cameras")));
    await assertFails(setDoc(doc(ctxFor("empA"), "tenants/tenantA/meta/cameras"), { cameras: [] }));
    await assertFails(setDoc(doc(ctxFor("ownerA"), "tenants/tenantA/meta/cameras"), { cameras: [{ name: "x", pattern: "http://evil/" }] }));
    await assertFails(getDoc(doc(ctxFor("guestA"), "tenants/tenantA/meta/cameras")));
    await assertFails(getDoc(doc(ctxFor("ownerB"), "tenants/tenantA/meta/cameras")));
  });

  // Бухгалтерия (ledger.js) и коннекторы (connectors.js): ручные проводки,
  // настройки учёта, коннекторы с шифрами ключей, проходы СКУД и номера отеля —
  // пишет и читает только сервер, клиенты — через API с проверкой роли.
  it("бухгалтерия и коннекторы закрыты для всех клиентов", async () => {
    await testEnv.withSecurityRulesDisabled(async (ctx) => {
      await setDoc(doc(ctx.firestore(), "tenants/tenantA/ledgerEntries/e1"), { debit: "60", credit: "51", amount: 100 });
      await setDoc(doc(ctx.firestore(), "tenants/tenantA/ledgerSettings/main"), { startMonth: "2026-11" });
      await setDoc(doc(ctx.firestore(), "connectors/c1"), { tenantId: "tenantA", credEnc: "v1:xxx" });
      await setDoc(doc(ctx.firestore(), "tenants/tenantA/accessEvents/a1"), { dir: "in" });
      await setDoc(doc(ctx.firestore(), "tenants/tenantA/pmsRooms/214"), { occupied: true });
      await setDoc(doc(ctx.firestore(), "tenants/tenantA/taxSettings/main"), { regime: "usn6" });
      await setDoc(doc(ctx.firestore(), "taxState/tenantA"), { sent: {} });
      await setDoc(doc(ctx.firestore(), "tenants/tenantA/bankOps/x1"), { amount: 1 });
    });
    for (const who of ["ownerA", "empA", "guestA", "ownerB"]) {
      await assertFails(getDoc(doc(ctxFor(who), "tenants/tenantA/ledgerEntries/e1")));
      await assertFails(setDoc(doc(ctxFor(who), "tenants/tenantA/ledgerEntries/e2"), { debit: "50", credit: "90.01", amount: 1 }));
      await assertFails(setDoc(doc(ctxFor(who), "tenants/tenantA/ledgerSettings/main"), { closedUntil: "" }));
      await assertFails(getDoc(doc(ctxFor(who), "tenants/tenantA/taxSettings/main")));
      await assertFails(setDoc(doc(ctxFor(who), "tenants/tenantA/taxSettings/main"), { regime: "usn15" }));
      await assertFails(getDoc(doc(ctxFor(who), "taxState/tenantA")));
      await assertFails(getDoc(doc(ctxFor(who), "tenants/tenantA/bankOps/x1")));
      await assertFails(setDoc(doc(ctxFor(who), "tenants/tenantA/bankOps/x2"), { amount: 1 }));
      await assertFails(getDoc(doc(ctxFor(who), "connectors/c1")));
      await assertFails(setDoc(doc(ctxFor(who), "connectors/c2"), { tenantId: "tenantA" }));
      await assertFails(getDoc(doc(ctxFor(who), "connectorState/tenantA")));
      await assertFails(getDoc(doc(ctxFor(who), "tenants/tenantA/accessEvents/a1")));
      await assertFails(setDoc(doc(ctxFor(who), "tenants/tenantA/accessEvents/a2"), { dir: "in" }));
      await assertFails(getDoc(doc(ctxFor(who), "tenants/tenantA/pmsRooms/214")));
    }
  });

  it("«Нам доверяют»: согласие пишет только сервер, выключить с клиента нельзя", async () => {
    await testEnv.withSecurityRulesDisabled(async (ctx) => {
      await setDoc(doc(ctx.firestore(), "showcase/t_tenantA"), { billingId: "tenantA", on: true, acceptedIp: "203.0.113.7" });
    });
    for (const who of ["ownerA", "empA", "guestA", "ownerB"]) {
      await assertFails(getDoc(doc(ctxFor(who), "showcase/t_tenantA")));
      await assertFails(setDoc(doc(ctxFor(who), "showcase/t_tenantA"), { on: false }, { merge: true }));
      await assertFails(deleteDoc(doc(ctxFor(who), "showcase/t_tenantA")));
      await assertFails(setDoc(doc(ctxFor(who), "showcase/t_tenantB"), { billingId: "tenantB", on: true }));
    }
  });

  // Vision AI (vision.js): события антифрода, настройки камер с шифрами ключей,
  // ключи входа событий камер — только сервер; даже владелец читает их через API.
  it("события и ключи видеоконтроля закрыты для всех клиентов", async () => {
    await testEnv.withSecurityRulesDisabled(async (ctx) => {
      await setDoc(doc(ctx.firestore(), "tenants/tenantA/fraudEvents/e1"), { event_code: "PHANTOM_SALE", risk_score: 95 });
      await setDoc(doc(ctx.firestore(), "tenants/tenantA/antifraudSettings/main"), { vision: { apiKeyEnc: "v1:xxx" } });
      await setDoc(doc(ctx.firestore(), "visionKeys/k1"), { tenantId: "tenantA" });
    });
    for (const who of ["ownerA", "empA", "guestA", "ownerB"]) {
      await assertFails(getDoc(doc(ctxFor(who), "tenants/tenantA/fraudEvents/e1")));
      await assertFails(setDoc(doc(ctxFor(who), "tenants/tenantA/fraudEvents/e2"), { event_code: "PHANTOM_SALE" }));
      await assertFails(getDoc(doc(ctxFor(who), "tenants/tenantA/antifraudSettings/main")));
      await assertFails(getDoc(doc(ctxFor(who), "visionKeys/k1")));
      await assertFails(setDoc(doc(ctxFor(who), "visionTenants/tenantA"), { enabled: true }));
    }
  });
});

describe("Входящие звонки (incomingCalls)", () => {
  beforeEach(async () => {
    await seedTwoTenants();
    await testEnv.withSecurityRulesDisabled(async (ctx) => {
      await setDoc(doc(ctx.firestore(), "tenantMembers/tenantA_empA"), {
        tenantId: "tenantA", userId: "empA", role: "employee", status: "active",
      });
      await setDoc(doc(ctx.firestore(), "tenants/tenantA/incomingCalls/c1"), { status: "ringing", tail: "4567", at: 1 });
    });
  });

  it("касса видит звонок и отмечает «взяли»; создать звонок, сменить номер и чужим — нельзя", async () => {
    const emp = ctxFor("empA");
    await assertSucceeds(getDoc(doc(emp, "tenants/tenantA/incomingCalls/c1")));
    await assertSucceeds(updateDoc(doc(emp, "tenants/tenantA/incomingCalls/c1"), { status: "taken", sessionId: "s1", handledAt: 2 }));
    await assertFails(updateDoc(doc(emp, "tenants/tenantA/incomingCalls/c1"), { tail: "0000" }));
    await assertFails(updateDoc(doc(emp, "tenants/tenantA/incomingCalls/c1"), { status: "hacked" }));
    await assertFails(setDoc(doc(emp, "tenants/tenantA/incomingCalls/c2"), { status: "ringing", tail: "1" }));
    await assertFails(deleteDoc(doc(emp, "tenants/tenantA/incomingCalls/c1")));
    await assertFails(getDoc(doc(ctxFor("guestA"), "tenants/tenantA/incomingCalls/c1")));
    await assertFails(getDoc(doc(ctxFor("ownerB"), "tenants/tenantA/incomingCalls/c1")));
  });
});

describe("Чек на почту (receiptMails)", () => {
  it("касса просит отправить; итог, адрес почты и чужое заведение — нельзя", async () => {
    await seedTwoTenants();
    await testEnv.withSecurityRulesDisabled(async (ctx) => {
      await setDoc(doc(ctx.firestore(), "tenantMembers/tenantA_empA"), { tenantId: "tenantA", userId: "empA", role: "employee", status: "active" });
    });
    const at = (who, id = "s1") => doc(ctxFor(who), `tenants/tenantA/receiptMails/${id}`);
    await assertSucceeds(setDoc(at("empA"), { status: "new", at: 1 }));
    await assertSucceeds(setDoc(at("empA"), { status: "new", at: 2 }));
    await assertSucceeds(getDoc(at("empA")));
    await assertFails(setDoc(at("empA"), { status: "sent", at: 1 }));
    await assertFails(setDoc(at("empA", "s2"), { status: "new", at: 1, email: "a@b.ru" }));
    await assertFails(setDoc(at("guestA", "s3"), { status: "new", at: 1 }));
    await assertFails(getDoc(at("guestA")));
    await assertFails(setDoc(at("ownerB", "s4"), { status: "new", at: 1 }));
  });
});

describe("Стены на схеме зала", () => {
  const wall = (over = {}) => ({ zone: "Основной зал", points: [26, 26, 520, 26, 520, 390], closed: false, ...over });

  beforeEach(async () => {
    await seedTwoTenants();
    await testEnv.withSecurityRulesDisabled(async (ctx) => {
      const db = ctx.firestore();
      await setDoc(doc(db, "tenants/tenantA/hallWalls/w1"), wall());
    });
  });

  it("персонал рисует, переносит в другую зону и удаляет стены", async () => {
    const owner = ctxFor("ownerA");
    await assertSucceeds(setDoc(doc(owner, "tenants/tenantA/hallWalls/w2"), wall({ closed: true })));
    await assertSucceeds(updateDoc(doc(owner, "tenants/tenantA/hallWalls/w1"), { zone: "Терраса" }));
    await assertSucceeds(deleteDoc(doc(owner, "tenants/tenantA/hallWalls/w2")));
  });

  it("гость своего заведения видит стены, но не меняет; чужой — не видит", async () => {
    await assertSucceeds(getDoc(doc(ctxFor("guestA"), "tenants/tenantA/hallWalls/w1")));
    await assertFails(setDoc(doc(ctxFor("guestA"), "tenants/tenantA/hallWalls/w3"), wall()));
    await assertFails(deleteDoc(doc(ctxFor("guestA"), "tenants/tenantA/hallWalls/w1")));
    await assertFails(getDoc(doc(ctxFor("guestB"), "tenants/tenantA/hallWalls/w1")));
    await assertFails(getDoc(doc(ctxFor("ownerB"), "tenants/tenantA/hallWalls/w1")));
  });

  it("стена без точек, с лишними полями или на тысячи углов не сохраняется", async () => {
    const owner = ctxFor("ownerA");
    await assertFails(setDoc(doc(owner, "tenants/tenantA/hallWalls/b1"), wall({ points: [1, 2] })));
    await assertFails(setDoc(doc(owner, "tenants/tenantA/hallWalls/b2"), wall({ points: "26,26" })));
    await assertFails(setDoc(doc(owner, "tenants/tenantA/hallWalls/b3"), wall({ points: new Array(402).fill(26) })));
    await assertFails(setDoc(doc(owner, "tenants/tenantA/hallWalls/b4"), wall({ color: "red" })));
    await assertFails(setDoc(doc(owner, "tenants/tenantA/hallWalls/b5"), wall({ closed: "yes" })));
  });
});

describe("Подписи на схеме зала", () => {
  const label = (over = {}) => ({ zone: "Основной зал", text: "Вход", x: 585, y: 684, ...over });

  beforeEach(async () => {
    await seedTwoTenants();
    await testEnv.withSecurityRulesDisabled(async (ctx) => {
      await setDoc(doc(ctx.firestore(), "tenants/tenantA/hallLabels/l1"), label());
    });
  });

  it("персонал подписывает, двигает и удаляет; гость своего заведения видит", async () => {
    const owner = ctxFor("ownerA");
    await assertSucceeds(setDoc(doc(owner, "tenants/tenantA/hallLabels/l2"), label({ text: "Кухня" })));
    await assertSucceeds(updateDoc(doc(owner, "tenants/tenantA/hallLabels/l1"), { x: 600, y: 700 }));
    await assertSucceeds(deleteDoc(doc(owner, "tenants/tenantA/hallLabels/l2")));
    await assertSucceeds(getDoc(doc(ctxFor("guestA"), "tenants/tenantA/hallLabels/l1")));
    await assertFails(getDoc(doc(ctxFor("guestB"), "tenants/tenantA/hallLabels/l1")));
    await assertFails(setDoc(doc(ctxFor("guestA"), "tenants/tenantA/hallLabels/l3"), label()));
  });

  it("пустая, слишком длинная подпись или лишние поля не сохраняются", async () => {
    const owner = ctxFor("ownerA");
    await assertFails(setDoc(doc(owner, "tenants/tenantA/hallLabels/b1"), label({ text: "" })));
    await assertFails(setDoc(doc(owner, "tenants/tenantA/hallLabels/b2"), label({ text: "x".repeat(61) })));
    await assertFails(setDoc(doc(owner, "tenants/tenantA/hallLabels/b3"), label({ x: "585" })));
    await assertFails(setDoc(doc(owner, "tenants/tenantA/hallLabels/b4"), label({ color: "red" })));
    // Двери и лестницы: вид, поворот, размер — и ничего лишнего.
    const fix = { kind: "stairs", shape: "path", angle: 90, mirror: true, w: 78, len: 208, points: [0, 78, 0, -78] };
    await assertSucceeds(setDoc(doc(owner, "tenants/tenantA/hallLabels/f1"), label({ text: "Лестница", ...fix })));
    await assertFails(setDoc(doc(ctxFor("guestA"), "tenants/tenantA/hallLabels/f2"), label(fix)));
    for (const bad of [{ kind: "bomb" }, { len: 5000 }, { w: "78" }, { shape: "x".repeat(30) }, { mirror: 1 }, { angle: "90" }, { points: "x" }, { points: Array(90).fill(1) }]) {
      await assertFails(setDoc(doc(owner, "tenants/tenantA/hallLabels/f3"), label({ ...fix, ...bad })));
    }
  });
});

describe("Заказы поставщикам (purchaseOrders)", () => {
  beforeEach(async () => {
    await seedTwoTenants();
  });

  it("персонал пишет и закрывает; гость и чужое заведение не видят", async () => {
    const ref = doc(ctxFor("ownerA"), "tenants/tenantA/purchaseOrders/o1");
    await assertSucceeds(setDoc(ref, { supplier: "Молочная база", status: "sent", lines: [] }));
    await assertSucceeds(updateDoc(ref, { status: "received" }));
    await assertFails(getDoc(doc(ctxFor("guestA"), "tenants/tenantA/purchaseOrders/o1")));
    await assertFails(getDoc(doc(ctxFor("ownerB"), "tenants/tenantA/purchaseOrders/o1")));
    await assertFails(setDoc(doc(ctxFor("ownerB"), "tenants/tenantA/purchaseOrders/o2"), { status: "sent" }));
  });
});

describe("Расчёты с поставщиками (supplierOps)", () => {
  beforeEach(async () => {
    await seedTwoTenants();
  });

  it("персонал записывает и отменяет; удалить нельзя; гость и чужое заведение не видят", async () => {
    const ref = doc(ctxFor("ownerA"), "tenants/tenantA/supplierOps/a1");
    await assertSucceeds(setDoc(ref, { type: "advance", supplier: "Луг", amount: 1000, used: 0 }));
    await assertSucceeds(updateDoc(ref, { cancelled: true }));
    await assertFails(deleteDoc(ref));
    await assertFails(getDoc(doc(ctxFor("guestA"), "tenants/tenantA/supplierOps/a1")));
    await assertFails(getDoc(doc(ctxFor("ownerB"), "tenants/tenantA/supplierOps/a1")));
    await assertFails(setDoc(doc(ctxFor("ownerB"), "tenants/tenantA/supplierOps/a2"), { type: "advance" }));
  });
});

describe("Журналы смены (journalDays)", () => {
  beforeEach(async () => {
    await seedTwoTenants();
  });

  it("персонал отмечает; удалить день нельзя; гость и чужое заведение не видят", async () => {
    const ref = doc(ctxFor("ownerA"), "tenants/tenantA/journalDays/2026-12-24");
    await assertSucceeds(setDoc(ref, { day: "2026-12-24", health: { e1: { ok: true, at: 1 } } }));
    await assertSucceeds(setDoc(ref, { day: "2026-12-24", temps: { cold1: { t: 4, at: 2 } } }, { merge: true }));
    await assertFails(setDoc(ref, { day: "2026-12-24", diagnosis: "x" }, { merge: true }));
    await assertFails(setDoc(doc(ctxFor("ownerA"), "tenants/tenantA/journalDays/today"), { day: "today" }));
    await assertFails(deleteDoc(ref));
    await assertFails(getDoc(doc(ctxFor("guestA"), "tenants/tenantA/journalDays/2026-12-24")));
    await assertFails(getDoc(doc(ctxFor("ownerB"), "tenants/tenantA/journalDays/2026-12-24")));
    await assertFails(setDoc(doc(ctxFor("ownerB"), "tenants/tenantA/journalDays/2026-12-25"), { day: "2026-12-25" }));
  });
});

describe("Остатки ЕГАИС (egaisStock)", () => {
  beforeEach(async () => {
    await seedTwoTenants();
  });

  it("персонал читает и пишет; удалить нельзя; гость и чужое заведение не видят", async () => {
    const path = "tenants/tenantA/egaisStock/shop";
    const ref = doc(ctxFor("ownerA"), path);
    await assertSucceeds(setDoc(ref, { rows: [{ qty: 2 }], date: "2027-01-01" }));
    await assertSucceeds(updateDoc(ref, { date: "2027-01-02" }));
    await assertFails(deleteDoc(ref));
    for (const uid of ["guestA", "ownerB"]) {
      await assertFails(getDoc(doc(ctxFor(uid), path)));
      await assertFails(setDoc(doc(ctxFor(uid), path), { rows: [] }));
    }
  });
});

describe("Бутылки ЕГАИС (egaisBottles)", () => {
  beforeEach(async () => {
    await seedTwoTenants();
  });

  it("персонал записывает и списывает; удалить нельзя; гость и чужое заведение не видят", async () => {
    const owner = ctxFor("ownerA");
    const ref = doc(owner, "tenants/tenantA/egaisBottles/b1");
    await assertSucceeds(setDoc(ref, { amc: "X".repeat(68), alcCode: "0123", regId: "TTN-1" }));
    await assertSucceeds(updateDoc(ref, { status: "writtenOff" }));
    await assertFails(deleteDoc(ref));
    await assertFails(getDoc(doc(ctxFor("guestA"), "tenants/tenantA/egaisBottles/b1")));
    await assertFails(getDoc(doc(ctxFor("ownerB"), "tenants/tenantA/egaisBottles/b1")));
    await assertFails(setDoc(doc(ctxFor("ownerB"), "tenants/tenantA/egaisBottles/b2"), { amc: "Y" }));
  });
});
