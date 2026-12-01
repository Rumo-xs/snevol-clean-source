"""A/B/C 实测：八股到底来自「粒度」还是「约束」。

三组同系统提示、同 brief、同模型，只改 user 侧：

  A  现状形态   —— 复刻 write_pipeline.dart::_taskBlock（条目化硬要求，一次 3000 字）
  B  A + 几何   —— 只加段落/句长/对话的分布约束，粒度不动
  C  场景化     —— 拆成 2 个封闭场景（各 1500 字），带入场/出场状态 + 同样几何约束

判据不是"读起来像不像人写的"，而是可以算的数：
段长中位、61+ 字长句占比、句长标准差、对话段占比、抽象词密度。
Snevol 现有正文（project/6/ch001）的基线在同目录 baseline.txt 里。

用法：
    python scripts/scene_ab.py            # 跑 A/B/C 三组并打分
    python scripts/scene_ab.py --only A   # 只跑一组
"""

from __future__ import annotations

import argparse
import json
import re
import statistics
import sys
import time
import urllib.request
from pathlib import Path

sys.path.insert(0, str(Path(__file__).parent))
from wb_chat_probe import DEFAULT_CRED, HEADERS, HOST, PATH, tokens_from  # noqa: E402

OUT = Path("<APP_ROOT>/.runtime/ab")
MODEL = "deepseek-v4.1-flash"

BRIEF = """深夜十一点四十，陈默用钥匙开门。客厅没开灯，书房门缝底下漏出一条光。
他听见母亲在讲电话，声音比平时低，语速也慢，句尾的调子是他从没听过的。
他在玄关站着没动，手里还拎着便利店的袋子，袋子里那罐啤酒在响。
母亲讲到一半停了几秒，然后说了一句他听不懂的话，就把电话挂了。
"""

# 复刻 write_pipeline.dart 第 301-311 行，一字不改
HARD_A = """【这一章要写什么】
见上面的场景。

【硬要求】
1. 不少于 3000 字，不超过 3450 字。写满之前不要收尾，不要写"未完待续"或任何总结。
2. 开头紧接场景，不要重新交代场景、不要复述前情。
3. 对话占三成以上，每个人说话有自己的口癖，不要所有人一个腔调。
4. 每个段落推进一件事：动作、信息或关系变化，任选其一。
   不要写"他感到""她意识到"这类概述。
5. 只输出正文，不要标题、不要分节、不要任何说明。"""

# 只加几何：不改粒度、不改任务，只约束"呼吸"
GEOM = """
【节奏要求】
- 段落以 60 到 140 字为主。一句一段的排版不要用。
- 每 300 字里至少出现一句 40 字以上的长句。
- 对话段（以「」开头的段）占全篇三成到四成，不要更多。
- 不要在段末写总结句或情绪判词。"""

SCENE_1 = """【这一场戏】
入场：陈默已经进门，鞋没换，袋子还拎在手上，客厅是黑的。
这一场只做一件事：他站在玄关，听完这通电话，并且做了一个很小的决定（不是冲进去，也不是走开）。
出场：电话挂了，书房的灯还亮着，他手里的袋子已经被他放到了鞋柜上。
写 1500 字左右，写到「他走出去/他转身」这类动作出现为止，不要往下推进第二件事。"""

SCENE_2 = """【上一场的结尾】
{prev}

【这一场戏】
入场：他刚离开玄关，袋子已经放下。
这一场只做一件事：他去厨房开那罐啤酒，母亲从书房出来了，两个人第一次说上话。
出场：对话停在一个没有回答的问题上。
写 1500 字左右。不要总结这一夜，不要写他的反思或决心。"""


def system_prompt() -> str:
    p = Path("<APP_ROOT>/app/assets/prompts/zh/tasks.json")
    slots = json.loads(p.read_text(encoding="utf-8"))["slots"]
    return slots["sys.task.write"]


def _stream(tok: str, system: str, user: str, max_tokens: int) -> dict:
    """流式一次调用，返回全文。**必须流式** —— 非流式后端直接 400。"""
    body = {
        "model": MODEL,
        "messages": [
            *([{"role": "system", "content": system}] if system else []),
            {"role": "user", "content": user},
        ],
        "max_tokens": max_tokens,
        "temperature": 0.7,
        "stream": True,
    }
    req = urllib.request.Request(
        HOST + PATH,
        data=json.dumps(body, ensure_ascii=False).encode("utf-8"),
        headers={**HEADERS, "Accept": "text/event-stream",
                 "Authorization": f"Bearer {tok}"},
        method="POST",
    )
    content: list[str] = []
    reasoning: list[str] = []
    usage: dict = {}
    finish = ""
    with urllib.request.urlopen(req, timeout=600) as resp:
        for raw in resp:
            line = raw.decode("utf-8", "replace").strip()
            if not line.startswith("data:"):
                continue
            data = line[5:].strip()
            if data == "[DONE]":
                break
            try:
                obj = json.loads(data)
            except json.JSONDecodeError:
                continue
            if obj.get("usage"):
                usage = obj["usage"]
            for ch in obj.get("choices") or []:
                if ch.get("finish_reason"):
                    finish = ch["finish_reason"]
                d = ch.get("delta") or {}
                if d.get("reasoning_content"):
                    reasoning.append(d["reasoning_content"])
                if d.get("content"):
                    content.append(d["content"])
    return {
        "text": "".join(content),
        "reasoning_chars": sum(len(x) for x in reasoning),
        "usage": usage,
        "finish": finish,
    }


