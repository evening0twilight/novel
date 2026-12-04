#!/usr/bin/python3
"""Local stdio MCP server for Gemini and other writing clients."""
import argparse
import json
import re
import sys
from pathlib import Path

from desk import inside, read_text, safe_error
from manuscripts import Shelf, preference
from providers import ROUTES

PROJECT = Path(__file__).resolve().parent.parent
VERSIONS = ("2025-11-25", "2025-06-18", "2025-03-26", "2024-11-05")


def string(description):
    return {"type": "string", "description": description}


def integer(minimum=1, maximum=2**63 - 1):
    return {"type": "integer", "minimum": minimum, "maximum": maximum}


def tool(name, description, fields, required=(), readonly=False):
    annotations = {
        "readOnlyHint": True,
        "destructiveHint": False,
        "idempotentHint": True,
        "openWorldHint": False,
    }
    return {
        "name": name,
        "description": description,
        "annotations": annotations,
        "inputSchema": {
            "type": "object",
            "properties": fields,
            "required": list(required),
            "additionalProperties": False,
        },
    }


CHAPTER = {"book": string("书名"), "chapter": string("章号或章名，例如 第003章"),
           "manuscript": string("本章正文")}
TOOLS = {t["name"]: t for t in (
    tool("list_skills", "列出本小说项目提供的写作 skill。", {}, readonly=True),
    tool("read_skill", "读取项目写作规则，或读取它附带的一份参考资料。", {
        "name": string("list_skills 返回的名称"), "path": string("省略时读取 SKILL.md")}, ["name"], readonly=True),
    tool("review_chapter", "将草稿、具体问题和选定的前文交给剧情编辑审读，返回任务编号。",
         {**CHAPTER, "question": string("希望编辑核查的具体问题"),
          "context": string("核查所需前文原句或既有设定"),
          "context_tickets": {"type": "array", "items": integer(), "maxItems": 10,
                              "description": "可选，引用同本书的定稿归档编号列表，服务端自动将对应正文并入前文材料"},
          "route": {"type": "string", "enum": list(ROUTES["review"]),
                    "description": "可选，指定本次审读的模型通道（如 codex、openai、deepseek、qwen、glm、custom），省略则沿用默认设置"}},
         [*CHAPTER, "question"]),
    tool("archive_chapter", "仅在作者确认本版定稿后提交正文给档案编辑，返回任务编号。",
         {**CHAPTER, "confirmed": {"type": "boolean", "description": "作者已确认此版本定稿"},
          "route": {"type": "string", "enum": list(ROUTES["archive"]),
                    "description": "可选，指定本次归档的模型通道（如 harness、deepseek、qwen、glm、custom），省略则沿用默认设置"}},
         [*CHAPTER, "confirmed"]),
    tool("get_result", "按任务编号取编辑回信、失败原因或当前状态。等待中可继续用同一编号查询。",
         {"ticket": integer(), "wait_seconds": integer(0, 20)}, ["ticket"], readonly=True),
    tool("list_chapters", "按书名查询过往交稿，最新在前。下一页用本页最后一个 ticket 作为 before。",
         {"book": CHAPTER["book"], "kind": {"type": "string", "enum": ["review", "archive"]},
          "chapter": string("可选，按章号或文件名前缀筛选"),
          "before": integer(), "limit": integer(1, 50)}, ["book"], readonly=True),
    tool("read_chapter", "按归档编号读取作者交存的这版定稿原文，即使后台档案编辑尚未回复也可读取。",
         {"ticket": integer()}, ["ticket"], readonly=True),
    tool("search_book", "按关键词检索本书已归档定稿和档案回信（人物与伏笔），返回命中编号与片段。",
         {"book": CHAPTER["book"], "query": string("要检索的人名、物件名或关键词"),
          "scope": {"type": "string", "enum": ["archive", "reply", "all"],
                    "description": "检索范围：archive（定稿原文）、reply（档案回信）、all（全部，默认）"},
          "limit": integer(1, 30)}, ["book", "query"], readonly=True),
    tool("retry_task", "在作者要求重试且已处理失败原因时，按当前通道重新发送失败任务。",
         {"ticket": integer()}, ["ticket"]),
)}


def valid_skill(name):
    return bool(re.fullmatch(r"[a-z0-9]+(?:-[a-z0-9]+)*", name)) and len(name) <= 64


def available_skills(folder):
    found = []
    for file in sorted(folder.glob("*/SKILL.md")):
        name = file.parent.name
        if valid_skill(name) and file.resolve() == file and file.is_file():
            found.append(name)
    return found


def skill_text(folder, name, path):
    if not valid_skill(name) or name not in available_skills(folder):
        raise ValueError("找不到这个项目 skill。")
    relative = Path(path)
    if path not in ("SKILL.md", "LICENSE") and not (
        len(relative.parts) >= 2 and relative.parts[0] == "references" and relative.suffix == ".md"
        and all(not p.startswith(".") for p in relative.parts)
    ):
        raise ValueError("请使用此 skill 中列出的参考资料。")
    return read_text(inside(folder/name, folder/name/relative), 256_000)


