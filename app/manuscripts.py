"""Project manuscript exchange shared by local MCP clients and the desktop desk."""
import hashlib
import os
import re
import subprocess
import sys
import tempfile
import time
from contextlib import closing
from pathlib import Path

from desk import (BOXES, DEFAULT_ROUTES, MAX_BYTES, NAMES, Desk, DeskBusy,
                  enqueue, inside, open_queue, prepare, read_text)
from providers import ROUTES


def preference(key):
    defaults = Path("/usr/bin/defaults")
    if defaults.exists():
        result = subprocess.run([str(defaults), "read", "local.novel.manuscriptdesk", key],
                                capture_output=True, text=True, timeout=5)
        if result.returncode == 0:
            return result.stdout.strip()
    return ""


def route_for(kind):
    route = preference(kind)
    if route and route not in ROUTES[kind]:
        raise ValueError("书房模型通道无效，请核对应用设置。")
    return route or DEFAULT_ROUTES[kind]


def name_part(value):
    value = value.strip()
    if (not value or value.startswith(".") or len(value.encode()) > 120
            or re.search(r"[/\\:\x00-\x1f\x7f]", value)):
        raise ValueError("请输入有效书名或章节名，每项最多 120 个 UTF-8 字节。")
    return value


def publish_input(folder, chapter, body):
    data = body.encode()
    if len(data) > MAX_BYTES:
        raise ValueError("本次交稿超过 1 MB，请按章节拆分。")
    digest = hashlib.sha256(data).hexdigest()
    dest = inside(folder, folder/(chapter + "·" + digest[:24] + ".md"))
    # Publish a complete immutable version. A simultaneous identical submit wins safely.
    with tempfile.NamedTemporaryFile(dir=folder, prefix=".交稿-") as tmp:
        tmp.write(data)
        tmp.flush()
        try:
            os.link(tmp.name, dest)
        except FileExistsError:
            if read_text(dest, MAX_BYTES) != body:
                raise ValueError("同版本的本地交稿文件已被修改，请核对书房。")
    return dest


def summary(row):
    return {"ticket": row["id"], "kind": row["kind"], "source": row["rel"],
            "route": row["route"], "status": row["status"], "message": row["message"]}


