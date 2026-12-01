"""小说项目：一书一目录。卷 / 章 / 场景 / 角色 / 伏笔账本。

多本书之间严格隔离 —— 任何读写都必须带 project_id，没有全局正文状态。
"""

from __future__ import annotations

import hashlib
import json
import logging
import os
import re
import threading
import time
from contextlib import contextmanager
from pathlib import Path
from typing import Any

from pydantic import BaseModel, Field

from .. import textio
from ..paths import HOME_DIR, PROJECTS_DIR as _PROJECTS_DIR

log = logging.getLogger(__name__)

PROJECTS_DIR = _PROJECTS_DIR

# 整份 project.json 的读-改-写必须串行。实测 8 个并发写只剩 1 个生效 ——
# 后台回落、用户保存、agent 改设定同时发生时，数据会静默丢失。
_LOCK = threading.RLock()
MAX_CHAPTER_BYTES = 8 * 1024 * 1024

# 目录名就是书名。只挡文件系统真正不接受的字符，中文、空格、括号都留着。
_BAD_CHARS = re.compile(r'[<>:"/\\|?*\x00-\x1f]')
_RESERVED = {"CON", "PRN", "AUX", "NUL",
             *(f"COM{i}" for i in range(1, 10)),
             *(f"LPT{i}" for i in range(1, 10))}


def valid_pid(pid: str) -> bool:
    if not pid or len(pid) > 80:
        return False
    if pid in (".", "..") or pid != pid.strip() or pid.endswith("."):
        return False
    if _BAD_CHARS.search(pid):
        return False
    return pid.upper() not in _RESERVED


class Scene(BaseModel):
    """场景是长篇最小的结构单位。一章可以有多个场景（换地点/换视角）。"""

    id: str
    location: str = ""
    time: str = ""
    present: list[str] = Field(default_factory=list)  # 在场角色 id，决定加载谁的角色卡
    intent: str = ""                                   # 这一场要发生什么
    turn: str = ""                                     # 结束时局面如何改变
    words: int = 0


class Chapter(BaseModel):
    id: str
    title: str = ""
    order: int = 0
    volume: int = 1
    summary: str = ""
    pov: str = ""                       # 主视角角色 id
    words: int = 0
    updated: float = 0.0
    scenes: list[Scene] = Field(default_factory=list)
    debts: list[str] = Field(default_factory=list)   # 本章要回收的伏笔
    hooks: list[str] = Field(default_factory=list)   # 本章埋下的伏笔
    beats: list[str] = Field(default_factory=list)   # 本章发生了什么（3-5 条）
    cast: list[str] = Field(default_factory=list)    # 登场角色 id，含龙套
    # 正文内容指纹。事实和状态记下抽取时的指纹，正文一改就能比对出「这批记忆过期了」
    content_hash: str = ""
    # 最近一次成功回落（抽梗概/事实/状态）时的正文指纹。
    # 有了它才能判断「这次保存要不要重跑回落」—— 否则每按一次 Ctrl+S
    # 就重抽一遍，一章白白多烧两千 token。
    absorbed_hash: str = ""

    @property
    def display(self) -> str:
        return self.title or self.id


class Volume(BaseModel):
    index: int = 1
    title: str = ""
    summary: str = ""                   # 卷级摘要，长篇的分层关键

    @property
    def display(self) -> str:
        return self.title or f"第{self.index}卷"


class Debt(BaseModel):
    """伏笔账本的一条。埋设与回收成对记账，超期未收就该报警。"""

    id: str
    name: str
    planted: str = ""                   # 埋设章节 id
    due: str = ""                       # 计划回收章节 id
    resolved: str = ""                  # 实际回收章节 id
    note: str = ""

    @property
    def open(self) -> bool:
        return not self.resolved


class Fact(BaseModel):
    """一条已确立的客观事实。漂移的根源是这些细节只存在于正文里，
    写后面的章节时模型看不到，只能靠编。抽出来存成条目就能逐条比对。
    """

    key: str            # 归一化键，如 陈屿.疤.来源
    value: str          # 事实值，如 学校东门报刊亭的玻璃
    chapter: str = ""   # 确立于哪一章
    quote: str = ""     # 原文引用，作为证据
    entity: str = ""    # 关联实体，如 陈屿
    source_hash: str = ""   # 抽取时正文的指纹，与 chapter.content_hash 比对判断时效


