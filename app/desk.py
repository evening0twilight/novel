"""One local worker per bookshelf. GUI commands and status events use JSON lines."""
import fcntl
import hashlib
import json
import queue
import re
import sqlite3
import sys
import threading
import time
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

from providers import LABELS, ROUTES, codex_login, dispatch, executable, test_api_key

BOXES = {"review": "送审", "archive": "定稿归档"}
NAMES = {"review": "审稿意见", "archive": "人物与伏笔"}
PROMPTS = {
    "review": "你是本书的剧情编辑。按稿件中的审读重点检查人物动机、知情范围、物件与时间连续性及既有承诺。若有多处问题，按「硬伤/连续性」「人物知情边界」「可选建议」分组，逐条给出原句、判断和可行的局部修改；若作者只问单一问题则直接作答。资料不足请明确，保留有意的留白，无需重写正文。",
    "archive": "你是本书的档案编辑。只从提交的定稿提取事实，区分已知、误解、意图和实际行动。输出人物状态、关系变化、未了事项及对应章号和原句。没有依据的事情留空。"
}
GUIDE = """# Gemini 书稿交接

在 Mac 版 Gemini 的「任务」中连接本文件所在文件夹。每本书在下列目录里使用相同书名。

- 需要 GPT 审稿时，保存为 `送审/书名/第038章.md`。可以在文件开头写明具体想问的问题。
- 只有作者确认定稿后，才将正文存为 `定稿归档/书名/第038章.md`，由 DeepSeek 整理。
- 可把前文章节放到 `资料/书名/`，在请求中单独写一行 `参考文件：资料/书名/第005章.md`。也可以引用此前的回信。
- 审稿意见在 `回信/审稿意见/书名/`，人物档案在 `回信/人物与伏笔/书名/`。文件名末尾标注送稿版本，修改请求会产生新版本。
- 读取回信后由 Neon 修改正文。需要等待回信时先告诉作者，下一轮再读。

书稿协作应用打开期间自动收稿，只发送送审或定稿归档目录的稿件及其明确列出的参考文件。
"""
MAX_BYTES = 1_000_000
DEFAULT_ROUTES = {"review": "codex", "archive": "harness"}


def emit(event, **data):
    print(json.dumps(dict(event=event, **data), ensure_ascii=False), flush=True)


def inside(root, path):
    resolved = path.resolve()
    if root != resolved and root not in resolved.parents:
        raise ValueError("文件路径超出书房。")
    if resolved != path.absolute():
        raise ValueError("交稿和回信路径不能包含符号链接。")
    return resolved


def read_text(path, limit):
    with path.open("rb") as f:
        data = f.read(limit + 1)
    if len(data) > limit:
        raise ValueError("本次稿件和参考资料超过 1 MB，请按章节拆分。")
    return data.decode("utf-8-sig")


ROUTE_DIRECTIVE = re.compile(r"^指定通道[：:]\s*([a-zA-Z0-9_-]+)\s*$", re.M)


def extract_route(body, kind):
    match = ROUTE_DIRECTIVE.search(body)
    if not match:
        return None, body
    chosen = match.group(1).strip().lower()
    if chosen not in ROUTES[kind]:
        raise ValueError(f"不支持的指定通道：{chosen}（可选：{', '.join(ROUTES[kind])}）。")
    cleaned = ROUTE_DIRECTIVE.sub("", body).lstrip("\r\n")
    return chosen, cleaned


def prepare(root, kind, rel, body=None):
    base = root / BOXES[kind]
    source = inside(base, base/rel)
    if body is None:
        body = read_text(source, MAX_BYTES)
    if not body.strip():
        raise ValueError("稿件为空。")
    chosen_route, cleaned_body = extract_route(body, kind)
    if not cleaned_body.strip():
        raise ValueError("稿件为空。")
    materials = [f"【稿件 {rel}】\n{cleaned_body}"]
    remaining = MAX_BYTES - len(cleaned_body.encode())
    for ref in dict.fromkeys(re.findall(r"^参考文件[：:]\s*([^\n]+)$", cleaned_body, re.M)):
        ref = Path(ref.strip())
        if not ref.parts or ref.parts[0] not in ("资料", "回信") or ".." in ref.parts or ref.suffix.lower() not in (".md", ".txt"):
            raise ValueError("参考文件须是书房内资料或回信目录下的 Markdown 或 TXT。")
        contents = read_text(inside(root, root/ref), remaining)
        remaining -= len(contents.encode())
        materials.append(f"【参考文件 {ref}】\n{contents}")
    text = "\n\n".join(materials)
    prompt = (PROMPTS[kind] + "\n请仅据下方提供的资料用中文回复，不调用外部工具。\n\n" + text)
    digest_seed = (chosen_route or "") + "\n" + prompt if chosen_route else prompt
    return hashlib.sha256(digest_seed.encode()).hexdigest(), prompt