class Shelf:
    def __init__(self, root):
        self.root = root.resolve()
        self.children = {}

    def submit(self, kind, book, chapter, manuscript, question="", context="", context_tickets=None, route=None):
        book, chapter = name_part(book), name_part(chapter)
        if not manuscript.strip():
            raise ValueError("稿件为空。")
        if route is not None:
            if route not in ROUTES[kind]:
                raise ValueError(f"通道 {route} 不适用于当前任务。")
            chosen_route = route
            publish_chapter = name_part(f"{chapter}·{route}")
        else:
            chosen_route = route_for(kind)
            publish_chapter = chapter
        context_blocks = []
        if context_tickets:
            for ticket in dict.fromkeys(context_tickets):
                ref = self.read_chapter(ticket)
                if not ref["source"].startswith(book + "/"):
                    raise ValueError(f"归档编号 {ticket} 不属于《{book}》，不能跨书引用。")
                context_blocks.append(f"【引用归档 #{ticket} · {ref['source']}】\n{ref['manuscript']}")
        if context.strip():
            context_blocks.append(context)
        merged_context = "\n\n".join(context_blocks)
        parts = [title + "\n" + value for title, value in
                 [("【审读重点】", question), ("【前文材料】", merged_context), ("【本章正文】", manuscript)]
                 if value.strip()]
        # File-drop syntax for attaching local files is never interpreted from inline text.
        body = re.sub(r"(?m)^( *)参考文件(?=[：:])", r" \1参考文件", "\n\n".join(parts))
        folder = inside(self.root, self.root/BOXES[kind]/book)
        folder.mkdir(parents=True, exist_ok=True)
        dest = publish_input(folder, publish_chapter, body)
        rel = str(dest.relative_to(self.root/BOXES[kind]))
        digest, _ = prepare(self.root, kind, rel)
        with closing(open_queue(self.root)) as db:
            enqueue(db, kind, rel, digest, chosen_route)
            row = db.execute("SELECT * FROM jobs WHERE kind=? AND rel=? AND digest=?",
                             (kind, rel, digest)).fetchone()
        return self.result(row["id"])

    def wake(self, ticket):
        self.children = {k: p for k, p in self.children.items() if p.poll() is None}
        if ticket not in self.children:
            self.children[ticket] = subprocess.Popen(
                [sys.executable, "-B", str(Path(__file__).resolve()), str(self.root), str(ticket)],
                stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                start_new_session=True)

    def result(self, ticket, wait_seconds=0):
        deadline = time.monotonic() + wait_seconds
        with closing(open_queue(self.root)) as db:
            row = job(db, ticket)
            if row["status"] in ("queued", "running"):
                self.wake(ticket)
            while row["status"] in ("queued", "running") and time.monotonic() < deadline:
                time.sleep(min(0.3, max(0, deadline - time.monotonic())))
                row = job(db, ticket)
        output = summary(row)
        if row["status"] == "done":
            base = inside(self.root, self.root/"回信"/NAMES[row["kind"]])
            output["reply"] = read_text(inside(base, self.root/row["result"]), 4 * MAX_BYTES)
        return output

    def retry(self, ticket):
        with closing(open_queue(self.root)) as db:
            row = job(db, ticket)
            if row["status"] == "failed":
                digest, _ = prepare(self.root, row["kind"], row["rel"])
                if digest != row["digest"]:
                    raise ValueError("稿件已变更，请提交当前版本。")
                with db:
                    db.execute("UPDATE jobs SET status='queued',route=?,message='' WHERE id=? AND status='failed'",
                               (route_for(row["kind"]), ticket))
        return self.result(ticket)

    def read_chapter(self, ticket):
        with closing(open_queue(self.root)) as db:
            row = job(db, ticket)
        if row["kind"] != "archive":
            raise ValueError("此编号属于审稿任务，请选择定稿归档的编号。")
        base = inside(self.root, self.root/BOXES["archive"])
        body = read_text(inside(base, base/row["rel"]), MAX_BYTES)
        digest, _ = prepare(self.root, "archive", row["rel"], body)
        if digest != row["digest"]:
            raise ValueError("此编号对应的原文件已变更，请查询本章最新归档。")
        version = hashlib.sha256(body.encode()).hexdigest()[:24]
        if Path(row["rel"]).stem.endswith("·" + version) and body.startswith("【本章正文】\n"):
            body = re.sub(r"(?m)^ ( *)参考文件(?=[：:])", r"\1参考文件", body.removeprefix("【本章正文】\n"))
        return dict(summary(row), manuscript=body)

    def list_chapters(self, book, kind, before, limit, chapter=None):
        prefix = name_part(book) + "/" + (name_part(chapter) if chapter else "")
        filters = ["substr(rel,1,?)=?"]
        args = [len(prefix), prefix]
        if kind:
            filters.append("kind=?")
            args.append(kind)
        if before:
            filters.append("id<?")
            args.append(before)
        with closing(open_queue(self.root)) as db:
            rows = db.execute("SELECT * FROM jobs WHERE " + " AND ".join(filters) +
                              " ORDER BY id DESC LIMIT ?", [*args, limit])
            return [summary(row) for row in rows]

    def search_book(self, book, query, scope="all", limit=10):
        prefix = name_part(book) + "/"
        needle = query.strip()
        if not needle:
            raise ValueError("请输入检索关键词。")
        hits = []
        with closing(open_queue(self.root)) as db:
            rows = db.execute("SELECT * FROM jobs WHERE kind='archive' AND substr(rel,1,?)=? ORDER BY id DESC",
                              (len(prefix), prefix)).fetchall()
        reply_base = inside(self.root, self.root/"回信"/NAMES["archive"])
        for row in rows:
            if len(hits) >= limit:
                break
            if scope in ("archive", "all"):
                try:
                    chapter_text = self.read_chapter(row["id"])["manuscript"]
                except (OSError, ValueError):
                    chapter_text = ""
                snippets = find_snippets(chapter_text, needle)
                if snippets:
                    hits.append({"ticket": row["id"], "source": row["rel"],
                                 "hit_in": "manuscript", "snippets": snippets})
                    if len(hits) >= limit:
                        break
            if scope in ("reply", "all") and row["status"] == "done" and row["result"]:
                try:
                    reply_text = read_text(inside(reply_base, self.root/row["result"]), 4 * MAX_BYTES)
                except (OSError, ValueError):
                    reply_text = ""
                snippets = find_snippets(reply_text, needle)
                if snippets:
                    hits.append({"ticket": row["id"], "source": row["rel"],
                                 "hit_in": "archive_reply", "snippets": snippets})
        return hits


def find_snippets(text, needle, max_snippets=2, radius=60):
    if not text:
        return []
    lower_text = text.casefold()
    lower_needle = needle.casefold()
    snippets = []
    pos = 0
    while len(snippets) < max_snippets:
        idx = lower_text.find(lower_needle, pos)
        if idx == -1:
            break
        start = max(0, idx - radius)
        end = min(len(text), idx + len(needle) + radius)
        snippet = text[start:end].replace("\n", " ").strip()
        if start > 0:
            snippet = "…" + snippet
        if end < len(text):
            snippet = snippet + "…"
        snippets.append(snippet)
        pos = end
    return snippets


def job(db, ticket):
    row = db.execute("SELECT * FROM jobs WHERE id=?", (ticket,)).fetchone()
    if row is None:
        raise ValueError("此书房没有这个任务编号。")
    return row


def worker(root, ticket):
    # A GUI may already own the queue, or another detached job may be finishing.
    # Check the ticket after each lost race so requests survive a closing client.
    with closing(open_queue(root)) as db:
        while job(db, ticket)["status"] in ("queued", "running"):
            try:
                desk = Desk(root, DEFAULT_ROUTES.copy(), owner="mcp")
            except DeskBusy:
                time.sleep(0.7)
                continue
            try:
                desk.run_next(ticket=ticket)
                desk.finish_current()
            finally:
                desk.pool.shutdown()
                desk.db.close()
                desk.lock.close()
            return


if __name__ == "__main__":
    worker(Path(sys.argv[1]).resolve(), int(sys.argv[2]))