class CharState(BaseModel):
    """某个角色在某一章结束时的状态。按章存成轨迹，不覆盖。"""

    character: str
    chapter: str = ""
    desc: str = ""          # 首次出现时的一句话，用于自动建卡
    location: str = ""
    condition: str = ""
    knows: list[str] = Field(default_factory=list)
    relations: dict[str, str] = Field(default_factory=dict)
    source_hash: str = ""


class Character(BaseModel):
    """角色档案。原来只有一句 desc，写长一点就撑不住了 ——
    写第 40 章需要知道这个人的说话方式、身份、外貌，而不是一句"沉默记仇"。
    """

    id: str
    name: str
    aliases: list[str] = Field(default_factory=list)  # 别名/称谓：林医生、知夏
    role: str = ""          # 主角 / 配角 / 反派 / 龙套
    gender: str = ""
    age: str = ""
    identity: str = ""      # 身份：心内科主治医师 / 建筑事务所合伙人
    appearance: str = ""    # 外貌：身高体型、发型、特征、惯常穿着
    personality: str = ""   # 性格：三个词 + 一条行为倾向
    skills: str = ""        # 能力：专业能力、特长、短板
    background: str = ""    # 背景：家庭、经历、与主线的关系
    speech: str = ""        # 说话方式：口癖、句长、称谓习惯
    relations: str = ""     # 与主要人物的关系
    voice: str = ""         # 声线锚点，转剧本时复用
    first_chapter: str = "" # 首次登场
    status: str = ""        # 当前状态，每章由状态机回落更新
    location: str = ""      # 当前位置，同上
    desc: str = ""          # 一句话摘要（兼容旧数据 / 上下文速览）
    updated: float = 0.0


class Project(BaseModel):
    id: str
    title: str = ""
    premise: str = ""       # 一句话故事前提
    logline: str = ""       # 全书摘要（滚动更新，长篇必需）
    genre: str = ""
    target_words: int = 0
    created: float = 0.0
    updated: float = 0.0
    chapters: list[Chapter] = Field(default_factory=list)
    characters: list[Character] = Field(default_factory=list)
    volumes: list[Volume] = Field(default_factory=list)
    debts: list[Debt] = Field(default_factory=list)
    facts: list[Fact] = Field(default_factory=list)
    states: list[CharState] = Field(default_factory=list)
    style_profile: str = ""     # 绑定的文风档案名，空则按书名找
    # 已经抽过事实的章（抽到 0 条也算）。用来区分「这章确实没有可抽的细节」
    # 和「这章还没抽」—— 否则每点一次「开始抽取」都会把零事实的章反复重跑。
    facts_tried: list[str] = Field(default_factory=list)

    def chapter(self, cid: str) -> Chapter | None:
        return next((c for c in self.chapters if c.id == cid), None)

    def ordered(self) -> list[Chapter]:
        return sorted(self.chapters, key=lambda c: (c.order, c.id))

    def previous(self, cid: str) -> Chapter | None:
        seq = self.ordered()
        for i, ch in enumerate(seq):
            if ch.id == cid:
                return seq[i - 1] if i > 0 else None
        return None

    def volume_of(self, index: int) -> Volume | None:
        return next((v for v in self.volumes if v.index == index), None)

    def open_debts(self) -> list[Debt]:
        return [d for d in self.debts if d.open]

    def character(self, cid: str) -> Character | None:
        return next((c for c in self.characters if c.id == cid), None)

    def facts_for(self, entities: list[str]) -> list[Fact]:
        if not entities:
            return self.facts
        names = set(entities)
        return [f for f in self.facts if not f.entity or f.entity in names]

    def facts_of_key(self, key: str) -> list[Fact]:
        return [f for f in self.facts if f.key == key]


