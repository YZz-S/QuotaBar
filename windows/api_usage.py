#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""QuotaBar — Windows 版

与 macOS 版 QuotaBar 同源的用量查询工具：
  火山方舟 Coding Plan : OpenAPI V4 签名（AK/SK），GetCodingPlanUsage 失败回落 GetAFPUsage
  智谱 GLM Coding Plan : GET /api/monitor/usage/quota/limit，Authorization 裸 key
  DeepSeek             : GET /user/balance，Authorization: Bearer
  OpenCode Go          : GET opencode.ai/zen/go/v1/usage，Bearer sk- Key
  CommandCode          : 官方 CLI 的 /alpha 私有路由（whoami/credits/subscriptions/summary）

凭据自动从 cc-switch 数据库（~/.cc-switch/cc-switch.db，只读）识别，
可用 --set-volc/--set-zhipu/--set-deepseek 手动覆盖，存于 ~/.api-usage-show/。

仅用 Python 标准库。查询/签名/解析逻辑逐行对齐 Shared/QueryService.swift
与 Shared/ProvidersStore.swift。出网仅允许 https，且解析后阻断内网/环回/保留地址。
"""

import argparse
import concurrent.futures
import hashlib
import hmac
import http.client
import ipaddress
import json
import math
import os
import re
import socket
import sqlite3
import subprocess
import sys
import time
import urllib.error
import urllib.parse
import urllib.request
from datetime import datetime, timezone
from pathlib import Path

STATE_DIR = Path.home() / ".api-usage-show"
MANUAL_FILE = STATE_DIR / "manual-credentials.json"
SNAPSHOT_FILE = STATE_DIR / "snapshot.json"
CC_SWITCH_DB = Path.home() / ".cc-switch" / "cc-switch.db"

KIND_ORDER = ["volcengine", "zhipu", "kimi", "minimax", "zenmux",
              "opencode-go", "commandcode", "ollama-cloud", "mimo-token-plan",
              "mimo-balance", "deepseek"]
DISPLAY_NAME = {"volcengine": "火山方舟", "zhipu": "智谱 GLM", "deepseek": "DeepSeek",
                "opencode-go": "OpenCode Go", "commandcode": "CommandCode",
                "kimi": "Kimi For Coding", "minimax": "MiniMax", "zenmux": "ZenMux",
                "ollama-cloud": "Ollama Cloud", "mimo-token-plan": "小米 MiMo",
                "mimo-balance": "小米 MiMo 余额"}
DEFAULT_TIMEOUT = 12
USER_AGENT = "QuotaBar-Windows/1.0"

W_5H, W_7D, W_MONTH = "5小时", "7天", "月"
# 不固定周期的「额度」档（小米 MiMo 有月付也有年付，冒充「月」会误导）
W_CREDITS = "额度"

# ---------------------------------------------------------------------------
# 文本消毒：厂商 JSON 与配置里的字符串不可信，打印到终端（Windows 上主动启用了
# ANSI/VT 处理）前必须剥离 C0/C1 控制字符（含 ESC），防止伪造输出/改标题/OSC 注入。

_CONTROL_RE = re.compile(r"[\x00-\x1f\x7f-\x9f]")


def clean_text(value):
    """去掉字符串里的控制字符（含 ESC / CR / LF）；非字符串原样返回。"""
    if not isinstance(value, str):
        return value
    return _CONTROL_RE.sub("", value)


# ---------------------------------------------------------------------------
# 宽容的 JSON 字段提取（对应 Shared/Models.swift 的 JSONUtil）


def j_str(d, *keys):
    for k in keys:
        v = d.get(k)
        if isinstance(v, str) and v:
            return v
    return None


def j_num(d, *keys):
    for k in keys:
        v = d.get(k)
        if isinstance(v, bool):
            continue
        if isinstance(v, (int, float)):
            try:
                number = float(v)
            except OverflowError:
                continue
            if math.isfinite(number):
                return number
        if isinstance(v, str):
            try:
                number = float(v)
            except ValueError:
                continue
            if math.isfinite(number):
                return number
    return None


def j_int(d, *keys):
    v = j_num(d, *keys)
    return int(v) if v is not None else None


def j_bool(d, key):
    v = d.get(key)
    if isinstance(v, bool):
        return v
    if isinstance(v, (int, float)):
        return bool(v)
    if isinstance(v, str):
        if v in ("1", "true", "True"):
            return True
        if v in ("0", "false", "False"):
            return False
    return None


def _epoch_to_datetime(seconds):
    """秒/毫秒时间戳 → 本地时区 datetime；非有限、越界或转换失败返回 None。"""
    if not math.isfinite(seconds) or seconds <= 0:
        return None
    if seconds >= 100_000_000_000:
        seconds /= 1000.0
    if seconds >= 253_402_300_800:
        return None
    try:
        return datetime.fromtimestamp(seconds).astimezone()
    except (OverflowError, OSError, ValueError):
        return None


def j_date(d, *keys):
    """时间戳秒/毫秒自适应，或 ISO8601 字符串 → 本地时区 datetime

    厂商返回值不可信：超大/负/inf/NaN 时间戳一律视为无法解析（返回 None），
    不能让 OverflowError/OSError 逃逸导致整轮查询或 --watch 崩溃。
    """
    for k in keys:
        raw = d.get(k)
        if raw is None:
            continue
        if isinstance(raw, (int, float)) and not isinstance(raw, bool):
            try:
                dt = _epoch_to_datetime(float(raw))
            except (OverflowError, ValueError):
                dt = None
            if dt is not None:
                return dt
        if isinstance(raw, str):
            try:
                dt = _epoch_to_datetime(float(raw))
            except ValueError:
                dt = None
            if dt is not None:
                return dt
            try:
                return datetime.fromisoformat(raw.replace("Z", "+00:00")).astimezone()
            except (ValueError, OverflowError):
                continue
    return None


def round1(x):
    """Swift 的 (x*10).rounded()/10：四舍五入到 1 位小数（非银行家舍入）"""
    return int(x * 10 + 0.5) / 10 if x >= 0 else -int(-x * 10 + 0.5) / 10


# ---------------------------------------------------------------------------
# 数据模型（字段名与 Swift Codable 保持一致，快照文件可互换）


def quota_window(name, percent, used=None, total=None, unit=None,
                 reset_time=None, remaining_override=None):
    return {
        "name": name,
        "percent": percent,
        "used": used,
        "total": total,
        "unit": unit,
        "resetTime": reset_time.isoformat() if reset_time else None,
        "remainingOverride": remaining_override,
    }


def window_remaining(w):
    if w.get("remainingOverride") is not None:
        return w["remainingOverride"]
    used, total = w.get("used"), w.get("total")
    if used is not None and total is not None and total >= used:
        return total - used
    return None


def window_display_order(w):
    return {W_5H: 0, W_7D: 1, W_MONTH: 2, W_CREDITS: 3}.get(w["name"], 4)


def usage(kind, ok, windows=None, subtitle=None, balance=None,
          currency=None, is_available=None, error=None, source=None,
          paid_balance=None, balance_unit=None):
    return {
        "kind": kind,
        "ok": ok,
        "queryDate": datetime.now(timezone.utc).isoformat(),
        "windows": windows or [],
        "subtitle": clean_text(subtitle),
        "balance": balance,
        # 余额单位（CommandCode 套餐余额是 credits，不是 USD）；有值时不用货币符号
        "balanceUnit": clean_text(balance_unit),
        # 额外充值/赠送的付费额度（CommandCode purchased + free），与套餐月度额度分开
        "paidBalance": paid_balance,
        "currency": clean_text(currency),
        "isAvailable": is_available,
        "errorMessage": clean_text(error),
        "sourceName": clean_text(source),
    }


# ---------------------------------------------------------------------------
# 凭据发现（对应 Shared/ProvidersStore.swift）


def load_credentials(no_db=False):
    merged = [] if no_db else load_from_database()
    for manual in load_manual():
        for i, c in enumerate(merged):
            if c["kind"] == manual["kind"]:
                merged[i] = manual
                break
        else:
            merged.append(manual)
    merged.sort(key=lambda c: KIND_ORDER.index(c["kind"])
                if c["kind"] in KIND_ORDER else 9)
    return merged


def load_from_database():
    if not CC_SWITCH_DB.exists():
        return []
    try:
        db = sqlite3.connect(f"file:{CC_SWITCH_DB}?mode=ro", uri=True)
    except sqlite3.Error:
        return []
    credentials = []
    try:
        rows = db.execute(
            "SELECT name, settings_config, meta FROM providers "
            "ORDER BY sort_index, created_at"
        ).fetchall()
        for name, settings_json, meta_json in rows:
            try:
                settings = json.loads(settings_json or "{}")
                meta = json.loads(meta_json or "{}")
            except json.JSONDecodeError:
                continue
            credential = _identify(name, settings, meta)
            if not credential:
                continue
            same = next((c for c in credentials if c["kind"] == credential["kind"]), None)
            if same is None:
                credentials.append(credential)
            else:
                # 同一家有多条 provider（不同 app_type / 不同时期的 key）时留作备选，
                # 首条认证失败会自动降级到下一条，避免取到已失效的旧 key
                same.setdefault("alternates", []).append(credential)
    except sqlite3.Error:
        pass
    finally:
        db.close()
    return credentials


def _identify(name, settings, meta):
    script = meta.get("usage_script") or {}
    if not isinstance(script, dict):
        script = {}
    enabled = j_bool(script, "enabled") or False
    env = settings.get("env") or {}
    if not isinstance(env, dict):
        env = {}
    base_url = env.get("ANTHROPIC_BASE_URL") or ""
    coding_plan_provider = script.get("codingPlanProvider")

    # 火山方舟：AK/SK 存在 usage_script 里（推理 key 无法查额度）
    if (enabled and coding_plan_provider == "volcengine"
            and j_str(script, "accessKeyId") and j_str(script, "secretAccessKey")):
        return {
            "kind": "volcengine", "sourceName": name,
            "accessKey": script.get("accessKeyId"),
            "secretKey": script.get("secretAccessKey"),
            "region": _region_from_base_url(base_url),
        }

    # 智谱：apiKey（id.secret 格式），baseUrl 来自自定义脚本或默认 CN 端点
    if enabled and coding_plan_provider == "zhipu" and j_str(script, "apiKey"):
        return {
            "kind": "zhipu", "sourceName": name,
            "apiKey": script.get("apiKey"),
            "baseUrl": script.get("baseUrl")
            or "https://open.bigmodel.cn/api/monitor/usage/quota/limit",
        }

    # DeepSeek：余额模板，key 在写入 CLI 的 env 里
    if ("api.deepseek.com" in base_url
            and j_str(env, "ANTHROPIC_AUTH_TOKEN", "DEEPSEEK_API_KEY")
            and (enabled or script.get("templateType") == "balance")):
        return {
            "kind": "deepseek", "sourceName": name,
            "bearerToken": env.get("ANTHROPIC_AUTH_TOKEN") or env.get("DEEPSEEK_API_KEY"),
        }

    # OpenCode Go / Zen Go：baseURL 指向 opencode.ai/zen/go，key 是 sk-
    oc_base = " ".join([
        base_url,
        j_str(env, "OPENCODE_GO_BASE_URL", "OPENCODE_ZEN_BASE_URL") or "",
        j_str(settings, "base_url") or "",
        j_str(settings.get("options") or {}, "baseURL") or "",
    ])
    if "opencode.ai" in oc_base:
        key = _opencode_key(settings)
        if key:
            return {"kind": "opencode-go", "sourceName": name, "apiKey": key}

    # CommandCode：usage_script.codingPlanProvider == "command_code"，key 在 provider 自身
    if enabled and coding_plan_provider == "command_code":
        key = j_str(settings, "api_key", "apiKey")
        if key:
            return {"kind": "commandcode", "sourceName": name, "apiKey": key}

    # 其余 Coding Plan：先认显式 codingPlanProvider，再按 base_url 主机名自动识别
    # （与 cc-switch 的 detect_provider 同口径，含路径前缀要求，不认中转站伪造域名）
    plan_kind = _plan_provider_kind(coding_plan_provider, base_url)
    if plan_kind:
        key = _plan_api_key(settings, env)
        if key:
            credential = {"kind": plan_kind, "sourceName": name, "apiKey": key}
            if plan_kind == "zenmux":
                # ZenMux 的额度端点就是用户自己的 base_url，必须一起带过去
                if not base_url:
                    return None
                credential["baseUrl"] = base_url
            elif plan_kind == "minimax":
                credential["baseUrl"] = base_url
            return credential
    return None


def _plan_provider_kind(explicit, base_url):
    """显式 codingPlanProvider 优先，其次按 base_url 主机名（含路径前缀）自动识别。"""
    if isinstance(explicit, str):
        mapping = {"kimi": "kimi", "minimax": "minimax", "zenmux": "zenmux",
                   "ollama_cloud": "ollama-cloud", "mimo": "mimo-token-plan"}
        kind = mapping.get(explicit.lower())
        if kind:
            return kind
    try:
        parsed = urllib.parse.urlsplit((base_url or "").strip())
    except ValueError:
        return None
    host = (parsed.hostname or "").lower()
    path = (parsed.path or "").lower()
    if not host:
        return None

    def host_is(*candidates):
        # 主机名按标签边界匹配：api.kimi.com.example.com 这类伪造后缀不算
        return any(host == c or host.endswith("." + c) for c in candidates)

    if host_is("api.kimi.com") and path.startswith("/coding"):
        return "kimi"
    if host_is("api.minimaxi.com", "api.minimax.cn", "api.minimax.io"):
        return "minimax"
    if host_is("zenmux.ai"):
        return "zenmux"
    # ollama.com 只认云端；本地 localhost:11434 不匹配（host 是 127.0.0.1/localhost）
    if host_is("ollama.com"):
        return "ollama-cloud"
    if host_is("token-plan-cn.xiaomimimo.com"):
        return "mimo-token-plan"
    # api.xiaomimimo.com 是按量付费网关（sk- key）；token-plan-cn 才是套餐（tp- key）
    if host_is("api.xiaomimimo.com"):
        return "mimo-balance"
    return None


def _plan_api_key(settings, env):
    """套餐查询用的 Key：先看 provider 自身，再看 env，最后按 key_env 去 dotenv 里取。"""
    key = j_str(settings, "api_key", "apiKey")
    if key:
        return key
    key = j_str(env, "ANTHROPIC_AUTH_TOKEN", "ANTHROPIC_API_KEY",
                "OPENAI_API_KEY", "OLLAMA_API_KEY")
    if key:
        return key
    options = settings.get("options") or {}
    if isinstance(options, dict):
        literal = j_str(options, "apiKey")
        if literal and not literal.startswith("{env:"):
            return literal
        if literal and literal.startswith("{env:") and literal.endswith("}"):
            value = _dotenv_lookup(literal[5:-1])
            if value:
                return value
    key_env = j_str(settings, "key_env")
    if key_env:
        return _dotenv_lookup(key_env)
    return None


def _dotenv_lookup(name):
    """cc-switch 的 key_env 只存变量名，真值在 dotenv 文件里（对应 Swift 的 DotEnv）"""
    if os.environ.get(name):
        return os.environ[name]
    for rel in (".hermes/.env", ".env", ".config/api-usage-show/.env", ".cc-switch/.env"):
        path = Path.home() / rel
        try:
            text = path.read_text(encoding="utf-8")
        except OSError:
            continue
        for line in text.splitlines():
            line = line.strip()
            if not line or line.startswith("#"):
                continue
            if line.startswith("export "):
                line = line[7:].strip()
            key, sep, value = line.partition("=")
            if not sep or key.strip() != name:
                continue
            value = value.strip()
            if len(value) >= 2 and value[0] == value[-1] and value[0] in ("\"", "'"):
                value = value[1:-1]
            if value:
                return value
    return None


def _opencode_key(settings):
    """直接写 provider → key_env → options.apiKey → 两个约定环境变量名"""
    direct = j_str(settings, "api_key", "apiKey")
    if direct:
        return direct
    key_env = j_str(settings, "key_env")
    if key_env:
        value = _dotenv_lookup(key_env)
        if value:
            return value
    raw = j_str(settings.get("options") or {}, "apiKey")
    if raw:
        if raw.startswith("{env:") and raw.endswith("}"):
            value = _dotenv_lookup(raw[5:-1])
            if value:
                return value
        else:
            return raw
    for name in ("OPENCODE_GO_API_KEY", "OPENCODE_ZEN_API_KEY"):
        value = _dotenv_lookup(name)
        if value:
            return value
    return None


def _region_from_base_url(base_url):
    m = re.search(r"ark\.([a-z0-9-]+)\.volces\.com", base_url)
    return m.group(1) if m else "cn-beijing"


def load_manual():
    return _read_creds(MANUAL_FILE)


def _read_creds(path):
    try:
        data = json.loads(path.read_text(encoding="utf-8"))
        return data if isinstance(data, list) else []
    except (OSError, json.JSONDecodeError):
        return []


def _ensure_state_dir():
    """创建状态目录并收紧为仅当前用户可访问（0700）。"""
    os.makedirs(STATE_DIR, mode=0o700, exist_ok=True)
    if os.name != "nt":
        try:
            os.chmod(STATE_DIR, 0o700)
        except OSError:
            pass


def _restrict_file_permissions(path):
    """把已存在的文件收紧为仅当前用户可读写。

    POSIX 用 chmod 0600；Windows 用 icacls 去掉继承 ACL、只授权当前用户。
    """
    if os.name == "nt":
        user = os.environ.get("USERNAME") or ""
        if not user:
            return
        try:
            subprocess.run(
                ["icacls", str(path), "/inheritance:r", "/grant:r", f"{user}:F"],
                capture_output=True, timeout=10)
        except (OSError, subprocess.SubprocessError):
            pass
        return
    try:
        os.chmod(path, 0o600)
    except OSError:
        pass


def _write_private_text(path, text):
    """创建时即限制为 0600 的写入（不会先按默认 umask 落明文再补 chmod）。"""
    _ensure_state_dir()
    if os.name == "nt":
        path.write_text(text, encoding="utf-8")
        _restrict_file_permissions(path)
        return
    fd = os.open(str(path), os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    try:
        try:
            os.fchmod(fd, 0o600)
        except OSError:
            pass
        with os.fdopen(fd, "w", encoding="utf-8") as handle:
            fd = -1
            handle.write(text)
    finally:
        if fd >= 0:
            os.close(fd)


def save_manual(credentials):
    _ensure_state_dir()
    if credentials:
        _write_private_text(
            MANUAL_FILE,
            json.dumps(credentials, ensure_ascii=False, indent=2))
    elif MANUAL_FILE.exists():
        MANUAL_FILE.unlink()


# ---------------------------------------------------------------------------
# HTTP（仅 https；解析后阻断内网/环回/链路本地/保留地址；不跟随重定向）


class _NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, req, fp, code, msg, headers, newurl):
        return None


def _is_blocked_ip(text):
    """内网/环回/链路本地/保留/组播/未指定地址一律拒绝。"""
    try:
        addr = ipaddress.ip_address(str(text).split("%", 1)[0])
    except ValueError:
        return True
    return (addr.is_private or addr.is_loopback or addr.is_link_local
            or addr.is_reserved or addr.is_multicast or addr.is_unspecified)


class _PinnedHTTPSConnection(http.client.HTTPSConnection):
    """连接时重新解析并逐个校验，直接连到已校验的 IP。

    校验与连接使用同一次 getaddrinfo 结果（杜绝 DNS rebinding TOCTOU）；
    TLS 握手的 SNI 与 Host 头仍用原始主机名。
    """

    def connect(self):
        last_error = None
        infos = socket.getaddrinfo(
            self.host, self.port or 443, 0, socket.SOCK_STREAM)
        for family, socktype, proto, _, sockaddr in infos:
            if _is_blocked_ip(sockaddr[0]):
                last_error = ConnectionError(
                    f"目标地址被拒绝（内网/保留地址）: {self.host}")
                continue
            sock = socket.socket(family, socktype, proto)
            try:
                if self.timeout is not socket._GLOBAL_DEFAULT_TIMEOUT:
                    sock.settimeout(self.timeout)
                if self.source_address:
                    sock.bind(self.source_address)
                sock.connect(sockaddr)
                if self._tunnel_host:
                    self.sock = sock
                    self._tunnel()
                    server_hostname = self._tunnel_host
                else:
                    server_hostname = self.host
                self.sock = self._context.wrap_socket(
                    sock, server_hostname=server_hostname)
                return
            except OSError as e:
                last_error = e
                try:
                    sock.close()
                except OSError:
                    pass
        raise last_error or ConnectionError(f"域名解析失败: {self.host}")


class _PinnedHTTPSHandler(urllib.request.HTTPSHandler):
    def https_open(self, req):
        return self.do_open(_PinnedHTTPSConnection, req,
                            context=self._context)


_OPENER = urllib.request.build_opener(_NoRedirect, _PinnedHTTPSHandler())

_FIXED_HOSTS = {"open.volcengineapi.com", "api.deepseek.com", "open.bigmodel.cn",
                "opencode.ai", "api.commandcode.ai"}


def _validate_url(url):
    parsed = urllib.parse.urlparse(url)
    if parsed.scheme != "https" or not parsed.hostname:
        raise ConnectionError(f"URL 被拒绝（仅允许 https）: {url}")
    host = parsed.hostname
    if host.lower() in _FIXED_HOSTS:
        return
    try:
        infos = socket.getaddrinfo(host, parsed.port or 443, 0, socket.SOCK_STREAM)
    except socket.gaierror as e:
        raise ConnectionError(f"域名解析失败: {host}") from e
    for info in infos:
        if _is_blocked_ip(info[4][0]):
            raise ConnectionError(f"目标地址被拒绝（内网/保留地址）: {host}")


def http_json(method, url, headers, timeout, body=None):
    """返回 (status, dict|list|None)。非 2xx 也尽量解析 JSON。"""
    _validate_url(url)
    request = urllib.request.Request(url, data=body, method=method)
    for k, v in headers.items():
        request.add_header(k, v)
    request.add_header("User-Agent", USER_AGENT)
    try:
        with _OPENER.open(request, timeout=timeout) as response:
            status = response.status
            raw = response.read()
    except urllib.error.HTTPError as e:
        status = e.code
        raw = e.read()
    except (urllib.error.URLError, TimeoutError, OSError) as e:
        reason = getattr(e, "reason", None) or e
        raise ConnectionError(f"网络错误: {reason}") from e
    try:
        return status, json.loads(raw.decode("utf-8"))
    except (json.JSONDecodeError, UnicodeDecodeError):
        return status, None


# ---------------------------------------------------------------------------
# 火山方舟 Coding Plan（OpenAPI V4 签名，对应 QueryService.swift）


def _uri_encode(s):
    return urllib.parse.quote(s, safe="-._~")


def _hmac_sha256(key, message):
    return hmac.new(key, message, hashlib.sha256).digest()


def volc_signed_post(region, access_key, secret_key, action, timeout):
    """V4 签名：HMAC-SHA256（无 AWS4 前缀），scope {date}/{region}/ark/request，
    SignedHeaders 固定 host;x-date;x-content-sha256;content-type，空 body。"""
    host = "open.volcengineapi.com"
    content_type = "application/json; charset=utf-8"
    signed_headers = "host;x-date;x-content-sha256;content-type"

    pairs = sorted([("Action", action), ("Region", region), ("Version", "2024-01-01")])
    canonical_query = "&".join(f"{_uri_encode(k)}={_uri_encode(v)}" for k, v in pairs)

    x_date = datetime.now(timezone.utc).strftime("%Y%m%dT%H%M%SZ")
    short_date = x_date[:8]
    body_hash = hashlib.sha256(b"").hexdigest()

    canonical_headers = (f"host:{host}\nx-date:{x_date}\n"
                         f"x-content-sha256:{body_hash}\ncontent-type:{content_type}\n")
    canonical_request = (f"POST\n/\n{canonical_query}\n{canonical_headers}\n"
                         f"{signed_headers}\n{body_hash}")
    scope = f"{short_date}/{region}/ark/request"
    string_to_sign = (f"HMAC-SHA256\n{x_date}\n{scope}\n"
                      f"{hashlib.sha256(canonical_request.encode()).hexdigest()}")

    k_date = _hmac_sha256(secret_key.encode(), short_date.encode())
    k_region = _hmac_sha256(k_date, region.encode())
    k_service = _hmac_sha256(k_region, b"ark")
    k_signing = _hmac_sha256(k_service, b"request")
    signature = hmac.new(k_signing, string_to_sign.encode(), hashlib.sha256).hexdigest()

    authorization = (f"HMAC-SHA256 Credential={access_key}/{scope}, "
                     f"SignedHeaders={signed_headers}, Signature={signature}")
    return http_json(
        "POST", f"https://{host}/?{canonical_query}",
        {"X-Date": x_date, "X-Content-Sha256": body_hash,
         "Content-Type": content_type, "Authorization": authorization},
        timeout, body=b"")


def volc_window_name(level):
    lowered = level.lower()
    if "month" in lowered or lowered in ("m", "30d"):
        return W_MONTH
    if "week" in lowered or lowered == "7d":
        return W_7D
    if "hour" in lowered or lowered == "5h" or "session" in lowered:
        return W_5H
    return level


def parse_volc_plan(payload):
    """解析 QuotaUsage[]（别名 Usages/Details），窗口/百分比/重置字段别名容错"""
    if isinstance(payload, dict):
        metadata = payload.get("ResponseMetadata")
        if isinstance(metadata, dict) and isinstance(metadata.get("Error"), dict):
            error = metadata["Error"]
            code = j_str(error, "Code") or "Error"
            message = j_str(error, "Message") or ""
            return [], f"{code}: {message}"
        result = payload.get("Result") if isinstance(payload.get("Result"), dict) else payload
        status = j_str(result, "Status")
        items = result.get("QuotaUsage") or result.get("Usages") or result.get("Details")
        if not items and status:
            # 订阅状态异常（如 Reclaimed=已回收/退订）时接口返回 200 但无额度明细
            return [], f"订阅状态: {status}"
    else:
        items = None
    windows = []
    for item in items or []:
        if not isinstance(item, dict):
            continue
        level = j_str(item, "Level", "Type", "Period", "Label", "Window")
        if not level:
            continue
        percent = j_num(item, "Percent", "UsedPercent", "UsagePercent")
        used = j_num(item, "Used")
        total = j_num(item, "Total", "Quota")
        if percent is None and used is not None and total is not None and total > 0:
            percent = used / total * 100
        windows.append(quota_window(
            volc_window_name(level), round1(percent or 0), used=used, total=total,
            reset_time=j_date(item, "ResetTime", "ResetTimestamp")))
    windows.sort(key=lambda w: w["percent"], reverse=True)
    return windows, None


def fetch_volc(credential, timeout):
    access_key = credential.get("accessKey")
    secret_key = credential.get("secretKey")
    region = credential.get("region")
    if not (access_key and secret_key and region):
        return usage("volcengine", False, error="火山 AK/SK 未配置",
                     source=credential.get("sourceName"))
    windows, last_error = [], None
    # 先探 Coding Plan，再探 Agent Plan（与 cc-switch 的双探策略一致）
    for action in ("GetCodingPlanUsage", "GetAFPUsage"):
        try:
            status, payload = volc_signed_post(
                region, access_key, secret_key, action, timeout)
            parsed, parse_error = parse_volc_plan(payload if isinstance(payload, dict) else {})
            if parsed:
                windows, last_error = parsed, None
                break
            # 具体原因（如「订阅状态: Reclaimed」）优先，不被后续的泛化 HTTP 200 覆盖
            if parse_error:
                last_error = last_error or parse_error
            else:
                last_error = last_error or f"HTTP {status}"
        except (ConnectionError, ValueError) as e:
            last_error = last_error or str(e)
    if not windows:
        return usage("volcengine", False, error=last_error or "无额度数据",
                     source=credential.get("sourceName"))
    return usage("volcengine", True, windows=windows, subtitle="Coding Plan",
                 source=credential.get("sourceName"))


# ---------------------------------------------------------------------------
# 智谱 GLM Coding Plan


def fetch_zhipu(credential, timeout):
    api_key = credential.get("apiKey")
    if not api_key:
        return usage("zhipu", False, error="智谱 apiKey 未配置",
                     source=credential.get("sourceName"))
    url = credential.get("baseUrl") or "https://open.bigmodel.cn/api/monitor/usage/quota/limit"
    try:
        status, payload = http_json("GET", url, {
            "Authorization": api_key,  # 智谱：裸 key，无 Bearer 前缀
            "Content-Type": "application/json",
            "Accept-Language": "en-US,en",
        }, timeout)
    except ConnectionError as e:
        return usage("zhipu", False, error=str(e), source=credential.get("sourceName"))
    if not isinstance(payload, dict):
        return usage("zhipu", False, error=f"智谱: 响应解析失败 (HTTP {status})",
                     source=credential.get("sourceName"))
    code = j_int(payload, "code")
    if code is not None and code != 200:
        message = j_str(payload, "msg", "message") or f"HTTP {status}"
        return usage("zhipu", False, error=f"智谱: {message}",
                     source=credential.get("sourceName"))
    data = payload.get("data") if isinstance(payload.get("data"), dict) else None
    limits = data.get("limits") if data else None
    if not limits:
        return usage("zhipu", False, error="智谱: 未获取到用量数据",
                     source=credential.get("sourceName"))

    level = j_str(data, "level") or ""
    five_hour = weekly = fallback = None
    # data.limits[]：unit:3 → 五小时窗口，unit:6 → 每周窗口，主值取每周（更稳定）
    for limit in limits:
        if not isinstance(limit, dict):
            continue
        limit_type = j_str(limit, "type") or ""
        unit = j_int(limit, "unit") or 0
        used = j_num(limit, "currentValue")
        total = j_num(limit, "usage")
        percent = j_num(limit, "percentage")
        if percent is None:
            percent = (used or 0) / max(total or 1, 1) * 100
        window = quota_window(
            W_5H if unit == 3 else W_7D, round1(percent), used=used, total=total,
            unit="积分", reset_time=j_date(limit, "nextResetTime", "resetTime"),
            remaining_override=j_num(limit, "remaining"))
        if limit_type == "CREDIT_LIMIT":
            if unit == 3:
                five_hour = window
            elif unit == 6:
                weekly = window
        elif fallback is None:
            fallback = window
    main = weekly or five_hour or fallback
    if main is None:
        return usage("zhipu", False, error="智谱: 无 CREDIT_LIMIT 数据",
                     source=credential.get("sourceName"))
    windows = [main]
    for extra in (five_hour, weekly):
        if extra and all(w["name"] != extra["name"] for w in windows):
            windows.append(extra)
    return usage("zhipu", True, windows=windows,
                 subtitle="Coding Plan" + (f" ({level})" if level else ""),
                 source=credential.get("sourceName"))


# ---------------------------------------------------------------------------
# DeepSeek 余额


def fetch_deepseek(credential, timeout):
    token = credential.get("bearerToken")
    if not token:
        return usage("deepseek", False, error="DeepSeek API key 未配置",
                     source=credential.get("sourceName"))
    try:
        status, payload = http_json("GET", "https://api.deepseek.com/user/balance",
                                    {"Authorization": f"Bearer {token}"}, timeout)
    except ConnectionError as e:
        return usage("deepseek", False, error=str(e), source=credential.get("sourceName"))
    if not isinstance(payload, dict):
        return usage("deepseek", False, error=f"DeepSeek: 响应解析失败 (HTTP {status})",
                     source=credential.get("sourceName"))
    if status != 200:
        error = payload.get("error")
        message = (j_str(error, "message") if isinstance(error, dict) else None) \
            or f"HTTP {status}"
        return usage("deepseek", False, error=f"DeepSeek: {message}",
                     source=credential.get("sourceName"))
    infos = payload.get("balance_infos")
    main = infos[0] if isinstance(infos, list) and infos and isinstance(infos[0], dict) else None
    if main is None:
        return usage("deepseek", False, error="DeepSeek: 无余额数据",
                     source=credential.get("sourceName"))
    return usage("deepseek", True, subtitle="余额",
                 balance=j_num(main, "total_balance") or 0,
                 currency=j_str(main, "currency") or "CNY",
                 is_available=j_bool(payload, "is_available"),
                 source=credential.get("sourceName"))


# ---------------------------------------------------------------------------
# 小米 MiMo 按量付费余额（sk- Key，官方 /v1/platform/balance）
# 与 Token Plan（tp- Key，token-plan-cn）是两套独立凭据：
# 实测无 key / 假 key / tp- key 在该端点一律 401，只有 sk- 能查。

MIMO_BALANCE_URL = "https://api.xiaomimimo.com/v1/platform/balance"


def fetch_mimo_balance(credential, timeout):
    key = credential.get("apiKey") or credential.get("bearerToken")
    if not key:
        return usage("mimo-balance", False,
                     error="小米 MiMo 按量付费 Key（sk-）未配置",
                     source=credential.get("sourceName"))
    try:
        status, payload = http_json("GET", MIMO_BALANCE_URL,
                                    {"Authorization": f"Bearer {key}",
                                     "Accept": "application/json"}, timeout)
    except ConnectionError as e:
        return usage("mimo-balance", False, error=str(e), source=credential.get("sourceName"))
    if not isinstance(payload, dict):
        return usage("mimo-balance", False,
                     error=f"小米 MiMo 余额: 响应解析失败 (HTTP {status})",
                     source=credential.get("sourceName"))
    if status in (401, 403):
        return usage("mimo-balance", False,
                     error=f"小米 MiMo 余额: 鉴权失败 (HTTP {status})，"
                           f"这条链路需要 sk- 按量付费 Key；tp- 是 Token Plan 专用",
                     source=credential.get("sourceName"))
    if status != 200:
        error = payload.get("error")
        message = (j_str(error, "message") if isinstance(error, dict) else None) or f"HTTP {status}"
        return usage("mimo-balance", False, error=f"小米 MiMo 余额: {message}",
                     source=credential.get("sourceName"))
    infos = payload.get("balance_infos")
    main = infos[0] if isinstance(infos, list) and infos and isinstance(infos[0], dict) else None
    if main is None:
        return usage("mimo-balance", False, error="小米 MiMo 余额: 无余额数据",
                     source=credential.get("sourceName"))
    # total_available 是可用合计（现金 + 赠送 − 冻结）；缺失时退回 cash_balance
    available = j_num(main, "total_available", "cash_balance", "total_balance") or 0
    return usage("mimo-balance", True, subtitle="按量付费",
                 balance=available,
                 currency=j_str(main, "currency") or "CNY",
                 is_available=j_bool(payload, "is_available"),
                 source=credential.get("sourceName"))


# ---------------------------------------------------------------------------
# OpenCode Go（sk- Key，官方 usage 端点）

OPENCODE_USAGE_URL = "https://opencode.ai/zen/go/v1/usage"


def fetch_opencode(credential, timeout):
    """GET /zen/go/v1/usage → usage.{rolling,weekly,monthly}.{percent,resetsAt}
    percent 实测 0-100；防御式兼容 0-1 分数形态与 usedDollars/limitDollars"""
    key = credential.get("apiKey")
    if not key:
        return usage("opencode-go", False, error="OpenCode Go API Key 未配置",
                     source=credential.get("sourceName"))
    try:
        status, payload = http_json("GET", OPENCODE_USAGE_URL,
                                    {"Authorization": f"Bearer {key}",
                                     "Accept": "application/json"}, timeout)
    except ConnectionError as e:
        return usage("opencode-go", False, error=str(e), source=credential.get("sourceName"))
    if status in (401, 403):
        return usage("opencode-go", False,
                     error=f"OpenCode Go: 鉴权失败 (HTTP {status})，请检查 API Key（opencode.ai/console）",
                     source=credential.get("sourceName"))
    if not isinstance(payload, dict):
        return usage("opencode-go", False, error=f"OpenCode Go: 响应解析失败 (HTTP {status})",
                     source=credential.get("sourceName"))
    if status != 200:
        error = payload.get("error")
        message = (j_str(error, "message") if isinstance(error, dict) else None) or f"HTTP {status}"
        return usage("opencode-go", False, error=f"OpenCode Go: {message}",
                     source=credential.get("sourceName"))
    body = payload.get("usage")
    if not isinstance(body, dict):
        return usage("opencode-go", False, error="OpenCode Go: 响应中没有 usage 字段",
                     source=credential.get("sourceName"))

    found = [(label, body[k]) for k, label in (("rolling", W_5H), ("weekly", W_7D), ("monthly", W_MONTH))
             if isinstance(body.get(k), dict)]
    if not found:
        return usage("opencode-go", False,
                     error="OpenCode Go: 响应中没有 rolling/weekly/monthly 窗口",
                     source=credential.get("sourceName"))

    values = [j_num(node, "percent") or 0 for _, node in found]
    fraction = all(0 <= v <= 1 for v in values) and any(v > 0 for v in values)

    windows = []
    for label, node in found:
        percent = j_num(node, "percent", "usagePercent") or 0
        if fraction:
            percent *= 100
        used = j_num(node, "usedDollars", "usageDollars")
        limit = j_num(node, "limitDollars", "limit")
        windows.append(quota_window(
            label, max(0.0, min(100.0, percent)), used=used, total=limit,
            unit="USD" if limit is not None else None,
            reset_time=j_date(node, "resetsAt", "resetAt", "reset_at")))
    plan = j_str(payload, "plan") or j_str(body, "plan") or "Go"
    return usage("opencode-go", True, windows=windows, subtitle=plan,
                 source=credential.get("sourceName"))


# ---------------------------------------------------------------------------
# CommandCode（GOAT 等套餐，官方 CLI 的 /alpha 私有路由）

COMMANDCODE_BASE = "https://api.commandcode.ai"


def _cc_get(key, path, timeout):
    status, payload = http_json("GET", COMMANDCODE_BASE + path,
                               {"Authorization": f"Bearer {key}",
                                "Accept": "application/json"}, timeout)
    if status in (401, 403):
        raise ConnectionError(f"CommandCode: 鉴权失败 (HTTP {status})，"
                              f"请检查 API Key（commandcode.ai › Studio › API Keys）")
    if not isinstance(payload, dict):
        raise ConnectionError(f"CommandCode: 响应解析失败 (HTTP {status}) {path}")
    if status != 200:
        raise ConnectionError(f"CommandCode: HTTP {status} {path.split('?')[0]}")
    if payload.get("success") is False:
        error = payload.get("error")
        message = (j_str(error, "message", "code") if isinstance(error, dict) else None) or "未知错误"
        raise ConnectionError(f"CommandCode: {message}")
    return payload


def _cc_org_id(who):
    for path in (("org",), ("data", "org")):
        node = who
        for step in path:
            node = node.get(step) if isinstance(node, dict) else None
        if isinstance(node, dict):
            value = j_str(node, "id")
            if value:
                return value
    return ""


def _cc_query(org_id, *pairs):
    parts = []
    if org_id:
        parts.append("orgId=" + urllib.parse.quote(org_id, safe=""))
    parts.extend(p for p in pairs if p)
    return ("?" + "&".join(parts)) if parts else ""


def _cc_plan_label(plan_id):
    return {
        "": "", "go": "Go", "individual-goat": "GOAT", "goat": "GOAT", "pro": "Pro",
        "max10": "Max 10x", "max_10x": "Max 10x", "max-10x": "Max 10x",
        "max20": "Max 20x", "max_20x": "Max 20x", "max-20x": "Max 20x",
        "provider": "Provider",
    }.get((plan_id or "").lower(), clean_text(plan_id or ""))


def fetch_commandcode(credential, timeout):
    """四个 /alpha 路由：whoami → credits + subscriptions → usage/summary。
    5小时/周 = used/cap；月 = spent ÷(spent + 剩余池) —— credits 返回的是剩余，
    直接 spent/remaining 会在周期后段严重高估。"""
    key = credential.get("apiKey")
    if not key:
        return usage("commandcode", False, error="CommandCode API Key 未配置",
                     source=credential.get("sourceName"))
    try:
        who = _cc_get(key, "/alpha/whoami?limits=1", timeout)
        org_id = _cc_org_id(who)
        credits = _cc_get(key, "/alpha/billing/credits" + _cc_query(org_id), timeout)
        subs = _cc_get(key, "/alpha/billing/subscriptions" + _cc_query(org_id), timeout)

        period_start, plan_id, period_end = "", "", None
        data = subs.get("data")
        if isinstance(data, dict):
            period_start = j_str(data, "currentPeriodStart") or ""
            period_end = j_date(data, "currentPeriodEnd")
            plan_id = j_str(data, "planId") or ""

        since = ("since=" + urllib.parse.quote(period_start, safe="")) if period_start else ""
        summary = _cc_get(key, "/alpha/usage/summary" + _cc_query(org_id, since), timeout)
    except ConnectionError as e:
        return usage("commandcode", False, error=str(e), source=credential.get("sourceName"))

    spent = j_num(summary, "totalCost")
    if spent is None:
        return usage("commandcode", False,
                     error="CommandCode: usage/summary 缺少 totalCost 字段（接口口径可能有变）",
                     source=credential.get("sourceName"))

    # 剩余池按来源拆开：monthlyCredits 是订阅每月发放（属「套餐」），
    # purchasedCredits/freeCredits 是额外充值/赠送（属「付费」）。两者混算会互相稀释。
    pool_node = credits.get("credits") if isinstance(credits.get("credits"), dict) else credits
    monthly_remain = max(0.0, j_num(pool_node, "monthlyCredits") or 0.0)
    paid_remain = (max(0.0, j_num(pool_node, "purchasedCredits") or 0.0)
                   + max(0.0, j_num(pool_node, "freeCredits") or 0.0))
    pool = monthly_remain + paid_remain

    # 套餐池已花：summary 回传 totalMonthlyCredits；缺失时按剩余占比摊销
    monthly_spent = j_num(summary, "totalMonthlyCredits")
    if monthly_spent is None:
        total_remain = pool if pool > 0 else 1.0
        monthly_spent = spent * (monthly_remain / total_remain)

    limits = credits.get("windowLimits")
    if not isinstance(limits, dict):
        limits = pool_node.get("windowLimits") if isinstance(pool_node, dict) else None
    limits = limits if isinstance(limits, dict) else {}
    payg_only = limits.get("limited") is False

    windows = []
    # CommandCode 的 cap/used 是 credits（usage-value 单位），不是 USD
    credit_unit = "credits"
    if not payg_only:
        for field, label in (("fiveHour", W_5H), ("weekly", W_7D)):
            node = limits.get(field)
            if not isinstance(node, dict):
                continue
            cap = j_num(node, "cap") or 0
            if cap <= 0:
                continue
            used = j_num(node, "used") or 0
            windows.append(quota_window(
                label, max(0.0, min(100.0, used / cap * 100)),
                used=used, total=cap, unit=credit_unit,
                reset_time=j_date(node, "resetAt")))
    # 套餐月度：monthly 池是「剩余」，月池 = 已花 + 剩余（直接 spent/剩余 会虚高）
    if monthly_remain > 0 or monthly_spent > 0:
        allotment = monthly_spent + monthly_remain
        windows.append(quota_window(
            W_MONTH, max(0.0, min(100.0, monthly_spent / allotment * 100)),
            used=monthly_spent, total=allotment, unit=credit_unit,
            reset_time=period_end, remaining_override=monthly_remain))

    if not windows and paid_remain <= 0:
        return usage("commandcode", False,
                     error="CommandCode: credits 池为 0 且无滚动窗口（套餐可能未生效）",
                     source=credential.get("sourceName"))
    # 付费额度（purchased + free）不随套餐周期重置，单独记 paidBalance；
    # 并入「月」会把套餐使用率摊薄，塞进 windows 则会在菜单栏显示成「付费 0%」
    return usage("commandcode", True, windows=windows,
                 subtitle=_cc_plan_label(plan_id),
                 balance=monthly_remain if monthly_remain > 0 else None,
                 balance_unit=credit_unit if monthly_remain > 0 else None,
                 paid_balance=paid_remain if paid_remain > 0 else None,
                 currency="USD" if pool > 0 else None,
                 source=credential.get("sourceName"))


# ---------------------------------------------------------------------------
# 其余 Coding Plan 供应商（Kimi / MiniMax / ZenMux / Ollama Cloud / 小米 MiMo）
#
# 端点、鉴权头、字段语义逐条对齐 cc-switch src-tauri/src/services/coding_plan.rs
# （各家百分比是「剩余」还是「已用」不同，别互相套用）。

KIMI_USAGE_BASE = "https://api.kimi.com/coding/v1"
ZENMUX_DEFAULT_BASE = "https://zenmux.ai/api/anthropic"
OLLAMA_BALANCE_URL = "https://ollama.com/api/balance"
MIMO_TOKEN_PLAN_URL = "https://token-plan-cn.xiaomimimo.com/v1/platform/token_plan"


def _mimo_period_time(value):
    """MiMo 的周期时间是 UTC 的 `YYYY-MM-DD HH:mm:ss`（无 T、无时区），转 ISO8601。"""
    if isinstance(value, str):
        try:
            naive = datetime.strptime(value.strip(), "%Y-%m-%d %H:%M:%S")
            return naive.replace(tzinfo=timezone.utc).isoformat()
        except ValueError:
            pass
    return j_date({"v": value}, "v")


def fetch_kimi(credential, timeout):
    """GET {base}/usages → limits[].detail 是 5 小时窗口、usage 是周窗口，都给「剩余」"""
    key = credential.get("apiKey")
    source = credential.get("sourceName")
    if not key:
        return usage("kimi", False, error="Kimi API Key 未配置", source=source)
    url = (credential.get("baseUrl") or KIMI_USAGE_BASE).rstrip("/") + "/usages"
    try:
        status, payload = http_json("GET", url,
                                    {"Authorization": f"Bearer {key}",
                                     "Accept": "application/json"}, timeout)
    except ConnectionError as e:
        return usage("kimi", False, error=str(e), source=source)
    if not isinstance(payload, dict):
        return usage("kimi", False, error=f"Kimi: 响应解析失败 (HTTP {status})", source=source)
    error = payload.get("error")
    if isinstance(error, dict):
        return usage("kimi", False,
                     error=f"Kimi: {j_str(error, 'message') or f'HTTP {status}'}", source=source)

    def parse_window(node):
        if not isinstance(node, dict):
            return None
        limit = j_num(node, "limit") or 0
        remaining = j_num(node, "remaining") or 0
        if limit <= 0:
            return None
        return (max(limit - remaining, 0.0), limit,
                j_date(node, "resetTime", "resetAt"))

    windows = []
    limits = payload.get("limits")
    if isinstance(limits, list):
        for limit in limits:
            parsed = parse_window(limit.get("detail") if isinstance(limit, dict) else None)
            if parsed:
                used, total, reset = parsed
                windows.append(quota_window(W_5H, used / total * 100, used=used,
                                            total=total, unit="次", reset_time=reset))
                break
    parsed = parse_window(payload.get("usage"))
    if parsed:
        used, total, reset = parsed
        windows.append(quota_window(W_7D, used / total * 100, used=used,
                                    total=total, unit="次", reset_time=reset))
    if not windows:
        return usage("kimi", False,
                     error="Kimi: 无用量数据（可能是 Key 无 Coding Plan）", source=source)
    return usage("kimi", True, windows=windows, subtitle="Coding Plan", source=source)


def fetch_minimax(credential, timeout):
    """GET /v1/api/openplatform/coding_plan/remains → 剩余百分比，已用 = 100 - 剩余。

    model_remains[] 只取 model_name == "general"；周桶靠 current_weekly_status 区分
    （1 计时 / 2 已耗尽 / 3 无周限额 → 跳过 3）。"""
    key = credential.get("apiKey")
    source = credential.get("sourceName")
    if not key:
        return usage("minimax", False, error="MiniMax API Key 未配置", source=source)
    host = "api.minimax.io" if "minimax.io" in (credential.get("baseUrl") or "").lower() \
        else "api.minimaxi.com"
    url = f"https://{host}/v1/api/openplatform/coding_plan/remains"
    try:
        status, payload = http_json("GET", url,
                                    {"Authorization": f"Bearer {key}",
                                     "Content-Type": "application/json"}, timeout)
    except ConnectionError as e:
        return usage("minimax", False, error=str(e), source=source)
    if not isinstance(payload, dict):
        return usage("minimax", False, error=f"MiniMax: 响应解析失败 (HTTP {status})", source=source)
    base_resp = payload.get("base_resp")
    if isinstance(base_resp, dict):
        code = base_resp.get("status_code")
        if code not in (0, None):
            return usage("minimax", False,
                         error=f"MiniMax: {base_resp.get('status_msg') or '未知错误'}（code {code}）",
                         source=source)
    items = payload.get("model_remains")
    general = next((i for i in (items or [])
                    if isinstance(i, dict) and j_str(i, "model_name") == "general"), None)
    if general is None:
        return usage("minimax", False,
                     error="MiniMax: 响应中没有 general 模型额度", source=source)

    windows = []
    remaining = j_num(general, "current_interval_remaining_percent")
    if remaining is not None:
        windows.append(quota_window(W_5H, max(0.0, min(100.0, 100 - remaining)),
                                    reset_time=j_date(general, "end_time")))
    weekly_status = j_int(general, "current_weekly_status")
    remaining = j_num(general, "current_weekly_remaining_percent")
    if weekly_status in (1, 2) and remaining is not None:
        windows.append(quota_window(W_7D, max(0.0, min(100.0, 100 - remaining)),
                                    reset_time=j_date(general, "weekly_end_time")))
    if not windows:
        return usage("minimax", False, error="MiniMax: 无窗口数据", source=source)
    return usage("minimax", True, windows=windows, subtitle="Coding Plan", source=source)


def fetch_zenmux(credential, timeout):
    """额度端点就是用户配置的 base_url；usage_percentage 实测是 0-1 分数"""
    key = credential.get("apiKey")
    source = credential.get("sourceName")
    if not key:
        return usage("zenmux", False, error="ZenMux API Key 未配置", source=source)
    url = credential.get("baseUrl") or ZENMUX_DEFAULT_BASE
    try:
        status, payload = http_json("GET", url,
                                    {"Authorization": f"Bearer {key}",
                                     "Accept": "application/json"}, timeout)
    except ConnectionError as e:
        return usage("zenmux", False, error=str(e), source=source)
    if not isinstance(payload, dict):
        return usage("zenmux", False, error=f"ZenMux: 响应解析失败 (HTTP {status})", source=source)
    if payload.get("success") is not True:
        return usage("zenmux", False,
                     error=f"ZenMux: {j_str(payload, 'message') or '未知错误'}", source=source)
    data = payload.get("data")
    if not isinstance(data, dict):
        return usage("zenmux", False, error="ZenMux: 响应缺少 data 字段", source=source)

    found = [(label, data[key]) for key, label in (("quota_5_hour", W_5H), ("quota_7_day", W_7D))
             if isinstance(data.get(key), dict) and j_num(data[key], "usage_percentage") is not None]
    if not found:
        return usage("zenmux", False,
                     error="ZenMux: 响应中没有 5 小时 / 7 天窗口", source=source)
    values = [j_num(node, "usage_percentage") or 0 for _, node in found]
    fraction = all(0 <= v <= 1 for v in values) and any(v > 0 for v in values)

    windows = []
    for label, node in found:
        percent = (j_num(node, "usage_percentage") or 0) * 100 if fraction \
            else (j_num(node, "usage_percentage") or 0)
        max_usd = j_num(node, "max_value_usd")
        windows.append(quota_window(
            label, max(0.0, min(100.0, percent)),
            used=j_num(node, "used_value_usd"), total=max_usd,
            unit="USD" if max_usd is not None else None,
            reset_time=j_date(node, "resets_at", "resetAt")))
    plan = data.get("plan")
    tier = (j_str(plan, "tier") if isinstance(plan, dict) else None) \
        or j_str(data, "plan_name") or "Token Plan"
    return usage("zenmux", True, windows=windows, subtitle=tier, source=source)


def fetch_ollama_cloud(credential, timeout):
    """GET /api/balance → 新套餐 allowance_usd/balance_usd，老套餐 session/weekly.remaining_percent"""
    key = credential.get("apiKey")
    source = credential.get("sourceName")
    if not key:
        return usage("ollama-cloud", False, error="Ollama Cloud API Key 未配置", source=source)
    try:
        status, payload = http_json("GET", OLLAMA_BALANCE_URL,
                                    {"Authorization": f"Bearer {key}",
                                     "Accept": "application/json"}, timeout)
    except ConnectionError as e:
        return usage("ollama-cloud", False, error=str(e), source=source)
    if not isinstance(payload, dict):
        return usage("ollama-cloud", False,
                     error=f"Ollama Cloud: 响应解析失败 (HTTP {status})", source=source)
    included = payload.get("included")
    if not isinstance(included, dict):
        return usage("ollama-cloud", False,
                     error="Ollama Cloud: 响应缺少 included 字段", source=source)

    allowance = j_num(included, "allowance_usd")
    balance = j_num(included, "balance_usd")
    if allowance is not None and allowance > 0 and balance is not None:
        used = max(0.0, min(allowance, allowance - balance))
        window = quota_window(W_MONTH, used / allowance * 100, used=used,
                              total=allowance, unit="USD",
                              reset_time=j_date(included.get("period") or {}, "until", "to"))
        return usage("ollama-cloud", True, windows=[window], subtitle="Cloud", source=source)
    if allowance is not None and allowance <= 0:
        return usage("ollama-cloud", False,
                     error="Ollama Cloud: 该账户没有套餐额度（按量付费）", source=source)

    windows = []
    for key, label in (("session", W_5H), ("weekly", W_7D)):
        node = included.get(key)
        if not isinstance(node, dict):
            continue
        remaining = j_num(node, "remaining_percent")
        if remaining is None:
            continue
        windows.append(quota_window(label, max(0.0, min(100.0, 100 - remaining)),
                                    reset_time=j_date(node, "resets_at", "resetAt")))
    if not windows:
        return usage("ollama-cloud", False,
                     error="Ollama Cloud: 响应形态无法识别", source=source)
    return usage("ollama-cloud", True, windows=windows, subtitle="Cloud", source=source)


def fetch_mimo_token_plan(credential, timeout):
    """GET /v1/platform/token_plan → quota.total_credits/used_credits，周期可月付可年付"""
    key = credential.get("apiKey")
    source = credential.get("sourceName")
    if not key:
        return usage("mimo-token-plan", False,
                     error="小米 MiMo Token Plan Key 未配置", source=source)
    try:
        status, payload = http_json("GET", MIMO_TOKEN_PLAN_URL,
                                    {"Authorization": f"Bearer {key}",
                                     "Accept": "application/json"}, timeout)
    except ConnectionError as e:
        return usage("mimo-token-plan", False, error=str(e), source=source)
    if not isinstance(payload, dict):
        return usage("mimo-token-plan", False,
                     error=f"小米 MiMo: 响应解析失败 (HTTP {status})", source=source)
    error = payload.get("error")
    if isinstance(error, dict):
        return usage("mimo-token-plan", False,
                     error=f"小米 MiMo: {j_str(error, 'message') or f'HTTP {status}'}",
                     source=source)
    quota = payload.get("quota")
    total = j_num(quota, "total_credits") if isinstance(quota, dict) else None
    if total is None or total <= 0:
        return usage("mimo-token-plan", False,
                     error="小米 MiMo: 该 Key 没有 Token Plan 额度（需 tp- 开头的 Key）",
                     source=source)
    used = j_num(quota, "used_credits")
    if used is None:
        remaining = j_num(quota, "remaining_credits")
        if remaining is None:
            return usage("mimo-token-plan", False,
                         error="小米 MiMo: quota 里既无 used_credits 也无 remaining_credits",
                         source=source)
        used = total - remaining
    period = payload.get("period") or {}
    window = quota_window(W_CREDITS, max(0.0, min(100.0, used / total * 100)),
                          used=used, total=total, unit="积分",
                          reset_time=_mimo_period_time(
                              period.get("end_at") if isinstance(period, dict) else None))
    plan_code = j_str(payload, "plan_code") or "Token Plan"
    return usage("mimo-token-plan", True, windows=[window],
                 subtitle=plan_code, source=source)


FETCHERS = {"volcengine": fetch_volc, "zhipu": fetch_zhipu,
            "deepseek": fetch_deepseek, "opencode-go": fetch_opencode,
            "commandcode": fetch_commandcode, "kimi": fetch_kimi,
            "minimax": fetch_minimax, "zenmux": fetch_zenmux,
            "ollama-cloud": fetch_ollama_cloud, "mimo-token-plan": fetch_mimo_token_plan,
            "mimo-balance": fetch_mimo_balance}


def fetch_all(credentials, timeout=DEFAULT_TIMEOUT):
    with concurrent.futures.ThreadPoolExecutor(max_workers=len(credentials) or 1) as pool:
        return list(pool.map(lambda c: _fetch_with_fallback(c, timeout), credentials))


def _fetch_with_fallback(credential, timeout):
    """首选凭据失败时依次尝试同家的其它 provider 记录（同一 key 可能已换）。"""
    result = FETCHERS[credential["kind"]](credential, timeout)
    for alt in credential.get("alternates") or []:
        if result["ok"]:
            break
        alt_result = FETCHERS[alt["kind"]](alt, timeout)
        if alt_result["ok"]:
            return alt_result
    return result


# ---------------------------------------------------------------------------
# 快照


def save_snapshot(results):
    try:
        _write_private_text(
            SNAPSHOT_FILE, json.dumps(results, ensure_ascii=False, indent=2))
    except OSError:
        pass


# ---------------------------------------------------------------------------
# 警戒（对应 App 设置页的阈值通知；toast 走 PowerShell WinRT，无需装模块）

DEFAULT_ALERTS = {"volc": 80.0, "zhipu": 80.0, "deepseek": 10.0,
                  "opencode": 80.0, "commandcode": 80.0,
                  "kimi": 80.0, "minimax": 80.0, "zenmux": 80.0,
                  "ollama": 80.0, "mimo": 80.0}


def parse_alert_spec(spec):
    thresholds = dict(DEFAULT_ALERTS)
    for part in spec.split(","):
        part = part.strip()
        if not part:
            continue
        key, _, value = part.partition("=")
        key = key.strip().lower()
        if key not in thresholds:
            raise SystemExit(f"未知警戒项: {key}（可选 "
                             + "/".join(DEFAULT_ALERTS) + "）")
        try:
            thresholds[key] = float(value)
        except ValueError:
            raise SystemExit(f"警戒阈值无效: {part}")
    return thresholds


THRESHOLD_KEY = {"volcengine": "volc", "zhipu": "zhipu",
                 "opencode-go": "opencode", "commandcode": "commandcode",
                 "kimi": "kimi", "minimax": "minimax", "zenmux": "zenmux",
                 "ollama-cloud": "ollama", "mimo-token-plan": "mimo"}


def check_alerts(results, thresholds):
    alerts = []
    for result in results:
        kind = result["kind"]
        if kind == "deepseek":
            limit = thresholds["deepseek"]
            balance = result.get("balance")
            if result["ok"] and balance is not None and balance <= limit:
                alerts.append((kind, f"DeepSeek 余额 ¥{balance:g} ≤ ¥{limit:g}"))
        else:
            key = THRESHOLD_KEY.get(kind)
            if key is None:
                continue
            limit = thresholds[key]
            for w in result.get("windows", []):
                if w["percent"] >= limit:
                    alerts.append((kind, f"{DISPLAY_NAME[kind]} {w['name']}窗口 "
                                          f"使用率 {fmt_pct(w['percent'])}% ≥ {fmt_pct(limit)}%"))
    return alerts


def toast(title, body):
    if os.name != "nt":
        return
    try:
        script = (
            "[Windows.UI.Notifications.ToastNotificationManager, Windows.UI.Notifications,"
            " ContentType=WindowsRuntime] | Out-Null;"
            "$t=[Windows.UI.Notifications.ToastNotificationManager]::GetTemplateContent("
            "[Windows.UI.Notifications.ToastTemplateType]::ToastText02);"
            "$x=$t.GetElementsByTagName('text');"
            "[void]$x.Item(0).AppendChild($t.CreateTextNode('" + title.replace("'", "''") + "'));"
            "[void]$x.Item(1).AppendChild($t.CreateTextNode('" + body.replace("'", "''") + "'));"
            "[Windows.UI.Notifications.ToastNotificationManager]::CreateToastNotifier("
            "'{1AC14E77-02E7-4E5D-B744-2EB1AE5198B7}\\WindowsPowerShell\\v1.0\\powershell.exe')"
            ".Show([Windows.UI.Notifications.ToastNotification]::new($t))"
        )
        subprocess.run(["powershell", "-NoProfile", "-Command", script],
                       capture_output=True, timeout=15)
    except (OSError, subprocess.SubprocessError):
        pass


# ---------------------------------------------------------------------------
# 渲染


class Style:
    def __init__(self, enabled):
        self.enabled = enabled

    def _c(self, code, text):
        return f"\033[{code}m{text}\033[0m" if self.enabled else text

    def green(self, t): return self._c("32", t)
    def yellow(self, t): return self._c("33", t)
    def red(self, t): return self._c("31", t)
    def dim(self, t): return self._c("90", t)
    def bold(self, t): return self._c("1", t)


def fmt_pct(p):
    return ("%.1f" % p).rstrip("0").rstrip(".")


def fmt_num(v):
    if v is None:
        return "--"
    if abs(v) >= 1e6:
        return f"{v/1e6:.2f}M"
    if v % 1:
        return ("%.2f" % v).rstrip("0").rstrip(".")
    return f"{int(v):,}"


def display_width(s):
    return sum(2 if ord(c) > 0x2E80 else 1 for c in s)


def pad(s, width):
    return s + " " * max(0, width - display_width(s))


def level_color(style, percent):
    return style.red if percent >= 85 else style.yellow if percent >= 60 else style.green


def render_bar(style, percent, width=18):
    filled = max(0, min(width, round(percent / 100 * width)))
    bar = "█" * filled + "░" * (width - filled)
    return level_color(style, percent)(bar)


def render(results, style, credentials, thresholds):
    lines = []
    header_time = datetime.now().strftime("%Y-%m-%d %H:%M:%S")
    lines.append(style.bold(f"== QuotaBar ({header_time}) =="))
    lines.append(style.dim(
        f"凭据: cc-switch 数据库{' + 手动覆盖' if any(c.get('sourceName') == '手动配置' for c in credentials) else ''}"
        f" · 警戒: 火山≥{fmt_pct(thresholds['volc'])}% 智谱≥{fmt_pct(thresholds['zhipu'])}%"
        f" Kimi≥{fmt_pct(thresholds['kimi'])}% MM≥{fmt_pct(thresholds['minimax'])}%"
        f" ZM≥{fmt_pct(thresholds['zenmux'])}% OC≥{fmt_pct(thresholds['opencode'])}%"
        f" CC≥{fmt_pct(thresholds['commandcode'])}% Olla≥{fmt_pct(thresholds['ollama'])}%"
        f" MiMo≥{fmt_pct(thresholds['mimo'])}%"
        f" 余额≤¥{fmt_pct(thresholds['deepseek'])}"))
    lines.append("")

    for result in results:
        kind = result["kind"]
        name = clean_text(DISPLAY_NAME.get(kind, kind))
        source = style.dim(f"  [{clean_text(result.get('sourceName')) or '-'}]")
        if not result["ok"]:
            lines.append(style.red(f"❌ {name}: {clean_text(result.get('errorMessage')) or '查询失败'}") + source)
            lines.append("")
            continue
        subtitle = clean_text(result.get("subtitle")) or ""
        lines.append(style.bold(f"● {name} · {subtitle}") + source)
        if kind == "deepseek":
            balance = result.get("balance") or 0
            currency = clean_text(result.get("currency")) or "CNY"
            symbol = "¥" if currency.upper() == "CNY" else ""
            color = style.red if balance <= thresholds["deepseek"] else style.green
            state = result.get("isAvailable")
            state_text = "" if state is None else ("  状态: 可用" if state else "  状态: 不可用")
            lines.append(f"  余额 {color(f'{symbol}{balance:g} {currency}')}{state_text}")
        else:
            if result.get("balance") is not None:
                balance_unit = clean_text(result.get("balanceUnit"))
                if balance_unit:
                    # CommandCode：余额是 credits，不是美元
                    lines.append(f"  余额 {fmt_num(result['balance'])} {balance_unit}")
                else:
                    currency = (clean_text(result.get("currency")) or "USD").upper()
                    symbol = {"CNY": "¥", "USD": "$"}.get(currency, currency + " ")
                    lines.append(f"  余额 {symbol}{result['balance']:.2f}")
            for w in sorted(result.get("windows", []), key=window_display_order):
                color = level_color(style, w["percent"])
                reset_text = ""
                if w["resetTime"]:
                    try:
                        reset = datetime.fromisoformat(w["resetTime"])
                        reset_text = f"  重置 {reset.strftime('%m-%d %H:%M')}"
                    except ValueError:
                        pass
                lines.append(f"  {pad(w['name'], 6)}{render_bar(style, w['percent'])}"
                             f"  {color(fmt_pct(w['percent']) + '%')}{reset_text}")
                detail = []
                remaining = window_remaining(w)
                unit = w.get("unit") or ""
                # ASCII 单位（USD / credits）前留空格；中文单位（积分 / 次）紧跟数字
                unit_text = f" {unit}" if unit and unit.isascii() else unit
                if remaining is not None:
                    detail.append(f"剩余 {fmt_num(remaining)}{unit_text}")
                if w.get("used") is not None and w.get("total") is not None:
                    detail.append(f"已用 {fmt_num(w['used'])}/{fmt_num(w['total'])}{unit_text}")
                if detail:
                    lines.append("       " + style.dim(" · ".join(detail)))
        lines.append("")
    return "\n".join(lines)


def masked(secret):
    if not secret:
        return "✗"
    if len(secret) <= 10:
        return "✓"
    return f"{secret[:6]}…{secret[-4:]} ({len(secret)}字符)"


def credential_brief(c):
    kind = c["kind"]
    if kind == "volcengine":
        return f"AK {masked(c.get('accessKey'))} / SK {masked(c.get('secretKey'))} · {c.get('region')}"
    if kind == "zhipu":
        return f"apiKey {masked(c.get('apiKey'))}"
    if kind in ("opencode-go", "commandcode", "kimi", "minimax",
                "ollama-cloud", "mimo-token-plan"):
        return f"apiKey {masked(c.get('apiKey'))}"
    if kind == "zenmux":
        return f"apiKey {masked(c.get('apiKey'))} · {clean_text(c.get('baseUrl'))}"
    return f"token {masked(c.get('bearerToken'))}"


# ---------------------------------------------------------------------------
# CLI


def run_once(args, style, thresholds, prev_over=None):
    credentials = load_credentials(no_db=args.no_db)
    if not credentials:
        print("❌ 未识别到任何凭据：cc-switch 数据库无匹配，也未配置手动 Key")
        print("   手动配置示例: api_usage.py --set-zhipu <apiKey>")
        return 2
    results = fetch_all(credentials, timeout=args.timeout)
    save_snapshot(results)

    if args.json:
        print(json.dumps(results, ensure_ascii=False, indent=2))
        failed = sum(1 for r in results if not r["ok"])
        return 2 if failed else 0

    print(render(results, style, credentials, thresholds))

    alerts = check_alerts(results, thresholds)
    over_kinds = {kind for kind, _ in alerts}
    fired = []
    for kind, message in alerts:
        if prev_over is None or not prev_over.get(kind):
            fired.append(message)
        if prev_over is not None:
            prev_over[kind] = kind in over_kinds
    if prev_over is not None:  # watch 模式：回落时清除记忆，下次再越线会重新提醒
        for kind in list(prev_over):
            if kind not in over_kinds:
                prev_over[kind] = False
    if fired:
        print(style.red("⚠ 警戒:"))
        for message in fired:
            print(style.red(f"  · {message}"))
        if args.toast:
            toast("API 用量警戒", "\n".join(fired))
    failed = sum(1 for r in results if not r["ok"])
    return 2 if failed else 0


def handle_set_commands(args):
    if not (args.set_volc or args.set_zhipu or args.set_deepseek or args.clear_manual):
        return False
    manual = [c for c in load_manual() if c.get("sourceName") == "手动配置"]

    def replace(entry):
        for i, c in enumerate(manual):
            if c["kind"] == entry["kind"]:
                manual[i] = entry
                return
        manual.append(entry)

    if args.clear_manual:
        target = args.clear_manual
        aliases = {"volc": "volcengine", "zhipu": "zhipu", "deepseek": "deepseek"}
        if target == "all":
            manual = []
        else:
            kind = aliases.get(target)
            if not kind:
                raise SystemExit(f"未知项: {target}（可选 volc/zhipu/deepseek/all）")
            manual = [c for c in manual if c["kind"] != kind]
    if args.set_volc:
        ak, sk = args.set_volc
        replace({"kind": "volcengine", "sourceName": "手动配置",
                 "accessKey": ak, "secretKey": sk,
                 "region": args.set_region or "cn-beijing"})
    if args.set_zhipu:
        replace({"kind": "zhipu", "sourceName": "手动配置",
                 "apiKey": args.set_zhipu,
                 "baseUrl": args.set_zhipu_base_url
                 or "https://open.bigmodel.cn/api/monitor/usage/quota/limit"})
    if args.set_deepseek:
        replace({"kind": "deepseek", "sourceName": "手动配置",
                 "bearerToken": args.set_deepseek})
    save_manual(manual)

    if manual:
        print(f"手动凭据已保存 → {MANUAL_FILE}")
        for c in manual:
            print(f"  {DISPLAY_NAME[c['kind']]}: {credential_brief(c)}")
    else:
        print("手动凭据已清空")
    return bool(args.set_volc or args.set_zhipu or args.set_deepseek or args.clear_manual)


def main():
    parser = argparse.ArgumentParser(
        description="QuotaBar（Windows 版）：火山方舟 / 智谱 GLM / DeepSeek / OpenCode Go / CommandCode 用量查询",
        formatter_class=argparse.RawDescriptionHelpFormatter,
        epilog="示例:\n"
               "  api_usage.py                 查询一次并打印\n"
               "  api_usage.py --watch 300     每 5 分钟自动刷新（含警戒 toast）\n"
               "  api_usage.py --json          输出 JSON（快照也存 ~/.api-usage-show/snapshot.json）\n"
               "  api_usage.py --set-zhipu <key>   手动配置智谱 Key（覆盖 cc-switch 识别）\n"
               "  api_usage.py --alert volc=90,zhipu=85,deepseek=20   自定义警戒阈值")
    parser.add_argument("--json", action="store_true", help="输出 JSON 而非表格")
    parser.add_argument("--watch", nargs="?", const=300, type=int, metavar="秒",
                        help="循环刷新（默认 300 秒；Ctrl+C 退出）")
    parser.add_argument("--list", action="store_true", help="只列出识别到的凭据（脱敏）")
    parser.add_argument("--no-db", action="store_true", help="跳过 cc-switch 数据库，仅用手动 Key")
    parser.add_argument("--timeout", type=int, default=DEFAULT_TIMEOUT, metavar="秒",
                        help="单请求超时（默认 12）")
    parser.add_argument("--alert", default=None, metavar="规格",
                        help="警戒阈值，如 volc=80,zhipu=80,deepseek=10,kimi=80,minimax=80,"
                             "zenmux=80,opencode=80,commandcode=80,ollama=80,mimo=80")
    parser.add_argument("--no-toast", dest="toast", action="store_false",
                        help="越线时只打印，不发 Windows 通知")
    parser.add_argument("--no-color", dest="color", action="store_false",
                        help="禁用 ANSI 颜色")
    parser.add_argument("--set-volc", nargs=2, metavar=("AK", "SK"), help="手动配置火山凭据")
    parser.add_argument("--set-zhipu", metavar="KEY", help="手动配置智谱 apiKey")
    parser.add_argument("--set-zhipu-base-url", metavar="URL", help="智谱查询端点（默认 CN）")
    parser.add_argument("--set-deepseek", metavar="KEY", help="手动配置 DeepSeek API key")
    parser.add_argument("--set-region", metavar="REGION", help="火山 region（默认 cn-beijing）")
    parser.add_argument("--clear-manual", metavar="项", help="清除手动凭据: volc/zhipu/deepseek/all")
    args = parser.parse_args()

    thresholds = parse_alert_spec(args.alert) if args.alert else dict(DEFAULT_ALERTS)
    # pythonw 常驻（无控制台）时 sys.stdout 为 None，print 可用但 isatty 需保护
    style = Style(args.color and sys.stdout is not None and sys.stdout.isatty())
    if os.name == "nt":
        try:
            os.system("")  # 请求 conhost 启用 ANSI/VT 处理
        except OSError:
            pass

    if handle_set_commands(args):
        return 0

    if args.list:
        credentials = load_credentials(no_db=args.no_db)
        if not credentials:
            print("未识别到凭据")
            return 1
        print(f"cc-switch 数据库: {CC_SWITCH_DB}" + style.dim("（只读）"))
        for c in credentials:
            print(f"  {DISPLAY_NAME[c['kind']]}  ← {c['sourceName']}: {credential_brief(c)}")
        return 0

    if args.watch is not None:
        if args.watch < 10:
            raise SystemExit("--watch 间隔过短（最小 10 秒）")
        prev_over = {}
        try:
            while True:
                print("\033[2J\033[H", end="")
                run_once(args, style, thresholds, prev_over)
                time.sleep(args.watch)
        except KeyboardInterrupt:
            print("\n已停止")
        return 0

    return run_once(args, style, thresholds)


if __name__ == "__main__":
    try:
        sys.exit(main())
    except KeyboardInterrupt:
        sys.exit(130)
