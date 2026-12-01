"""SQLite 运行态：LLM 用量记账、任务状态。可删可重建，不进 git。"""

from __future__ import annotations

import sqlite3
import threading
import time
from typing import Any

from ..paths import DB_PATH, ensure_dirs

_SCHEMA = """
CREATE TABLE IF NOT EXISTS llm_runs (
  id            INTEGER PRIMARY KEY AUTOINCREMENT,
  ts            REAL    NOT NULL,
  project_id    TEXT    NOT NULL DEFAULT '',
  task          TEXT    NOT NULL DEFAULT '',
  provider      TEXT    NOT NULL DEFAULT '',
  model         TEXT    NOT NULL DEFAULT '',
  input_tokens  INTEGER NOT NULL DEFAULT 0,
  output_tokens INTEGER NOT NULL DEFAULT 0,
  cached_tokens INTEGER NOT NULL DEFAULT 0,
  cost_usd      REAL    NOT NULL DEFAULT 0,
  ok            INTEGER NOT NULL DEFAULT 1,
  error         TEXT    NOT NULL DEFAULT '',
  duration_ms   INTEGER NOT NULL DEFAULT 0
);
CREATE INDEX IF NOT EXISTS idx_runs_ts ON llm_runs(ts DESC);

CREATE TABLE IF NOT EXISTS run_state (
  run_id     TEXT PRIMARY KEY,
  kind       TEXT NOT NULL DEFAULT '',
  status     TEXT NOT NULL DEFAULT 'pending',
  payload    TEXT NOT NULL DEFAULT '{}',
  updated_at REAL NOT NULL
);

-- 积分制厂商的消耗账单：一轮一条，按 渠道 + 账号 归档。
-- `before`/`after` 是任务前后该账号的可用积分快照，`used` 是差值。
CREATE TABLE IF NOT EXISTS credit_ledger (
  id         INTEGER PRIMARY KEY AUTOINCREMENT,
  ts         REAL    NOT NULL,
  run_id     INTEGER NOT NULL DEFAULT 0,
  channel    TEXT    NOT NULL DEFAULT '',
  account_id TEXT    NOT NULL DEFAULT '',
  nickname   TEXT    NOT NULL DEFAULT '',
  provider   TEXT    NOT NULL DEFAULT '',
  model      TEXT    NOT NULL DEFAULT '',
  task       TEXT    NOT NULL DEFAULT '',
  project_id TEXT    NOT NULL DEFAULT '',
  before_amt REAL    NOT NULL DEFAULT 0,
  after_amt  REAL    NOT NULL DEFAULT 0,
  used       REAL    NOT NULL DEFAULT 0
);
CREATE INDEX IF NOT EXISTS idx_ledger_account ON credit_ledger(channel, account_id, ts DESC);
CREATE INDEX IF NOT EXISTS idx_ledger_run ON credit_ledger(run_id);

-- 最近一次读到的积分快照（避免每轮任务都去打上游十几秒）
CREATE TABLE IF NOT EXISTS credit_snapshot (
  channel    TEXT NOT NULL,
  account_id TEXT NOT NULL,
  nickname   TEXT NOT NULL DEFAULT '',
  available  REAL NOT NULL DEFAULT 0,
  -- 累计已用（各包 used 之和）：单调递增，签到不会退回，用它做差分比余额稳
  used_total REAL NOT NULL DEFAULT 0,
  -- 累计额度与包数：只用来「打开页面先显示上次的数字」，
  -- 没有它就只能显示「—」，用户以为必须手点刷新。
  total_amt  REAL NOT NULL DEFAULT 0,
  pkg_count  INTEGER NOT NULL DEFAULT 0,
  ts         REAL NOT NULL,
  PRIMARY KEY (channel, account_id)
);
"""

_lock = threading.Lock()
_conn: sqlite3.Connection | None = None