def _root(pid: str) -> Path:
    if not valid_pid(pid):
        raise ValueError(f"非法的项目 id: {pid}")
    return PROJECTS_DIR / pid


def _ensure_root(pid: str) -> Path:
    root = _root(pid)
    (root / "chapters").mkdir(parents=True, exist_ok=True)
    return root


def next_id(existing: list[str], prefix: str, width: int = 0) -> str:
    """在已有 id 里挑下一个可用编号。

    原来各处用 `len(items) + 1` 拼 id —— 删过一条就撞号（删了 c002，
    新建又是 c003 而 c003 已经在），撞上之后按 id 查到的永远是先建的那条，
    表现是「改了角色卡没反应」。
    """
    used = {x for x in existing if x.startswith(prefix)}
    n = 1
    while True:
        cand = f"{prefix}{n:0{width}d}" if width else f"{prefix}{n}"
        if cand not in used:
            return cand
        n += 1


def slugify(text: str) -> str:
    """书名 → 目录名。保留中文与空格，只去掉文件系统不认的字符。"""
    name = _BAD_CHARS.sub("", (text or "").strip())
    name = re.sub(r"\s+", " ", name).strip(" .")
    name = name[:60].strip(" .")
    return name or "未命名"


def _repair_ids() -> None:
    """目录名才是 id。project.json 里的 id 是历史遗留（迁移时按书名改了目录名），
    不改就会出现「列表里有、点进去 404」——因为 get() 按目录找，列表按文件里的 id 显示。
    """
    if not PROJECTS_DIR.exists():
        return
    for d in PROJECTS_DIR.iterdir():
        meta = d / "project.json"
        if not d.is_dir() or not meta.exists() or not valid_pid(d.name):
            continue
        try:
            data = textio.read_json(meta)
        except Exception:  # noqa: BLE001
            continue
        if not isinstance(data, dict) or data.get("id") == d.name:
            continue
        data["id"] = d.name
        tmp = meta.with_suffix(".json.tmp")
        tmp.write_text(json.dumps(data, ensure_ascii=False, indent=2), encoding="utf-8")
        os.replace(tmp, meta)


def ensure_projects_dir() -> None:
    """建库，并在第一次切到新目录时把旧库搬过来。

    旧版把书放在 <运行态>/projects/project-67778 这种地方，用户根本找不到。
    新位置是 exe 同级 project/<书名>。第一次启动时复制（不移动）旧的，书名做目录名。
    """
    PROJECTS_DIR.mkdir(parents=True, exist_ok=True)
    legacy = HOME_DIR / "projects"
    try:
        if legacy.resolve() == PROJECTS_DIR.resolve() or not legacy.exists():
            _repair_ids()
            return
        if any(PROJECTS_DIR.iterdir()):
            _repair_ids()
            return
        import shutil

        for d in legacy.iterdir():
            meta = d / "project.json"
            if not d.is_dir() or not meta.exists():
                continue
            try:
                title = textio.read_json(meta).get("title") or d.name
            except Exception:  # noqa: BLE001
                title = d.name
            target = PROJECTS_DIR / slugify(title)
            n = 2
            while target.exists():
                target = PROJECTS_DIR / f"{slugify(title)}-{n}"
                n += 1
            shutil.copytree(d, target)
    except OSError:
        # 迁移失败不影响新建书；旧库还在，用户可以手动拷
        pass
    _repair_ids()


def list_projects() -> list[Project]:
    if not PROJECTS_DIR.exists():
        return []
    out: list[Project] = []
    for d in sorted(PROJECTS_DIR.iterdir()):
        if not d.is_dir() or not (d / "project.json").exists():
            continue
        try:
            data = textio.read_json(d / "project.json")
            if not isinstance(data, dict):
                continue
            out.append(Project.model_validate(data))
        except Exception:  # noqa: BLE001 - 单个项目坏了不能拖垮整个列表
            continue
    out.sort(key=lambda p: p.updated or p.created, reverse=True)
    return out


@contextmanager
def locked():
    """只加锁不落盘。给「内部自己会 save」的操作（如工具执行）用。"""
    with _LOCK:
        yield


