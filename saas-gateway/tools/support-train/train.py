"""Дообучение поиска ответа.
python train.py папка-основы данные.json папка-результата эпох [файл проверки]"""
import collections, glob, json, os, random, re, sys, time
import torch
from tokenizers import Tokenizer
from transformers import AutoModel, AutoTokenizer, PreTrainedTokenizerFast

base, data, out, epochs = sys.argv[1], sys.argv[2], sys.argv[3], int(sys.argv[4])
check = sys.argv[5] if len(sys.argv) > 5 else ""
root = os.path.abspath(os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "..", ".."))
random.seed(1)
torch.manual_seed(1)
tok = AutoTokenizer.from_pretrained(base)
m = AutoModel.from_pretrained(base)
D = json.load(open(data))

# Словарь основы — 84 тысячи кусков, нашим текстам хватает 19: файл впятеро меньше.
cnt = collections.Counter()
for p in ("docs/**/*.md", "saas/blog/**/*.md", "saas/blog/**/*.js", "saas/console/guide*.js", "saas-gateway/support-*.js", "saas-gateway/support-*.txt", "CLAUDE.md", "tool/i18n/*.json"):
    for f in glob.glob(os.path.join(root, p), recursive=True):
        t = open(f, errors="ignore").read().lower()
        for i in range(0, len(t), 20000):
            cnt.update(tok(t[i:i + 20000], add_special_tokens=False)["input_ids"])
SPECIAL = ("[PAD]", "[UNK]", "[CLS]", "[SEP]", "[MASK]")
keep = []
for w, i in sorted(tok.get_vocab().items(), key=lambda x: x[1]):
    s = w.replace("##", "")
    if cnt[i] >= 2 or w in SPECIAL or len(s) == 1 and re.match(r"[а-яёa-z0-9!-/:-@\[-`{-~«»—–…№₽]", s) or re.fullmatch(r"[а-яё]{1,3}", s):
        keep.append((w, i))
T = json.loads(tok.backend_tokenizer.to_str())
T["model"]["vocab"] = {w: n for n, (w, _) in enumerate(keep)}
for a in T["added_tokens"]:
    a["id"] = T["model"]["vocab"][a["content"]]
for s in T["post_processor"]["special_tokens"].values():
    s["ids"] = [T["model"]["vocab"][x] for x in s["tokens"]]
tok = PreTrainedTokenizerFast(tokenizer_object=Tokenizer.from_str(json.dumps(T)), unk_token="[UNK]", pad_token="[PAD]", cls_token="[CLS]", sep_token="[SEP]", mask_token="[MASK]")
E = torch.nn.Embedding(len(keep), m.config.hidden_size, padding_idx=tok.pad_token_id)
E.weight.data = m.embeddings.word_embeddings.weight.data[[i for _, i in keep]].clone()
m.embeddings.word_embeddings = E
m.config.vocab_size = len(keep)
m.config.pad_token_id = tok.pad_token_id

names = sorted({d[0] for d in D})
ix = {n: i for i, n in enumerate(names)}
W = torch.nn.Parameter(torch.randn(len(names), m.config.hidden_size) * .02)
# Основа уже училась у нас — продолжаем с того, что она знает.
warm = os.path.join(base, "head.pt")
if os.path.exists(warm):
    old = torch.load(warm)
    for n, w in zip(old["names"], old["W"]):
        if n in ix:
            W.data[ix[n]] = w
warm = os.path.exists(warm)


def unit(x):
    return torch.nn.functional.normalize(x, dim=1)


def enc(L):
    b = tok([x.lower() for x in L], padding=True, truncation=True, max_length=48, return_tensors="pt")
    b.pop("token_type_ids", None)
    h = m(**b).last_hidden_state
    k = b["attention_mask"].unsqueeze(-1)
    return unit((h * k).sum(1) / k.sum(1))


def noise(s):
    """Опечатки, пропавшие и переставленные слова — как пишут с телефона."""
    w = s.split()
    if random.random() < .4 or not w:
        return s
    if len(w) > 2 and random.random() < .3:
        w.pop(random.randrange(len(w)))
    if len(w) > 2 and random.random() < .15:
        i = random.randrange(len(w) - 1)
        w[i], w[i + 1] = w[i + 1], w[i]
    if random.random() < .5:
        i = random.randrange(len(w))
        x = w[i]
        if len(x) > 4:
            j = random.randrange(1, len(x) - 1)
            w[i] = random.choice([x[:j] + x[j + 1:], x[:j] + x[j + 1] + x[j] + x[j + 2:], x[:j] + x[j] + x[j:], x[:j] + random.choice("аоеиунтсрвл") + x[j + 1:]])
    return " ".join(w)


def test():
    if not check:
        return ""
    m.eval()
    R = [l.strip().split("|") for l in open(check) if l.strip() and l[0] != "#"]
    with torch.no_grad():
        o = (enc([r[1] for r in R]) @ unit(W).T).argsort(1, descending=True).tolist()
    k = [next((i for i, x in enumerate(row) if names[x] in r[0].split(",") or names[x] == "iphone-pos" and "ios" in r[0]), 999) for r, row in zip(R, o)]
    m.train()
    return [len(R), sum(x == 0 for x in k), sum(x < 5 for x in k), sum(x < 20 for x in k)]


BS = 64
steps = epochs * len(D) // BS
opt = torch.optim.AdamW([{"params": m.parameters(), "lr": 1.5e-4 if warm else 3e-4}, {"params": [W], "lr": 6e-3}], weight_decay=.01)
sch = torch.optim.lr_scheduler.LambdaLR(opt, lambda s: min(1, (s + 1) / 100) * max(.03, 1 - s / steps))
t0 = time.time()
m.train()
for e in range(epochs):
    random.shuffle(D)
    for i in range(0, len(D) - BS, BS):
        B = D[i:i + BS]
        loss = torch.nn.functional.cross_entropy(20 * enc([noise(x[1]) for x in B]) @ unit(W).T, torch.tensor([ix[x[0]] for x in B]), label_smoothing=.05)
        opt.zero_grad()
        loss.backward()
        torch.nn.utils.clip_grad_norm_(m.parameters(), 1.)
        opt.step()
        sch.step()
    print("эпоха", e + 1, round(loss.item(), 2), test(), round(time.time() - t0), "с", flush=True)
    m.save_pretrained(out)
    tok.save_pretrained(out)
    torch.save({"W": W.detach(), "names": names}, os.path.join(out, "head.pt"))