def _migrate(conn: sqlite3.Connection) -> None:
    """老库补列。只加不改，失败也不拦启动。"""
    try:
        cols = {r[1] for r in conn.execute("PRAGMA table_info(credit_snapshot)")}
        if "used_total" not in cols:
            conn.execute("ALTER TABLE credit_snapshot ADD COLUMN used_total REAL NOT NULL DEFAULT 0")
        # 补这两列之前只能显示「点刷新积分」——现在打开页面就能看到上次的数字
        if "total_amt" not in cols:
            conn.execute("ALTER TABLE credit_snapshot ADD COLUMN total_amt REAL NOT NULL DEFAULT 0")
        if "pkg_count" not in cols:
            conn.execute("ALTER TABLE credit_snapshot ADD COLUMN pkg_count INTEGER NOT NULL DEFAULT 0")
        conn.commit()
    except sqlite3.DatabaseError:
        pass


def _open() -> sqlite3.Connection:
    conn = sqlite3.connect(DB_PATH, check_same_thread=False)
    conn.row_factory = sqlite3.Row
    return conn


def connect() -> sqlite3.Connection:
    global _conn
    with _lock:
        if _conn is None:
            ensure_dirs()
            _conn = _open()
            try:
                _conn.executescript(_SCHEMA)
                _migrate(_conn)
            except sqlite3.DatabaseError:
                # 硬断电 / 磁盘写坏之后数据库会变成「file is not a database」。
                # 不隔离的话所有记账接口全 500，还会让 /v1/usage 把界面带崩。
                # 挪走留证，然后起一个空库继续跑。
                try:
                    _conn.close()
                except sqlite3.Error:
                    pass
                broke = DB_PATH.with_name(f"snevol.db.corrupt-{int(time.time())}")
                try:
                    DB_PATH.replace(broke)
                except OSError:
                    pass
                _conn = _open()
                _conn.executescript(_SCHEMA)
            # 老库没有 project_id 列：补上。历史行归到 ''（不影响新账）
            cols = {row[1] for row in _conn.execute("PRAGMA table_info(llm_runs)")}
            if "project_id" not in cols:
                _conn.execute(
                    "ALTER TABLE llm_runs ADD COLUMN project_id TEXT NOT NULL DEFAULT ''")
            # 索引必须在补列之后建：老库先建带 project_id 的索引会直接报错
            _conn.execute(
                "CREATE INDEX IF NOT EXISTS idx_runs_project ON llm_runs(project_id, ts DESC)")
            _conn.commit()
        return _conn


def record_run(*, task: str, provider: str, model: str, input_tokens: int = 0,
               output_tokens: int = 0, cached_tokens: int = 0, cost_usd: float = 0.0,
               ok: bool = True, error: str = "", duration_ms: int = 0,
               project_id: str = "") -> int:
    """记一轮调用，返回 run id —— 积分账单要挂在这个 id 上。"""
    conn = connect()
    with _lock:
        cur = conn.execute(
            "INSERT INTO llm_runs (ts, project_id, task, provider, model, input_tokens,"
            " output_tokens, cached_tokens, cost_usd, ok, error, duration_ms)"
            " VALUES (?,?,?,?,?,?,?,?,?,?,?,?)",
            (time.time(), project_id, task, provider, model, input_tokens, output_tokens,
             cached_tokens, cost_usd, int(ok), error[:500], duration_ms),
        )
        conn.commit()
        return int(cur.lastrowid or 0)