@contextmanager
def transaction(pid: str):
    """读-改-写事务。所有修改项目文件的代码都必须走这里。

    用法：
        with store.transaction(pid) as project:
            project.characters.append(...)
    """
    with _LOCK:
        project = get(pid)
        if project is None:
            raise KeyError(pid)
        yield project
        save(project)


def get(pid: str) -> Project | None:
    """读项目。并发写时偶发读到替换窗口，重试几次而不是直接返回 None。

    pid 非法（../、CON、超长）直接当「不存在」——以前会抛 ValueError，
    一路冒到路由变成 500，用户看到的是服务器错误而不是 404。
    """
    if not valid_pid(pid):
        return None
    path = _root(pid) / "project.json"
    last: Exception | None = None
    for attempt in range(4):
        if not path.exists():
            if attempt == 3:
                return None
            time.sleep(0.01)
            continue
        try:
            return Project.model_validate_json(textio.read_text(path))
        except Exception as exc:  # noqa: BLE001
            last = exc
            time.sleep(0.01)
    if last is not None:
        return None
    return None


def save(project: Project) -> None:
    """原子写。直接 write_text 会让并发读读到半截文件（JSON 解析失败）。

    先写 .tmp 再 os.replace —— 替换是原子的，读端要么看到旧版要么看到新版。

    三处硬要求，都是踩过的：
    1. 临时文件名必须带 pid+线程号。写死 `project.json.tmp` 时，两路并发
       （后台回落 / 用户保存 / agent 改设定）会往同一个临时文件里写不同内容，
       再交替 replace —— 结果是「文件里是 A 读到的是 B」或者 json 半截。
    2. 整个函数要持锁（RLock，transaction 里再调进来不会死锁）。只保证单次写原子
       不够：并发时后写的会覆盖先写改的字段。
    3. 落盘前 fsync。os.replace 只保证「要么新要么旧」，不保证内容已经离开页缓存；
       断电后可能拿到一个长度对、内容全 0 的 project.json。
    """
    root = _ensure_root(project.id)
    payload = project.model_dump_json(indent=2, ensure_ascii=False)
    with _LOCK:
        project.updated = time.time()
        target = root / "project.json"
        tmp = root / f".project.json.{os.getpid()}-{threading.get_ident()}.tmp"
        with open(tmp, "w", encoding="utf-8", newline="\n") as fh:
            fh.write(payload)
            fh.flush()
            os.fsync(fh.fileno())
        # Windows 上 os.replace 偶尔会撞到 WinError 5/32：杀毒软件正在扫这个文件，
        # 或者另一个进程刚好开着它。重试几次就好，直接抛会把整次编辑弄丢。
        for attempt in range(5):
            try:
                os.replace(tmp, target)
                break
            except PermissionError:
                if attempt == 4:
                    try:
                        tmp.unlink(missing_ok=True)
                    except OSError:
                        pass
                    raise
                time.sleep(0.05 * (attempt + 1))
            except OSError:
                # 不是权限问题（磁盘满 / 路径没了）就别重试，但也要清掉临时文件
                try:
                    tmp.unlink(missing_ok=True)
                except OSError:
                    pass
                raise
        # 留一份上一版：project.json 被写坏（同步盘、断电、手改）时，
        # 没有备份就只能看着这本书从列表里消失。这一个 copy 是换命钱。
        try:
            _write_bak(target)
        except OSError:
            pass


BACKUP_NAME = "project.json.bak"


def _write_bak(target: Path) -> None:
    """把刚写好的 project.json 复制一份成 .bak（不加锁，调用方已持有）。"""
    data = target.read_bytes()
    bak = target.with_name(BACKUP_NAME)
    tmp = target.with_name(f".{BACKUP_NAME}.{os.getpid()}.tmp")
    tmp.write_bytes(data)
    os.replace(tmp, bak)


