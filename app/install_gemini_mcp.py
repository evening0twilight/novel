"""Register this checkout's stdio command in the Gemini Mac client."""
import json
import os
import stat
import tempfile
from pathlib import Path


def register(config, command):
    entry = {"command": str(command.resolve()), "disabled": False}
    if not os.access(command, os.X_OK):
        raise ValueError("MCP 启动文件缺少执行权限。")
    if config.is_symlink():
        raise ValueError("配置文件使用了符号链接，请在 Gemini 中手动添加服务。")
    original = config.read_bytes() if config.exists() else None
    data = json.loads(original) if original is not None else {}
    servers = data.setdefault("mcpServers", {})
    if "novel" in servers:
        if servers["novel"] == entry:
            return
        raise ValueError("Gemini 已有一个不同的 novel 服务，请先核对。")
    servers["novel"] = entry
    config.parent.mkdir(parents=True, exist_ok=True)
    mode = stat.S_IMODE(config.stat().st_mode) if original is not None else 0o600
    with tempfile.NamedTemporaryFile(dir=config.parent, delete=False) as f:
        staged = Path(f.name)
    try:
        staged.write_text(json.dumps(data, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")
        staged.chmod(mode)
        if (config.read_bytes() if config.exists() else None) != original:
            raise ValueError("Gemini 配置刚刚发生变化，请重试。")
        staged.replace(config)
    finally:
        staged.unlink(missing_ok=True)


if __name__ == "__main__":
    register(Path.home()/".gemini/config/mcp_config.json", Path(__file__).with_name("mcp_server.py"))
    print("Gemini 的 novel MCP 已配置。")
