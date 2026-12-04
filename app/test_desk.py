"""Regression checks for versioned handoffs, retry routing and API responses."""
import io
import json
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

import desk
import providers


class ManuscriptTest(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.root = Path(self.temp.name).resolve()
        self.desk = desk.Desk(self.root, {"review":"codex", "archive":"harness"})

    def tearDown(self):
        self.desk.pool.shutdown()
        self.desk.db.close()
        self.desk.lock.close()
        self.temp.cleanup()

    def scan(self):
        self.desk.scan()
        self.desk.scan()

    def process(self):
        self.desk.run_next()
        future = self.desk.future
        if future:
            try:
                future.result(timeout=3)
            except ValueError:
                pass
            self.desk.run_next(start=False)

    def rows(self):
        return list(self.desk.db.execute("select * from jobs order by id"))

    def test_versions_and_reference_material(self):
        req = self.root/"送审"/"第二章.md"
        ref = self.root/"资料"/"前文.md"
        ref.write_text("姐姐拿着票。")
        req.write_text("参考文件：资料/前文.md\n检查失约。")
        self.scan()
        with patch("desk.dispatch", return_value="编辑回信") as call:
            self.process()
            route, prompt, _ = call.call_args.args
            self.assertEqual(route, "codex")
            self.assertIn("姐姐拿着票。", prompt)
            self.assertEqual(self.rows()[0]["status"], "done")
            first = self.root/self.rows()[0]["result"]
            self.assertIn("编辑回信", first.read_text())
            self.scan()
            self.assertEqual(len(self.rows()), 1)
            req.write_text("检查谁失约。")
            self.scan()
            self.process()
            self.assertEqual(len(self.rows()), 2)
            self.assertNotEqual(self.rows()[0]["result"],self.rows()[1]["result"])
            self.assertTrue(first.exists())

    def test_missing_key_has_no_implicit_fallback(self):
        (self.root/"定稿归档"/"第一章.txt").write_text("船票。")
        self.scan()
        with patch("desk.dispatch", side_effect=ValueError("缺少 Key")) as call:
            self.process()
            row = self.rows()[0]
            self.assertEqual(row["status"], "failed")
            self.assertEqual(call.call_count, 1)
            self.assertEqual(call.call_args.args[0], "harness")
            self.desk.command({"op":"settings","routes":{"review":"codex","archive":"deepseek"}})
            self.desk.run_next()
            self.assertEqual(call.call_count, 1)
            self.desk.command({"op":"retry","id":row["id"]})
            call.side_effect = None
            call.return_value = "档案回信"
            self.process()
            self.assertEqual(call.call_args.args[0], "deepseek")
            self.assertEqual(self.rows()[0]["status"], "done")

    def test_missing_reference_can_be_repaired_before_retry(self):
        (self.root/"送审"/"第三章.txt").write_text("参考文件：资料/旧章.md\n请核查")
        self.scan()
        self.assertEqual(self.rows()[0]["status"], "failed")
        (self.root/"资料"/"旧章.md").write_text("旧章正文。")
        self.desk.command({"op":"retry","id":self.rows()[0]["id"]})
        self.scan()
        self.assertEqual([r["status"] for r in self.rows()], ["outdated","queued"])

    def test_stale_and_invalid_requests_do_not_dispatch(self):
        req = self.root/"送审"/"章节.md"
        req.write_text("旧版")
        self.scan()
        req.write_text("新版")
        with patch("desk.dispatch") as call:
            self.process()
            self.assertEqual(self.rows()[0]["status"], "outdated")
            req.write_text("参考文件：资料/../../其他书稿.md")
            self.scan()
            self.process()
            self.assertEqual(self.rows()[-1]["status"], "failed")
            call.assert_not_called()

    def test_api_routes_use_only_selected_service(self):
        for route, fixture, host in [
            ("openai", {"status":"completed","output":[{"content":[{"type":"output_text","text":"回信"}]}]}, "api.openai.com"),
            ("deepseek", {"choices":[{"finish_reason":"stop","message":{"content":"回信"}}]}, "api.deepseek.com"),
            ("qwen", {"choices":[{"finish_reason":"stop","message":{"content":"回信"}}]}, "dashscope.aliyuncs.com"),
            ("glm", {"choices":[{"finish_reason":"stop","message":{"content":"回信"}}]}, "open.bigmodel.cn"),
        ]:
            with self.subTest(route=route), patch("urllib.request.urlopen", return_value=io.BytesIO(json.dumps(fixture).encode())) as send:
                self.assertEqual(providers.dispatch(route, "稿件", {route:"fixture"}), "回信")
                self.assertEqual(send.call_args.args[0].host, host)

    def test_custom_openai_compatible_route(self):
        fixture = {"choices":[{"finish_reason":"stop","message":{"content":"自定义回信"}}]}
        with patch.dict("os.environ", {"CUSTOM_BASE_URL": "https://custom.example.com/v1", "CUSTOM_MODEL": "custom-novel"}, clear=False):
            with patch("urllib.request.urlopen", return_value=io.BytesIO(json.dumps(fixture).encode())) as send:
                self.assertEqual(providers.dispatch("custom", "稿件", {}), "自定义回信")
                req = send.call_args.args[0]
                self.assertEqual(req.full_url, "https://custom.example.com/v1/chat/completions")
                self.assertEqual(json.loads(req.data)["model"], "custom-novel")

    def test_file_header_route_override(self):
        req = self.root/"送审"/"第七章·deepseek.md"
        req.write_text("指定通道：deepseek\n请压测本章规则漏洞。")
        self.scan()
        with patch("desk.dispatch", return_value="规则无漏洞") as call:
            self.process()
            route, prompt, _ = call.call_args.args
            self.assertEqual(route, "deepseek")
            self.assertNotIn("指定通道：deepseek", prompt)
            self.assertIn("请压测本章规则漏洞。", prompt)
            self.assertEqual(self.rows()[0]["status"], "done")
        bad = self.root/"送审"/"无效通道.md"
        bad.write_text("指定通道：nonexistent\n正文")
        self.scan()
        self.assertEqual(self.rows()[-1]["status"], "failed")
        self.assertIn("不支持的指定通道", self.rows()[-1]["message"])


if __name__ == "__main__":
    unittest.main()