def call(tok: str, user: str, tag: str) -> tuple[str, dict]:
    t0 = time.time()
    r = _stream(tok, system_prompt(), user, 20000)
    secs = time.time() - t0
    text = r["text"]
    OUT.mkdir(parents=True, exist_ok=True)
    (OUT / f"{tag}.txt").write_text(text, encoding="utf-8")
    meta = {
        "tag": tag,
        "secs": round(secs, 1),
        "chars": len(re.sub(r"\s", "", text)),
        "usage": r["usage"],
        "finish": r["finish"],
        "reasoning_chars": r["reasoning_chars"],
    }
    (OUT / f"{tag}.json").write_text(
        json.dumps(meta, ensure_ascii=False, indent=1), encoding="utf-8"
    )
    print(f"  [{tag}] {meta['chars']} 字 / {meta['secs']}s / finish={meta['finish']}"
          f" / 思考 {meta['reasoning_chars']} 字", flush=True)
    return text, meta


# ---------------------------------------------------------------- 打分

FUNC = set("的了是在我他她它们这那有没就都很也再要不或者着些一个和与对把被从到为以之其所而及等得地过")
SENT = re.compile(r"[。！？；…]+|\n\s*\n")
DIALOG = re.compile(r'^\s*[“"「『]')

GENERIC = [
    "仿佛", "似乎", "一丝", "一抹", "微微", "缓缓", "轻轻", "深深", "瞬间", "顿时",
    "不易察觉", "五味杂陈", "心中一动", "眼神复杂", "意味不明", "若有所思", "不知为何",
    "莫名", "涌起", "泛起", "不由得", "忍不住", "空气仿佛", "气氛变得", "情绪复杂",
    "难以言喻", "说不清", "下意识", "淡淡的", "轻轻地", "深深地", "眼眶有些", "喉结滚动",
]
CONCRETE = [
    "手指", "掌心", "呼吸", "喉", "后颈", "耳根", "鞋", "袖", "领", "门", "窗", "灯",
    "气味", "味", "声", "温度", "冰凉", "烫", "湿", "汗", "风", "影", "玻璃", "桌", "杯",
    "烟", "地砖", "墙角", "袋", "锁", "钥匙", "开关", "布", "纸",
]


def score(name: str, text: str) -> dict:
    sents = [s.strip() for s in SENT.split(text) if len(s.strip()) >= 2]
    lens = [len(s) for s in sents] or [0]
    paras = [p.strip() for p in re.split(r"\n\s*\n", text) if p.strip()] or [""]
    pl = [len(p) for p in paras]
    n = max(1, len(re.sub(r"\s", "", text)))
    dia = sum(1 for p in paras if DIALOG.match(p))
    g = sum(text.count(w) for w in GENERIC)
    c = sum(text.count(w) for w in CONCRETE)
    return {
        "组": name,
        "字数": n,
        "段数": len(paras),
        "段长中位": int(statistics.median(pl)),
        "≤40字段%": round(sum(1 for x in pl if x <= 40) / len(pl) * 100),
        "句长均值": round(statistics.mean(lens), 1),
        "句长std": round(statistics.pstdev(lens), 1),
        "61+字句%": round(sum(1 for x in lens if x >= 61) / len(lens) * 100),
        "40+字句%": round(sum(1 for x in lens if x >= 40) / len(lens) * 100),
        "对话段%": round(dia / len(paras) * 100),
        "抽象词/千字": round(g / n * 1000, 1),
        "具象词/千字": round(c / n * 1000, 1),
    }


def load_baseline() -> tuple[str, str]:
    """现有产出做对照：project/6/ch001。"""
    raw = Path("<APP_ROOT>/project/6/chapters/ch001.xml").read_text(
        encoding="utf-8", errors="replace"
    )
    return "现状 ch001", "\n\n".join(re.findall(r"<p>(.*?)</p>", raw, re.S))


def show(rows: list[dict]) -> None:
    cols = list(rows[0].keys())
    w = {k: max(len(k) * 2, *(len(str(r[k])) for r in rows)) for k in cols}
    print("  " + " | ".join(k.ljust(w[k]) for k in cols))
    for r in rows:
        print("  " + " | ".join(str(r[k]).ljust(w[k]) for k in cols))


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--only", default="", help="A/B/C 只跑一个")
    a = ap.parse_args()

    toks = tokens_from(DEFAULT_CRED)
    if not toks:
        print("没有可用凭据")
        return 1
    tok = toks[0]["token"] if isinstance(toks[0], dict) else toks[0]
    OUT.mkdir(parents=True, exist_ok=True)

    texts: dict[str, str] = {}
    which = set(a.only.upper()) if a.only else {"A", "B", "C"}

    if "A" in which:
        texts["A 现状"] = call(tok, f"{BRIEF}\n{HARD_A}", "A")[0]
    if "B" in which:
        texts["B 现状+几何"] = call(tok, f"{BRIEF}\n{HARD_A}\n{GEOM}", "B")[0]
    if "C" in which:
        s1 = call(tok, f"{BRIEF}\n{SCENE_1}\n{GEOM}", "C1")[0]
        tail = s1[-300:].strip()
        s2 = call(tok, SCENE_2.format(prev=tail) + GEOM, "C2")[0]
        texts["C 场景化"] = s1.rstrip() + "\n\n" + s2.lstrip()

    bn, bt = load_baseline()
    rows = [score(bn, bt)]
    rows += [score(k, v) for k, v in texts.items()]
    print("\n=== 指标（同模型 deepseek-v4.1-flash）")
    show(rows)
    (OUT / "scores.json").write_text(
        json.dumps(rows, ensure_ascii=False, indent=1), encoding="utf-8"
    )
    print(f"\n产物：{OUT}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