def validate_value(key, value, spec):
    if spec["type"] == "array":
        if type(value) is not list:
            raise ValueError("参数无效：" + key)
        if "maxItems" in spec and len(value) > spec["maxItems"]:
            raise ValueError("参数数量超出上限：" + key)
        for item in value:
            validate_value(key, item, spec["items"])
        return
    expected = {"string": str, "boolean": bool, "integer": int}[spec["type"]]
    if type(value) is not expected or ("enum" in spec and value not in spec["enum"]):
        raise ValueError("参数无效：" + key)
    if expected is int and not spec["minimum"] <= value <= spec["maximum"]:
        raise ValueError("参数超出范围：" + key)


def validate(args, schema):
    if not isinstance(args, dict):
        raise ValueError("工具参数必须是对象。")
    missing = sorted(set(schema["required"]) - args.keys())
    unknown = sorted(set(args) - schema["properties"].keys())
    if missing or unknown:
        details = []
        if missing:
            details.append("缺少必填字段：" + "、".join(missing))
        if unknown:
            details.append("未知字段：" + "、".join(unknown))
        raise ValueError("；".join(details) + "。")
    for key, value in args.items():
        validate_value(key, value, schema["properties"][key])


class Server:
    def __init__(self, library):
        self.shelf = Shelf(library)
        self.skills = PROJECT/".dsh"/"skills"
        self.initialized = False

    def call(self, name, args):
        validate(args, TOOLS[name]["inputSchema"])
        if name == "list_skills":
            return available_skills(self.skills)
        if name == "read_skill":
            return skill_text(self.skills, args["name"], args.get("path", "SKILL.md"))
        if name == "review_chapter":
            if not args["question"].strip():
                raise ValueError("请写明审读重点。")
            return self.shelf.submit("review", **args)
        if name == "archive_chapter":
            if not args["confirmed"]:
                raise ValueError("请先取得作者对这版定稿的确认。")
            return self.shelf.submit("archive", args["book"], args["chapter"], args["manuscript"],
                                     route=args.get("route"))
        if name == "get_result":
            return self.shelf.result(**args)
        if name == "list_chapters":
            return self.shelf.list_chapters(args["book"], args.get("kind"), args.get("before"),
                                            args.get("limit", 20), args.get("chapter"))
        if name == "read_chapter":
            return self.shelf.read_chapter(args["ticket"])
        if name == "search_book":
            return self.shelf.search_book(args["book"], args["query"], args.get("scope", "all"),
                                          args.get("limit", 10))
        return self.shelf.retry(args["ticket"])

    def respond(self, req):
        if not isinstance(req, dict) or req.get("jsonrpc") != "2.0" or not isinstance(req.get("method"), str):
            return error(None, -32600, "Invalid Request")
        if "id" not in req:
            return None
        ident, method, params = req["id"], req["method"], req.get("params", {})
        if type(ident) not in (int, str):
            return error(None, -32600, "Invalid request ID")
        if not isinstance(params, dict):
            return error(ident, -32602, "Invalid params")
        if method == "initialize":
            version = params.get("protocolVersion")
            self.initialized = True
            result = {"protocolVersion": version if version in VERSIONS else VERSIONS[0],
                      "serverInfo": {"name": "novel", "version": "1.0.0"}, "capabilities": {"tools": {}}}
        elif method == "ping":
            result = {}
        elif not self.initialized:
            return error(ident, -32002, "Initialize first")
        elif method == "tools/list":
            result = {"tools": list(TOOLS.values())}
        elif method == "tools/call":
            name = params.get("name")
            if not isinstance(name, str) or name not in TOOLS:
                return error(ident, -32602, "Unknown tool")
            try:
                data = self.call(name, params.get("arguments", {}))
                content = data if isinstance(data, str) else json.dumps(data, ensure_ascii=False)
                result = {"content": [{"type": "text", "text": content}]}
            except Exception as exc:
                result = {"content": [{"type": "text", "text": safe_error(exc)}], "isError": True}
        else:
            return error(ident, -32601, "Method not found")
        return {"jsonrpc": "2.0", "id": ident, "result": result}


def error(ident, code, message):
    return {"jsonrpc": "2.0", "id": ident, "error": {"code": code, "message": message}}


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--library", type=Path)
    args = parser.parse_args()
    server = Server(args.library or Path(preference("libraryPath") or PROJECT/"协作书房"))
    for line in sys.stdin.buffer:
        try:
            reply = server.respond(json.loads(line))
        except (ValueError, RecursionError):
            reply = error(None, -32700, "Parse error")
        if reply is not None:
            print(json.dumps(reply, ensure_ascii=True), flush=True)


if __name__ == "__main__":
    main()
