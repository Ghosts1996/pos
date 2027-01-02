# Как переучить поиск ответа бота поддержки

Бот сам, без ИИ, понимает, о каком ответе базы знаний спрашивают. Для этого есть
правила по словам (`support-intents.js`) и маленькая модель `support-sense.bin`
(основа — cointegrated/rubert-tiny2, лицензия MIT).

Новый ответ в `support-templates*.js` работает сразу: его находят правила. Чтобы
его узнавала и модель, переучите её (все команды — из папки `saas-gateway`):

1. Допишите правило в `support-intents.js`, живые фразы — в `support-phrases.txt`,
   проверочные вопросы — в `test-fixtures/support-questions*.txt`.
2. Скачайте основу в отдельную папку: `config.json`, `tokenizer.json`,
   `model.safetensors` с huggingface.co/cointegrated/rubert-tiny2.
3. Данные: `node tools/support-train/data.js data.json support-questions.txt,support-questions-2.txt`
4. Обучение (нужны torch и transformers, хватает процессора, около 10 минут):
   `python tools/support-train/train.py папка-основы data.json папка-результата 8`
5. Файл для сервера: `python tools/support-train/export.py папка-результата support-sense.bin`
6. Проверка: `node test.support-knowledge.js` — точность не должна упасть;
   `N=100000 node test.support-knowledge.js` — сто тысяч случайных вариантов.

Папка-результат сама годится как основа для следующего раза: обучение продолжится
с того, что модель уже знает (4–5 эпох вместо 8).
