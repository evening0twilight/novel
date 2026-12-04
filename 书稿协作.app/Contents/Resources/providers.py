"""Model transports used by the local manuscript desk."""
import json
import os
import shutil
import signal
import subprocess
import tempfile
import urllib.error
import urllib.request
from pathlib import Path


HARNESS = Path("/Applications/DeepSeek Harness.app/Contents/Resources/runtime/cli/bin/dsh")
MODEL = "gpt-6.2-astra"
ROUTES = {
    "review": ("codex", "openai", "deepseek", "qwen", "glm", "custom"),
    "archive": ("harness", "deepseek", "qwen", "glm", "custom"),
}
LABELS = {
    "codex": "Codex · ChatGPT 登录",
    "openai": "OpenAI API",
    "harness": "DeepSeek Harness",
    "deepseek": "DeepSeek API",
    "qwen": "通义千问 API",
    "glm": "智谱 GLM API",
    "custom": "自定义 OpenAI 兼容 API",
}
CHAT_PROVIDERS = {
    "deepseek": {
        "env_key": ("DEEPSEEK_API_KEY",),
        "env_url": "DEEPSEEK_BASE_URL",
        "default_url": "https://api.deepseek.com",
        "env_model": "DEEPSEEK_MODEL",
        "default_model": "deepseek-flash",
    },
    "qwen": {
        "env_key": ("QWEN_API_KEY", "DASHSCOPE_API_KEY"),
        "env_url": "QWEN_BASE_URL",
        "default_url": "https://dashscope.aliyuncs.com/compatible-mode/v1",
        "env_model": "QWEN_MODEL",
        "default_model": "qwen-max",
    },
    "glm": {
        "env_key": ("GLM_API_KEY", "ZHIPUAI_API_KEY"),
        "env_url": "GLM_BASE_URL",
        "default_url": "https://open.bigmodel.cn/api/paas/v4",
        "env_model": "GLM_MODEL",
        "default_model": "glm-4-plus",
    },
    "custom": {
        "env_key": ("CUSTOM_API_KEY",),
        "env_url": "CUSTOM_BASE_URL",
        "default_url": "",
        "env_model": "CUSTOM_MODEL",
        "default_model": "",
        "key_optional": True,
    },
}
DEADLINE = 240


def executable(name):
    if name == "harness":
        return shutil.which("dsh") or (str(HARNESS) if HARNESS.is_file() else None)
    bundled = Path("/Applications/ChatGPT.app/Contents/Resources/codex-cli/bin/codex")
    if os.access(bundled, os.X_OK):
        return str(bundled)
    return shutil.which("codex") or next((str(p) for p in
        [Path.home()/".local/bin/codex", Path("/opt/homebrew/bin/codex"),
         Path("/Applications/Codex.app/Contents/Resources/codex")] if os.access(p, os.X_OK)), None)


def codex_login():
    cli = executable("codex")
    if not cli:
        return "未安装 Codex CLI"
    try:
        status = subprocess.run([cli, "login", "status"], capture_output=True, text=True, timeout=8)
        if status.returncode == 0 and "chatgpt" in (status.stdout + status.stderr).lower():
            return "已通过 ChatGPT 登录"
    except (OSError, subprocess.TimeoutExpired):
        pass
    return "请在 Codex CLI 使用 ChatGPT 登录"


def diagnostic(raw):
    lower = raw.lower()
    if "missing_credential" in lower or "no api key" in lower:
        return "缺少 API Key。请在相应客户端或环境变量中配置当前通道所需的 API Key。"
    if "unsupported_country" in lower or "unsupported region" in lower:
        return "服务商报告当前地区不受支持。"
    if "429" in lower or "quota" in lower or "rate limit" in lower:
        return "模型用量或速率达到限制。请检查相应账户额度后重试。"
    if "402" in lower or "insufficient balance" in lower:
        return "模型服务返回余额不足，请检查所选通道的账户。"
    if "401" in lower or "invalid_api_key" in lower or "unauthorized" in lower:
        return "服务商未接受当前凭据。请检查所选通道的账号或 API Key。"
    if "403" in lower or "forbidden" in lower:
        return "模型服务拒绝此请求（403），请检查账号的模型权限和网络。"
    if "model_not_found" in lower or "not supported" in lower or "not available" in lower:
        return "当前账号或客户端无法使用指定模型。请检查模型权限。"
    if "connection" in lower or "network" in lower or "connect" in lower:
        return "连接模型服务失败，请检查网络后重试。"
    return "模型调用失败。请在相应官方客户端检查登录和模型配置后重试。"


def local_call(route, prompt, keys):
    cli = executable(route)
    if not cli:
        raise ValueError("找不到 " + LABELS[route] + "。请安装对应官方客户端。")
    env = os.environ.copy()
    with tempfile.TemporaryDirectory(prefix="novel-call-") as work:
        result_file = Path(work)/"reply.txt"
        if route == "codex":
            if codex_login() != "已通过 ChatGPT 登录":
                raise ValueError("请先运行 codex login 并选择 ChatGPT 登录，或主动切换到 OpenAI API。")
            for key in ("OPENAI_API_KEY", "CODEX_API_KEY", "OPENAI_BASE_URL"):
                env.pop(key, None)
            args = [cli, "exec", "--ignore-user-config", "--ephemeral", "--skip-git-repo-check",
                    "--sandbox", "read-only", "-m", MODEL, "-o", str(result_file), "-"]
        else:
            if keys.get("deepseek"):
                env["DEEPSEEK_API_KEY"] = keys["deepseek"]
            args = [cli, "headless"]
            if not env.get("DEEPSEEK_API_KEY"):
                # The stock headless profile ignores API keys saved in Harness Settings.
                args.extend(["--patch", str(Path(__file__).resolve().with_name("harness-key.yml"))])
            args.extend(["--permission-mode", "read-only", "--approval-policy", "never", "-"])
        with subprocess.Popen(args, cwd=work, env=env, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                              stderr=subprocess.PIPE, text=True, start_new_session=True) as proc:
            try:
                stdout, stderr = proc.communicate(prompt, timeout=DEADLINE)
            except subprocess.TimeoutExpired:
                os.killpg(proc.pid, signal.SIGKILL)
                proc.communicate()
                raise ValueError("本次调用超时。可以检查服务商记录后手动重试。")
        if proc.returncode:
            raise ValueError(diagnostic(stderr + stdout))
        if route == "codex":
            return result_file.read_text() if result_file.is_file() else ""
        return stdout