def create(title: str, premise: str = "", genre: str = "") -> Project:
    """建书。

    目录是唯一真源，所以用 mkdir 抢名字（原子操作），而不是「先查再建」——
    后者在并发下会让 10 个同名请求拿到同一个 id，互相把 project.json 覆盖掉。
    """
    base = slugify(title)
    with _LOCK:
        n = 1
        while True:
            pid = base if n == 1 else f"{base}-{n}"
            root = PROJECTS_DIR / pid
            try:
                root.mkdir(parents=True, exist_ok=False)
                break
            except FileExistsError:
                n += 1
                if n > 999:
                    raise ValueError(f"同名项目过多：{base}")
        project = Project(
            id=pid, title=title or pid, premise=premise, genre=genre,
            created=time.time(), updated=time.time(),
            volumes=[Volume(index=1, title="第一卷")],
        )
        save(project)
        (root / "chapters").mkdir(parents=True, exist_ok=True)
    # 固有知识库在锁外建：装十套题材规范要拷 1MB 文件，攥着全局锁做会卡住所有读写。
    # 幂等，失败也不抛 —— 一本没带资料的书还能写，建不出来的书最糟。
    try:
        from . import builtin as builtin_mod

        builtin_mod.ensure(pid)
    except Exception:  # noqa: BLE001
        log.warning("固有知识库初始化失败：%s", pid, exc_info=True)
    return project


def add_chapter(pid: str, title: str, volume: int = 1) -> Chapter:
    with _LOCK:
        return _add_chapter(pid, title, volume)


def _add_chapter(pid: str, title: str, volume: int = 1,
                 allow_duplicate: bool = False) -> Chapter:
    project = get(pid)
    if project is None:
        raise KeyError(pid)
    clean = (title or "").strip()
    if clean and not allow_duplicate:
        for existing in project.chapters:
            if existing.title == clean:
                raise ValueError(f"同名章节已存在：{clean}（{existing.id}）")
    order = len(project.chapters) + 1
    cid = f"ch{order:03d}"
    while project.chapter(cid) is not None:
        order += 1
        cid = f"ch{order:03d}"
    ch = Chapter(
        id=cid, title=title or f"第 {order} 章", order=order,
        volume=volume, updated=time.time(),
    )
    project.chapters.append(ch)
    save(project)
    (_root(pid) / "chapters" / f"{cid}.md").write_text("", encoding="utf-8")
    return ch


HISTORY_DIR = ".history"
MAX_SNAPSHOTS = 12


def history_dir(pid: str, cid: str) -> Path:
    return _root(pid) / HISTORY_DIR / cid


def snapshot(pid: str, cid: str) -> str:
    """写前快照。覆盖正文是不可逆的，至少留一份能退回去的。

    返回快照文件名（时间戳），失败返回空串。
    """
    path = chapter_path(pid, cid)
    if not path.exists():
        return ""
    try:
        text = textio.decode_bytes(path.read_bytes())[0]
    except OSError:
        return ""
    if not text.strip():
        return ""
    d = history_dir(pid, cid)
    d.mkdir(parents=True, exist_ok=True)
    # 时间戳精确到毫秒，但毫秒也可能撞：连点保存 / 后台回落同秒写完，
    # 撞上就是「后一份把前一份覆盖掉」，而用户以为有两个版本可回。
    # 撞了就往后挪 1ms 找一个空位，保持文件名仍是 restore() 认的格式。
    now = time.time()
    stamp = ""
    for bump in range(1000):
        ms = int(round((now + bump / 1000.0) * 1000))
        cand = time.strftime("%Y%m%d-%H%M%S", time.localtime(ms / 1000.0)) + f"-{ms % 1000:03d}"
        if not (d / f"{cand}.md").exists():
            stamp = cand
            break
    if not stamp:
        return ""
    try:
        (d / f"{stamp}.md").write_text(text, encoding="utf-8")
    except OSError:
        return ""
    # 只留最近 MAX_SNAPSHOTS 份
    files = sorted(d.glob("*.md"), key=lambda f: f.name)
    for old in files[:-MAX_SNAPSHOTS]:
        try:
            old.unlink()
        except OSError:
            pass
    return stamp


