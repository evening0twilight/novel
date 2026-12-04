import json
import os
import subprocess
import tempfile
import unittest
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
from unittest.mock import patch

from desk import DEFAULT_ROUTES, Desk
from install_gemini_mcp import register
from manuscripts import Shelf
from mcp_server import PROJECT, Server


class NovelMCPTest(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name).resolve()
        self.shelf = Shelf(self.root)
        self.addCleanup(self.wait_workers)
        self.archive = {"book": "晚潮", "chapter": "第003章",
                        "manuscript": "姐姐把票藏在窗台。\n参考文件：纸条\n  参考文件: 手记\n"}

    def wait_workers(self):
        for child in self.shelf.children.values():
            child.wait(timeout=8)

    def test_isolated_headless_and_concurrent_resubmission(self):
        helper = self.root/"dsh"
        helper.write_text("#!/bin/sh\ncat >/dev/null\necho sent >> \"$TEST_SEND_LOG\"\necho 窗台有票。\n")
        helper.chmod(0o700)
        log = self.root/"dispatch.log"
        clients = [self.shelf, Shelf(self.root)]
        with patch.dict(os.environ, PATH=str(self.root) + ":" + os.environ["PATH"], TEST_SEND_LOG=str(log)), \
             patch("manuscripts.preference", return_value=""):
            with ThreadPoolExecutor(2) as pool:
                tasks = [pool.submit(client.submit, "archive", **self.archive) for client in clients]
                tickets = [task.result()["ticket"] for task in tasks]
            self.assertEqual(tickets[0], tickets[1])
            result = self.shelf.result(tickets[0], 6)
            self.assertEqual(result["status"], "done", result)
            self.assertIn("窗台有票", result["reply"])
            self.assertEqual(log.read_text().splitlines(), ["sent"])
            self.assertEqual(self.shelf.list_chapters("别的书", None, None, 1), [])
            self.assertEqual(self.shelf.list_chapters("晚潮", "archive", None, 1)[0]["ticket"], tickets[0])
            self.assertEqual(self.shelf.list_chapters("晚潮", "archive", None, 1, "第002章"), [])
            self.assertEqual(self.shelf.read_chapter(tickets[0])["manuscript"], self.archive["manuscript"])
            for child in clients[1].children.values():
                child.wait(timeout=8)

    def test_gui_owns_dispatch_and_inline_text_cannot_attach_files(self):
        gui = Desk(self.root, DEFAULT_ROUTES.copy())
        try:
            args = dict(self.archive, manuscript="参考文件：资料/秘密.md\n她把信收好了。")
            with patch("manuscripts.preference", return_value=""):
                row = self.shelf.submit("review", **args, question="谁看见了信？")
                gui.scan()
                gui.scan()
                with patch("desk.dispatch", return_value="只有她自己。") as model:
                    gui.run_next()
                    gui.future.result(timeout=2)
                    gui.run_next(start=False)
                    self.assertEqual(model.call_count, 1)
                    self.assertIn(" 参考文件：", model.call_args.args[1])
                    self.assertIn("只有她自己", self.shelf.result(row["ticket"])["reply"])
                    with self.assertRaisesRegex(ValueError, "审稿任务"):
                        self.shelf.read_chapter(row["ticket"])
            self.assertEqual(gui.db.execute("select count(*) from jobs").fetchone()[0], 1)
        finally:
            gui.pool.shutdown()
            gui.db.close()
            gui.lock.close()

    def test_failed_retry_only_once(self):
        gui = Desk(self.root, DEFAULT_ROUTES.copy())
        try:
            with patch("manuscripts.preference", return_value=""), patch("desk.dispatch", side_effect=ValueError("缺少凭据")) as call:
                row = self.shelf.submit("archive", **self.archive)
                gui.run_next()
                with self.assertRaisesRegex(ValueError, "缺少凭据"):
                    gui.future.result(timeout=2)
                gui.run_next(start=False)
                failure = self.shelf.submit("archive", **self.archive)
                self.assertEqual(failure["status"], "failed")
                self.assertEqual(failure["message"], "缺少凭据")
                self.shelf.retry(row["ticket"])
                call.side_effect = None
                call.return_value = "成功"
                gui.run_next()
                gui.future.result(timeout=2)
                gui.run_next(start=False)
                self.assertEqual(self.shelf.retry(row["ticket"])["status"], "done")
                self.assertEqual(call.call_count, 2)
        finally:
            gui.pool.shutdown()
            gui.db.close()
            gui.lock.close()

    def test_skill_boundaries_confirmation_and_protocol(self):
        s = Server(self.root)
        self.assertIn("chinese-novelist", s.call("list_skills", {}))
        for path in ("SKILL.md", "references/dialogue-writing.md"):
            self.assertTrue(s.call("read_skill", {"name": "chinese-novelist", "path": path}))
        for path in ("../SKILL.md", "/etc/passwd", "references/../../desk.md"):
            with self.assertRaises(ValueError):
                s.call("read_skill", {"name": "chinese-novelist", "path": path})
        with self.assertRaisesRegex(ValueError, "定稿"):
            s.call("archive_chapter", dict(self.archive, confirmed=False))
        with self.assertRaises(ValueError):
            s.call("archive_chapter", dict(self.archive, book="../", confirmed=True))
        with self.assertRaises(ValueError):
            s.call("get_result", {"ticket": True})
        messages = [{"id": 1, "method": "initialize", "params": {"protocolVersion": "2025-06-18"}},
                    {"method": "notifications/initialized"}, {"id": 2, "method": "tools/list"},
                    {"id": 3, "method": "tools/call", "params": {"name": "list_skills"}},
                    {"id": 4, "method": "tools/call", "params": {"name": "get_result", "arguments": {"ticket": 99}}}]
        lines = [json.dumps(dict(jsonrpc="2.0", **m)) for m in messages]
        output = subprocess.run([str(PROJECT/"app/mcp_server.py"), "--library", str(self.root)],
                                input="\n".join(lines) + "\n", capture_output=True, text=True, check=True)
        results = [json.loads(line)["result"] for line in output.stdout.splitlines()]
        self.assertEqual(results[0]["protocolVersion"], "2025-06-18")
        self.assertIn("review_chapter", [item["name"] for item in results[1]["tools"]])
        self.assertIn("chinese-novelist", results[2]["content"][0]["text"])
        self.assertTrue(results[3]["isError"])

    def test_registration_retains_clients_and_conflicts(self):
        config = self.root/"mcp_config.json"
        original = {"otherSetting": True, "mcpServers": {"existing": {"command": "/test"}}}
        config.write_text(json.dumps(original))
        command = PROJECT/"app/mcp_server.py"
        register(config, command)
        first = config.read_bytes()
        register(config, command)
        self.assertEqual(config.read_bytes(), first)
        loaded = json.loads(first)
        self.assertEqual(loaded["mcpServers"].pop("novel")["command"], str(command))
        self.assertEqual(original, loaded)
        with self.assertRaisesRegex(ValueError, "不同"):
            register(config, Path("/bin/ls"))

    def test_annotations_and_detailed_validation_errors(self):
        s = Server(self.root)
        s.respond({"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {}})
        tools = {t["name"]: t for t in s.respond({"jsonrpc": "2.0", "id": 2, "method": "tools/list"})["result"]["tools"]}
        for name in ("list_skills", "read_skill", "get_result", "list_chapters", "read_chapter", "search_book"):
            self.assertTrue(tools[name]["annotations"]["readOnlyHint"], name)
            self.assertFalse(tools[name]["annotations"]["destructiveHint"], name)
        for name in ("review_chapter", "archive_chapter", "retry_task"):
            self.assertTrue(tools[name]["annotations"]["readOnlyHint"], name)
            self.assertFalse(tools[name]["annotations"]["destructiveHint"], name)
            self.assertFalse(tools[name]["annotations"]["openWorldHint"], name)
        with self.assertRaisesRegex(ValueError, "缺少必填字段：manuscript.*未知字段：content"):
            s.call("review_chapter", {"book": "晚潮", "chapter": "第001章", "content": "正文", "question": "问题"})

    def test_context_tickets_and_search_book(self):
        gui = Desk(self.root, DEFAULT_ROUTES.copy())
        try:
            with patch("manuscripts.preference", return_value=""):
                arch1 = self.shelf.submit("archive", "晚潮", "第001章", "阿禾把蓝伞锁进铁皮柜，钥匙挂在颈上。")
                other = self.shelf.submit("archive", "别书", "第001章", "另一本书里也有一把蓝伞。")
                with patch("desk.dispatch", side_effect=["人物：阿禾；物件：蓝伞在铁皮柜中。", "别书档案。"]):
                    for _ in range(2):
                        gui.run_next()
                        gui.future.result(timeout=2)
                        gui.run_next(start=False)
                all_hits = self.shelf.search_book("晚潮", "蓝伞", "all", 10)
                self.assertEqual({h["hit_in"] for h in all_hits}, {"manuscript", "archive_reply"})
                self.assertTrue(all(h["ticket"] == arch1["ticket"] for h in all_hits))
                reply_hits = self.shelf.search_book("晚潮", "铁皮柜", "reply", 10)
                self.assertEqual(len(reply_hits), 1)
                self.assertEqual(reply_hits[0]["hit_in"], "archive_reply")
                with patch("desk.dispatch", return_value="物件连续性有矛盾。") as model:
                    rev = self.shelf.submit("review", "晚潮", "第002章", "弟弟在门外举着蓝伞。",
                                            question="检查蓝伞去向。", context="补充设定：只有一把蓝伞。",
                                            context_tickets=[arch1["ticket"]])
                    gui.run_next()
                    gui.future.result(timeout=2)
                    gui.run_next(start=False)
                    prompt = model.call_args.args[1]
                    self.assertIn(f"【引用归档 #{arch1['ticket']}", prompt)
                    self.assertIn("阿禾把蓝伞锁进铁皮柜", prompt)
                    self.assertIn("补充设定：只有一把蓝伞。", prompt)
                    self.assertIn("物件连续性有矛盾", self.shelf.result(rev["ticket"])["reply"])
                with self.assertRaisesRegex(ValueError, "不能跨书引用"):
                    self.shelf.submit("review", "晚潮", "第003章", "正文", question="问题",
                                      context_tickets=[other["ticket"]])
                with self.assertRaisesRegex(ValueError, "审稿任务"):
                    self.shelf.submit("review", "晚潮", "第003章", "正文", question="问题",
                                      context_tickets=[rev["ticket"]])
        finally:
            gui.pool.shutdown()
            gui.db.close()
            gui.lock.close()

    def test_story_planner_skill_and_multi_model_route_override(self):
        s = Server(self.root)
        skills = s.call("list_skills", {})
        self.assertIn("story-planner", skills)
        for path in ("SKILL.md", "references/premise-workshop.md", "references/constitution-and-style.md",
                     "references/outline-templates.md", "references/multi-model-council.md",
                     "references/genre-engines.md", "references/plot-structures.md"):
            self.assertTrue(s.call("read_skill", {"name": "story-planner", "path": path}))
        gui = Desk(self.root, DEFAULT_ROUTES.copy())
        try:
            with patch("manuscripts.preference", return_value=""):
                r1 = s.call("review_chapter", {"book": "晚潮", "chapter": "第一卷总纲", "manuscript": "大纲草稿。",
                                               "question": "审结构", "route": "codex"})
                r2 = s.call("review_chapter", {"book": "晚潮", "chapter": "第一卷总纲", "manuscript": "大纲草稿。",
                                               "question": "审结构", "route": "qwen"})
                self.assertNotEqual(r1["ticket"], r2["ticket"])
                self.assertEqual(r1["route"], "codex")
                self.assertEqual(r2["route"], "qwen")
        finally:
            gui.pool.shutdown()
            gui.db.close()
            gui.lock.close()
            for child in s.shelf.children.values():
                child.terminate()
                child.wait(timeout=5)