def chat_completions_url(base_url):
    base = base_url.strip().rstrip("/")
    if not base:
        return ""
    if base.endswith("/chat/completions"):
        return base
    return base + "/chat/completions"


def api_call(route, prompt, keys):
    headers = {"Content-Type": "application/json"}
    if route == "openai":
        key = keys.get("openai") or os.environ.get("OPENAI_API_KEY")
        if not key:
            raise ValueError("请在连接设置中填写 OPENAI_API_KEY，或从设置了该环境变量的终端启动。")
        headers["Authorization"] = "Bearer " + key
        url = os.environ.get("OPENAI_BASE_URL", "https://api.openai.com/v1").rstrip("/") + "/responses"
        data = {"model": os.environ.get("OPENAI_MODEL", MODEL), "input": prompt, "store": False}
    elif route in CHAT_PROVIDERS:
        cfg = CHAT_PROVIDERS[route]
        key = keys.get(route) or next((os.environ.get(name) for name in cfg["env_key"] if os.environ.get(name)), "")
        if not key and not cfg.get("key_optional"):
            raise ValueError("请在连接设置或环境变量中填写 " + " / ".join(cfg["env_key"]) + "。")
        if key:
            headers["Authorization"] = "Bearer " + key
        url = chat_completions_url(os.environ.get(cfg["env_url"], cfg["default_url"]))
        model = os.environ.get(cfg["env_model"], cfg["default_model"]).strip()
        if not url or not model:
            raise ValueError(f"请先配置 {cfg['env_url']} 和 {cfg['env_model']} 以启用{LABELS[route]}。")
        data = {"model": model, "messages": [{"role": "user", "content": prompt}], "stream": False}
    else:
        raise ValueError("未知的模型通道：" + str(route))
    request = urllib.request.Request(url, data=json.dumps(data).encode(), headers=headers)
    try:
        with urllib.request.urlopen(request, timeout=DEADLINE) as response:
            obj = json.load(response)
    except urllib.error.HTTPError as exc:
        raise ValueError("HTTP %d。%s" % (exc.code, diagnostic(str(exc.code) + exc.read(4000).decode(errors="replace"))))
    except (TimeoutError, urllib.error.URLError):
        raise ValueError("模型服务连接失败或超时。")
    if route in CHAT_PROVIDERS:
        choice = obj["choices"][0]
        if choice.get("finish_reason") not in ("stop", None):
            raise ValueError("模型未正常完成回复，请缩短材料或稍后重试。")
        return choice["message"]["content"]
    if obj.get("status") != "completed":
        raise ValueError("OpenAI 返回了未完成的任务。")
    return "\n".join(p["text"] for item in obj.get("output", []) for p in item.get("content", [])
                     if p.get("type") == "output_text")


def test_api_key(provider, key=""):
    """Lightweight, zero-token connectivity & auth check against the provider's /models endpoint."""
    key = (key or "").strip()
    if provider == "openai":
        effective = key or os.environ.get("OPENAI_API_KEY", "").strip()
        if not effective:
            return False, "未填写 OpenAI API Key，也未检测到环境变量 OPENAI_API_KEY。"
        url = os.environ.get("OPENAI_BASE_URL", "https://api.openai.com/v1").rstrip("/") + "/models"
        headers = {"Authorization": "Bearer " + effective}
    elif provider in CHAT_PROVIDERS:
        cfg = CHAT_PROVIDERS[provider]
        effective = key or next((os.environ.get(name, "").strip() for name in cfg["env_key"] if os.environ.get(name)), "")
        if not effective and not cfg.get("key_optional"):
            return False, "未填写 " + LABELS[provider] + " 的 API Key。"
        base = os.environ.get(cfg["env_url"], cfg["default_url"]).strip().rstrip("/")
        if not base:
            return False, f"请先配置 {cfg['env_url']}。"
        if base.endswith("/chat/completions"):
            base = base[:-len("/chat/completions")]
        url = base + "/models"
        headers = {"Authorization": "Bearer " + effective} if effective else {}
    else:
        return False, "该通道不支持 API Key 检测。"

    req = urllib.request.Request(url, headers=headers, method="GET")
    try:
        with urllib.request.urlopen(req, timeout=12) as resp:
            if 200 <= resp.status < 300:
                return True, f"{LABELS.get(provider, provider)} 连接正常（HTTP {resp.status}）。"
            return False, f"服务返回 HTTP {resp.status}。"
    except urllib.error.HTTPError as exc:
        body = exc.read(2000).decode(errors="replace")
        return False, f"HTTP {exc.code}：{diagnostic(str(exc.code) + ' ' + body)}"
    except (TimeoutError, urllib.error.URLError):
        return False, "连接超时或网络不可达，请检查网络代理与接口地址。"


def dispatch(route, prompt, keys):
    reply = local_call(route, prompt, keys) if route in ("codex", "harness") else api_call(route, prompt, keys)
    if not isinstance(reply, str) or not reply.strip():
        raise ValueError("模型回复为空。请检查客户端后重试。")
    return reply.strip()