def list_snapshots(pid: str, cid: str) -> list[dict[str, Any]]:
    d = history_dir(pid, cid)
    if not d.exists():
        return []
    out: list[dict[str, Any]] = []
    for f in sorted(d.glob("*.md"), key=lambda f: f.name, reverse=True):
        try:
            size = f.stat().st_size
        except OSError:
            continue
        out.append({"stamp": f.stem, "bytes": size})
    return out


def restore(pid: str, cid: str, stamp: str) -> bool:
    """回滚到某个快照。当前内容会先被快照，回滚本身也可撤销。"""
    if not re.match(r"^[0-9]{8}-[0-9]{6}-[0-9]{3}$", stamp):
        raise ValueError(f"非法的快照标识: {stamp}")
    src = history_dir(pid, cid) / f"{stamp}.md"
    if not src.exists():
        return False
    snapshot(pid, cid)
    text = textio.read_text(src)
    _write_chapter(pid, cid, text)
    return True


def chapter_path(pid: str, cid: str) -> Path:
    if not re.match(r"^ch\d{3,}$", cid):
        raise ValueError(f"非法的章节 id: {cid}")
    return _root(pid) / "chapters" / f"{cid}.md"


def delete_chapter(pid: str, cid: str) -> bool:
    """删一章：从章节目录摘掉，正文文件删掉，挂在它身上的记忆一起清。

    只摘目录会留下「幽灵记忆」：这一章抽出的事实 / 角色状态 / 快照还在，
    下一次装配上下文时照旧被当成已确立事实喂进去 —— 用户删掉的剧情继续影响
    后面的章节，而且从界面上完全看不出这些内容来自哪。
    """
    with _LOCK:
        project = get(pid)
        if project is None:
            raise KeyError(pid)
        if project.chapter(cid) is None:
            return False
        project.chapters = [c for c in project.chapters if c.id != cid]
        project.facts = [f for f in project.facts if f.chapter != cid]
        project.states = [s for s in project.states if s.chapter != cid]
        project.facts_tried = [x for x in project.facts_tried if x != cid]
        project.updated = time.time()
        save(project)
        try:
            chapter_path(pid, cid).unlink()
        except OSError:
            pass
        # 快照目录整棵删掉；删不掉不算失败（可能被别的进程开着）
        snap_dir = history_dir(pid, cid)
        if snap_dir.exists():
            for f in snap_dir.glob("*.md"):
                try:
                    f.unlink()
                except OSError:
                    pass
            try:
                snap_dir.rmdir()
            except OSError:
                pass
        return True


def rename_project(pid: str, title: str) -> Project:
    """改书名 = 改目录名 + 改 id。这是「书就是目录」的直接后果。

    同一卷内 os.replace 是原子的；失败就抛 ValueError，让界面提示而不是假装成功。
    """
    with _LOCK:
        project = get(pid)
        if project is None:
            raise KeyError(pid)
        new_title = (title or "").strip()
        if not new_title:
            raise ValueError("书名不能为空")
        base = slugify(new_title)
        if base == pid:
            project.title = new_title
            project.updated = time.time()
            save(project)
            return project

        target = PROJECTS_DIR / base
        n = 2
        while target.exists():
            target = PROJECTS_DIR / f"{base}-{n}"
            n += 1
        try:
            (PROJECTS_DIR / pid).rename(target)
        except OSError as exc:
            raise ValueError(f"重命名失败：{exc}") from exc

        project.id = target.name
        project.title = new_title
        project.updated = time.time()
        save(project)
        return project


def transform_chapters(pid: str, fn):
    """对整本书逐章应用 fn(text) -> (new_text, changed)。

    一次调用里做完，不要一章一个 HTTP：34 章 = 68 次往返，
    界面会明显卡住，期间切换章节还要排在锁后面等。

    单章失败不中断整批：读到一半被删的章节（transform 跑着时用户按了删除）
    只跳过它，其余照改 —— 否则前面已经改好的章节白改，接口还回 500。
    """
    project = get(pid)
    if project is None:
        raise KeyError(pid)
    hits = 0
    touched = 0
    skipped: list[str] = []
    for ch in list(project.chapters):
        try:
            path = chapter_path(pid, ch.id)
        except ValueError:
            skipped.append(ch.id)
            continue
        try:
            text = read_chapter(pid, ch.id)
        except (OSError, ValueError):
            skipped.append(ch.id)
            continue
        new_text, changed = fn(text)
        if changed <= 0:
            continue
        try:
            write_chapter(pid, ch.id, new_text)
        except KeyError:
            skipped.append(ch.id)
            continue
        hits += changed
        touched += 1
    return {"hits": hits, "chapters": touched, "skipped": skipped}