def put_snapshot(channel: str, account_id: str, nickname: str, available: float,
                 used_total: float | None = None, total_amt: float | None = None,
                 pkg_count: int | None = None) -> None:
    """记一条快照。`used_total=None` 存成 -1 = "这次没读到累计已用"，
    结算时会被当作没有基线（而不是当成真的 0，那会算出一个巨大的假消耗）。

    `total_amt` / `pkg_count` 是给界面「先显示上次的数字」用的。
    传 None 表示**这个调用方不知道总量**（比如差分结算只关心 remaining），
    这时保留库里已有的值，而不是拿 available 冒名顶替 ——
    否则一次结算就能把「总额 1100 / 可用 640」写成「总额 640」。
    """
    used_value = -1.0 if used_total is None else float(used_total)
    conn = connect()
    with _lock:
        prev = conn.execute(
            "SELECT total_amt, pkg_count FROM credit_snapshot"
            " WHERE channel=? AND account_id=?",
            (channel, account_id),
        ).fetchone()
        prev_total = float(prev["total_amt"]) if prev else 0.0
        prev_pkgs = int(prev["pkg_count"]) if prev else 0
        total_value = float(total_amt) if total_amt is not None else (prev_total or float(available))
        pkg_value = int(pkg_count) if pkg_count is not None else prev_pkgs
        conn.execute(
            "INSERT INTO credit_snapshot (channel, account_id, nickname, available,"
            " used_total, total_amt, pkg_count, ts) VALUES (?,?,?,?,?,?,?,?)"
            " ON CONFLICT(channel, account_id) DO UPDATE SET"
            "  nickname=excluded.nickname, available=excluded.available,"
            "  used_total=excluded.used_total, total_amt=excluded.total_amt,"
            "  pkg_count=excluded.pkg_count, ts=excluded.ts",
            (channel, account_id, nickname, float(available), used_value,
             total_value, pkg_value, time.time()),
        )
        conn.commit()


def get_snapshot(channel: str, account_id: str) -> dict[str, Any] | None:
    conn = connect()
    with _lock:
        row = conn.execute(
            "SELECT channel, account_id, nickname, available, used_total,"
            " total_amt, pkg_count, ts FROM credit_snapshot"
            " WHERE channel=? AND account_id=?",
            (channel, account_id),
        ).fetchone()
    return dict(row) if row else None


def snapshots_for(channel: str) -> dict[str, dict[str, Any]]:
    """某渠道全部账号的快照，一次查完（界面一屏要 N 个账号，别 N 次查询）。"""
    conn = connect()
    with _lock:
        rows = conn.execute(
            "SELECT channel, account_id, nickname, available, used_total,"
            " total_amt, pkg_count, ts FROM credit_snapshot WHERE channel=?",
            (channel,),
        ).fetchall()
    return {str(r["account_id"]): dict(r) for r in rows}


def put_ledger(*, run_id: int, channel: str, account_id: str, nickname: str,
               provider: str, model: str, task: str, project_id: str,
               before_amt: float, after_amt: float, used: float | None = None) -> None:
    """记一条账单。`used` 可显式给（用 used 累加差的精确值），
    不给就退回 before − after（余额差分的估算）。"""
    amount = round(float(used), 4) if used is not None else round(
        float(before_amt) - float(after_amt), 4)
    conn = connect()
    with _lock:
        conn.execute(
            "INSERT INTO credit_ledger (ts, run_id, channel, account_id, nickname, provider,"
            " model, task, project_id, before_amt, after_amt, used)"
            " VALUES (?,?,?,?,?,?,?,?,?,?,?,?)",
            (time.time(), int(run_id), channel, account_id, nickname, provider, model,
             task, project_id, float(before_amt), float(after_amt), amount),
        )
        conn.commit()


def run_credits(run_id: int) -> dict[str, Any] | None:
    conn = connect()
    with _lock:
        row = conn.execute(
            "SELECT channel, account_id, nickname, before_amt, after_amt, used, ts"
            " FROM credit_ledger WHERE run_id=? ORDER BY id DESC LIMIT 1",
            (int(run_id),),
        ).fetchone()
    return dict(row) if row else None