def open_queue(root):
    state = inside(root, root/".书稿协作")
    state.mkdir(parents=True, exist_ok=True)
    db = sqlite3.connect(inside(root, state/"jobs.sqlite"), timeout=10)
    db.row_factory = sqlite3.Row
    db.execute("""CREATE TABLE IF NOT EXISTS jobs(
        id INTEGER PRIMARY KEY, kind TEXT, rel TEXT, digest TEXT, route TEXT, status TEXT,
        message TEXT DEFAULT '', result TEXT DEFAULT '', created REAL,
        UNIQUE(kind,rel,digest))""")
    return db


def enqueue(db, kind, rel, digest, route, status="queued", message=""):
    with db:
        return db.execute("""INSERT OR IGNORE INTO jobs
            (kind,rel,digest,route,status,message,created) VALUES(?,?,?,?,?,?,?)""",
            (kind, str(rel), digest, route, status, message, time.time())).rowcount


class DeskBusy(ValueError):
    def __init__(self, owner):
        super().__init__("此书房已有运行中的后台。")
        self.owner = owner


class Desk:
    def __init__(self, root, route, owner="gui"):
        self.root = root.resolve()
        self.route = route
        self.keys = {}
        self.files = {}
        self.future = None
        self.job_id = None
        self.pool = ThreadPoolExecutor(max_workers=1)
        self.root.mkdir(parents=True, exist_ok=True)
        state = inside(self.root, self.root/".书稿协作")
        state.mkdir(exist_ok=True)
        self.lock = inside(self.root, state/"lock").open("a+")
        try:
            fcntl.flock(self.lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            self.lock.seek(0)
            holder = self.lock.read()
            self.lock.close()
            raise DeskBusy(holder)
        self.lock.seek(0)
        self.lock.truncate()
        self.lock.write(owner)
        self.lock.flush()
        for folder in (*BOXES.values(), "资料", "回信"):
            inside(self.root, self.root/folder).mkdir(exist_ok=True)
        guide = inside(self.root, self.root/"Gemini 交稿说明.md")
        if not guide.exists():
            guide.write_text(GUIDE, encoding="utf-8")
        self.db = open_queue(self.root)
        self.db.execute("UPDATE jobs SET status='failed',message='上次运行中断，请核对后重试。' WHERE status='running'")
        self.db.commit()
        self.dirty = True

    def update(self, sql, args):
        self.db.execute(sql, args)
        self.db.commit()
        self.dirty = True

    def scan(self):
        for kind, folder in BOXES.items():
            base = self.root/folder
            for path in base.rglob("*"):
                rel = path.relative_to(base)
                if any(part.startswith(".") for part in rel.parts) or path.suffix.lower() not in (".md", ".txt"):
                    continue
                try:
                    inside(self.root, path)
                    if not path.is_file():
                        continue
                    stat = path.stat()
                    marker = (stat.st_size, stat.st_mtime_ns, stat.st_ino)
                    previous = self.files.get(path)
                    if previous == (marker, True):
                        continue
                    if previous != (marker, False):
                        self.files[path] = (marker, False)
                        continue
                    chosen_route = self.route[kind]
                    try:
                        raw_body = read_text(path, MAX_BYTES)
                        explicit_route, _ = extract_route(raw_body, kind)
                        if explicit_route:
                            chosen_route = explicit_route
                        digest, _ = prepare(self.root, kind, str(rel), raw_body)
                        status, message = "queued", ""
                    except (OSError, UnicodeError, ValueError) as error:
                        digest = "invalid-" + str(stat.st_mtime_ns)
                        status, message = "failed", safe_error(error)
                    if enqueue(self.db, kind, rel, digest, chosen_route, status, message):
                        self.dirty = True
                    self.files[path] = (marker, True)
                except (OSError, ValueError):
                    continue

    def run_next(self, start=True, ticket=None):
        if self.future is not None:
            if not self.future.done():
                return
            row = self.db.execute("SELECT * FROM jobs WHERE id=?", (self.job_id,)).fetchone()
            try:
                reply = self.future.result()
                rel = Path(row["rel"])
                dest = self.root/"回信"/NAMES[row["kind"]]/rel.parent/(rel.name+"."+row["digest"][:12]+".md")
                inside(self.root, dest)
                dest.parent.mkdir(parents=True, exist_ok=True)
                temp = dest.with_suffix(".tmp")
                inside(self.root, temp)
                temp.write_text(f"# {NAMES[row['kind']]} · {rel.stem}\n\n"
                                f"来源：{BOXES[row['kind']]}/{rel}　通道：{LABELS[row['route']]}　"
                                f"版本：{row['digest'][:12]}\n\n{reply}\n", encoding="utf-8")
                temp.replace(dest)
                self.update("UPDATE jobs SET status='done', result=?,message='' WHERE id=?",
                            (str(dest.relative_to(self.root)), row["id"]))
            except Exception as error:
                self.update("UPDATE jobs SET status='failed',message=? WHERE id=?", (safe_error(error), row["id"]))
            self.future = None
        if not start:
            return
        if ticket is None:
            row = self.db.execute("SELECT * FROM jobs WHERE status='queued' ORDER BY id LIMIT 1").fetchone()
        else:
            row = self.db.execute("SELECT * FROM jobs WHERE id=? AND status='queued'", (ticket,)).fetchone()
        if row is None:
            return
        try:
            digest, prompt = prepare(self.root, row["kind"], row["rel"])
            if digest != row["digest"]:
                self.update("UPDATE jobs SET status='outdated',message='稿件或参考资料已更新' WHERE id=?", (row["id"],))
                self.files.pop(self.root/BOXES[row["kind"]]/row["rel"], None)
                return
            self.update("UPDATE jobs SET status='running',message='' WHERE id=?", (row["id"],))
            self.job_id = row["id"]
            self.future = self.pool.submit(dispatch, row["route"], prompt, self.keys.copy())
        except Exception as error:
            self.update("UPDATE jobs SET status='failed',message=? WHERE id=?", (safe_error(error), row["id"]))

    def command(self, cmd):
        if cmd["op"] == "settings":
            routes = cmd["routes"]
            if any(routes.get(k) not in v for k,v in ROUTES.items()):
                raise ValueError("未知的模型通道。")
            self.route = routes.copy()
            self.keys = {k: str(cmd.get("keys", {}).get(k, "")).strip()
                         for k in ("openai", "deepseek", "qwen", "glm", "custom")}
        elif cmd["op"] == "retry":
            row = self.db.execute("SELECT * FROM jobs WHERE id=? AND status='failed'", (cmd["id"],)).fetchone()
            if row:
                digest, _ = prepare(self.root, row["kind"], row["rel"])
                if digest != row["digest"]:
                    self.update("UPDATE jobs SET status='outdated',message='已重新读取当前版本' WHERE id=?", (row["id"],))
                    self.files.pop(self.root/BOXES[row["kind"]]/row["rel"], None)
                else:
                    self.update("UPDATE jobs SET status='queued',route=?,message='' WHERE id=?",
                                (self.route[row["kind"]], row["id"]))
        elif cmd["op"] == "test_key":
            provider = str(cmd.get("provider", "")).strip()
            override = str(cmd.get("key", "")).strip()
            effective = override or self.keys.get(provider, "")
            def _probe():
                ok, msg = test_api_key(provider, effective)
                emit("test_key_result", provider=provider, ok=ok, message=msg)
            threading.Thread(target=_probe, daemon=True).start()
        else:
            raise ValueError("未知操作。")

    def finish_current(self):
        if self.future is not None:
            try:
                self.future.result()
            except Exception:
                pass  # run_next records the provider's error in the queue.
            self.run_next(start=False)

    def publish(self):
        if self.dirty:
            rows = self.db.execute("SELECT id,kind,rel,route,status,message,result,created FROM jobs ORDER BY id DESC LIMIT 300")
            emit("jobs", jobs=[dict(row) for row in rows])
            self.dirty = False


def safe_error(exc):
    if isinstance(exc, UnicodeError):
        return "请使用 UTF-8 编码保存稿件。"
    if isinstance(exc, FileNotFoundError):
        return "找不到稿件或引用的资料，请核对相对路径。"
    if isinstance(exc, ValueError):
        return str(exc)[:400]
    return f"任务未完成（{type(exc).__name__}）。请核对文件权限和模型设置。"


def main():
    root = Path(sys.argv[1])
    first = json.loads(sys.stdin.readline())
    while True:
        try:
            desk = Desk(root, DEFAULT_ROUTES.copy())
            break
        except DeskBusy as busy:
            if busy.owner != "mcp":
                raise
            time.sleep(0.5)
    desk.command(first)
    emit("ready", codex=codex_login(), harness=bool(executable("harness")))
    commands = queue.Queue()
    def read_commands():
        try:
            for line in sys.stdin:
                commands.put(json.loads(line))
        finally:
            commands.put(None)
    threading.Thread(target=read_commands, daemon=True).start()
    while True:
        desk.scan()
        desk.run_next()
        desk.publish()
        try:
            cmd = commands.get(timeout=1.1)
        except queue.Empty:
            continue
        if cmd is None:
            # Finish an in-flight request and save its reply before a normal shutdown.
            desk.finish_current()
            return
        try:
            desk.command(cmd)
        except Exception as error:
            emit("error", message=safe_error(error))


if __name__ == "__main__":
    try:
        main()
    except Exception as error:
        emit("fatal", message=safe_error(error))
        sys.exit(1)