def read_chapter(pid: str, cid: str) -> str:
    """读正文。编码不猜死：UTF-8 不行就按 GB18030 解。

    用 `errors="replace"` 硬读会让整章变成 U+FFFD，用户看到的是「文件坏了」，
    而实际上只是编码不同 —— 更糟的是他一旦按保存，乱码就被写回磁盘，原文真没了。
    """
    path = chapter_path(pid, cid)
    if not path.exists():
        return ""
    try:
        raw = path.read_bytes()
    except OSError:
        return ""
    return textio.decode_bytes(raw)[0]


def write_chapter(pid: str, cid: str, text: str) -> Chapter:
    with _LOCK:
        return _write_chapter(pid, cid, text)


def content_hash(text: str) -> str:
    """正文指纹。只取规范化后的全文，改动任何一处都会变。"""
    norm = re.sub(r"\s+", "", text or "")
    return hashlib.sha1(norm.encode("utf-8")).hexdigest()[:16]


def is_stale(chapter_hash: str, source_hash: str) -> bool:
    """记忆是否过期。任一方为空时按「未知」处理，不算过期。"""
    if not chapter_hash or not source_hash:
        return False
    return chapter_hash != source_hash


def _write_chapter(pid: str, cid: str, text: str) -> Chapter:
    project = get(pid)
    if project is None:
        raise KeyError(pid)
    raw = text.encode("utf-8")
    if len(raw) > MAX_CHAPTER_BYTES:
        raise ValueError("章节超出大小限制")
    # 顺序要紧：先确认章节存在，再动文件。
    # 反过来写会留下「目录里没有、磁盘上有」的孤儿 md —— 删章、重建章之后
    # 这份孤儿会被 find / transform 当成真章节读出来，内容还永远是旧的。
    ch = project.chapter(cid)
    if ch is None:
        raise KeyError(f"章节不存在: {cid}")
    path = chapter_path(pid, cid)
    path.parent.mkdir(parents=True, exist_ok=True)
    # 内容真的变了才留快照，避免每敲一次 Ctrl+S 就存一份
    if path.exists():
        try:
            old = textio.decode_bytes(path.read_bytes())[0]
        except OSError:
            old = ""
        if old.strip() and old != text:
            snapshot(pid, cid)
    path.write_text(text, encoding="utf-8", newline="\n")

    ch.words = len(re.sub(r"\s", "", text))
    ch.content_hash = content_hash(text)
    ch.updated = time.time()
    save(project)
    return ch


def set_summary(pid: str, cid: str, summary: str) -> None:
    with _LOCK:
        project = get(pid)
        if project is None:
            return
        ch = project.chapter(cid)
        if ch is None:
            return
        ch.summary = summary.strip()[:400]
        save(project)


def _set_summary_unused(pid: str, cid: str, summary: str) -> None:
    project = get(pid)
    if project is None:
        return
    ch = project.chapter(cid)
    if ch is None:
        return
    ch.summary = summary.strip()[:400]
    save(project)


def tail_text(pid: str, cid: str, chars: int = 800) -> str:
    text = read_chapter(pid, cid)
    if len(text) <= chars:
        return text
    return "…" + text[-chars:]


def to_dict(project: Project) -> dict[str, Any]:
    # model_dump(mode="json") 直接给出可序列化结构。
    # 原来的 model_dump_json() + json.loads() 是把整本书序列化两遍：
    # 百章书带几千条事实时，光这一下就能吃掉几十毫秒 × 每次列表刷新。
    return project.model_dump(mode="json")