def credit_ledger(channel: str = "", account_id: str = "", limit: int = 20,
                  include_pool: bool = True) -> dict[str, Any]:
    """某账号（或整渠道）的账单，附合计。

    `include_pool`：走 JetHub 网关时宿主内部选号，我们只能把这一轮记在
    `account_id='*'`（渠道汇总）下。查单个账号时默认把这类行也带上，
    否则账号卡下面的「账单」永远是空的 —— 而积分明明花了。
    """
    where, args = [], []
    if channel:
        where.append("channel=?")
        args.append(channel)
    if account_id:
        if include_pool:
            where.append("(account_id=? OR account_id='*')")
        else:
            where.append("account_id=?")
        args.append(account_id)
    clause = f"WHERE {' AND '.join(where)}" if where else ""
    conn = connect()
    with _lock:
        rows = conn.execute(
            f"SELECT ts, run_id, channel, account_id, nickname, provider, model, task,"
            f" project_id, before_amt, after_amt, used FROM credit_ledger {clause}"
            f" ORDER BY ts DESC LIMIT ?",
            (*args, max(1, min(200, int(limit)))),
        ).fetchall()
        total = conn.execute(
            f"SELECT COALESCE(SUM(used),0) AS s, COUNT(*) AS n FROM credit_ledger {clause}",
            args,
        ).fetchone()
    return {
        "entries": [dict(r) for r in rows],
        "total_used": round(float(total["s"]), 2) if total else 0.0,
        "count": int(total["n"]) if total else 0,
    }


def usage_summary(days: int = 0, project_id: str = "") -> dict[str, Any]:
    """用量汇总。days=0 表示全部历史；project_id 非空则只统计这本书。"""
    conn = connect()
    where: list[str] = []
    args: list[Any] = []
    if days and days > 0:
        where.append("ts >= ?")
        args.append(time.time() - days * 86400)
    if project_id:
        where.append("project_id = ?")
        args.append(project_id)
    clause = (" WHERE " + " AND ".join(where)) if where else ""
    with _lock:
        rows = conn.execute(
            "SELECT provider, model, COUNT(*) AS calls, SUM(input_tokens) AS inp,"
            " SUM(output_tokens) AS outp, COALESCE(SUM(cached_tokens),0) AS cached,"
            " SUM(cost_usd) AS cost"
            " FROM llm_runs" + clause +
            " GROUP BY provider, model"
            " ORDER BY (SUM(input_tokens) + SUM(output_tokens)) DESC", args,
        ).fetchall()
        total = conn.execute(
            "SELECT COUNT(*) AS calls, COALESCE(SUM(cost_usd),0) AS cost,"
            " COALESCE(SUM(input_tokens),0) AS inp, COALESCE(SUM(output_tokens),0) AS outp,"
            " COALESCE(SUM(cached_tokens),0) AS cached"
            " FROM llm_runs" + clause, args,
        ).fetchone()
    return {
        "days": days,
        "project_id": project_id,
        "total": dict(total) if total else {},
        "by_model": [dict(r) for r in rows],
    }


def recent_runs(limit: int = 50, days: int = 7) -> list[dict[str, Any]]:
    """最近若干次请求明细，给界面上的「请求日志」用。"""
    conn = connect()
    since = time.time() - days * 86400
    with _lock:
        rows = conn.execute(
            "SELECT id, ts, project_id, task, provider, model, input_tokens, output_tokens,"
            " cached_tokens, cost_usd, ok, error, duration_ms"
            " FROM llm_runs WHERE ts >= ? ORDER BY id DESC LIMIT ?",
            (since, max(1, min(limit, 500))),
        ).fetchall()
    return [dict(r) for r in rows]


def set_run_state(run_id: str, *, kind: str = "", status: str = "", payload: str = "") -> None:
    conn = connect()
    with _lock:
        conn.execute(
            "INSERT INTO run_state (run_id, kind, status, payload, updated_at)"
            " VALUES (?,?,?,?,?)"
            " ON CONFLICT(run_id) DO UPDATE SET"
            "  status=excluded.status, payload=excluded.payload, updated_at=excluded.updated_at",
            (run_id, kind, status, payload, time.time()),
        )
        conn.commit()


def get_run_state(run_id: str) -> dict[str, Any] | None:
    conn = connect()
    with _lock:
        row = conn.execute("SELECT * FROM run_state WHERE run_id = ?", (run_id,)).fetchone()
    return dict(row) if row else None
