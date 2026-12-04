#!/usr/bin/env python3
"""Local computer-use MCP bridge for OpenCode (Linux).

The Debian sibling of computer-use-mcp.py: same tools, same vision flow,
different hands and eyes. Exposes desktop tools to any MCP client
(OpenCode):

  * Direct input tools (click_at, type_text, key_press, scroll) drive the
    mouse and keyboard through ydotool (/dev/uinput, works on Wayland and
    X11). No model involved.
  * Vision tools (find_element, click_element, describe_screen, do_action)
    screenshot the primary display, send the PNG to a local UI-TARS model
    served by llama.cpp (default http://127.0.0.1:8081/v1), and act on the
    coordinates it returns. The calling model never sees the image; it gets
    coordinates and status text back, so a text-only model can drive it.

This is a plugin, not a separate mode: the bridge is registered in
OpenCode's config next to the other MCP servers, and the vision server is
started by the bridge itself on the first vision call, then stopped when
the bridge exits. The one hard limit is the 16GB card: the vision model
can only start while the coding server is stopped, because the coder
holds nearly all of the VRAM. When the coding server is up, vision calls
say so instead of failing obscurely; the direct input tools keep working
either way.

Screenshots: spectacle (KDE) first, then grim (wlroots), then scrot
(X11). Input: ydotool, with ydotoold started by the bridge if it is not
running. Wheel scroll has no ydotool command in the Debian build, so on
Wayland the scroll tool reports that honestly (PageUp/PageDown via
key_press still work); on X11 it uses xdotool wheel buttons when present.

Standard library only. Linux only.
Protocol: newline-delimited JSON-RPC 2.0 on stdio (the MCP stdio transport).
Nothing is printed to stdout except protocol messages; logs go to stderr.
"""

import atexit
import base64
import io
import json
import os
import re
import shutil
import struct
import subprocess
import sys
import tempfile
import time
import urllib.error
import urllib.request

BASE_URL = os.environ.get("UITARS_BASE_URL", "http://127.0.0.1:8081/v1").rstrip("/")
MODEL = os.environ.get("UITARS_MODEL", "ui-tars-1.5-7b")
CODING_HEALTH_URL = os.environ.get("CODING_HEALTH_URL", "http://127.0.0.1:8080/health")
AUTOSTART = os.environ.get("COMPUTER_USE_AUTOSTART", "1") != "0"
VISION_REPO = os.environ.get("UITARS_REPO", "Mungert/UI-TARS-1.5-7B-GGUF:Q4_K_M")
INSTALL_ROOT = os.environ.get(
    "LOCAL_AGENT_ROOT", os.path.expanduser("~/.local/share/local-agent"))
LLAMA_SERVER = os.environ.get(
    "LLAMA_SERVER", os.path.join(INSTALL_ROOT, "llama.cpp", "build", "bin", "llama-server"))


def log(*args):
    print("[computer-use-mcp-linux]", *args, file=sys.stderr, flush=True)


# --------------------------------------------------------------------------
# ydotool: the hands. ydotoold must be running; start it if it is not.
# --------------------------------------------------------------------------

_ydotoold_proc = None


def _run(cmd, timeout=15, input_text=None):
    return subprocess.run(cmd, capture_output=True, text=True,
                          timeout=timeout, input=input_text)


def _ydotool_ready():
    # Button 0x00 "chooses the left button but does nothing" (ydotool(1)):
    # a perfect no-op probe for daemon reachability.
    try:
        return _run(["ydotool", "click", "0x00"], timeout=5).returncode == 0
    except Exception:
        return False


def ensure_ydotool():
    global _ydotoold_proc
    if shutil.which("ydotool") is None:
        raise RuntimeError(
            "ydotool is not installed. setup-debian.sh installs it "
            "(apt install ydotool); install it and retry.")
    if _ydotool_ready():
        return
    if shutil.which("ydotoold") is not None and _ydotoold_proc is None:
        log("starting ydotoold")
        try:
            _ydotoold_proc = subprocess.Popen(
                ["ydotoold"], stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL, start_new_session=True)
        except Exception as exc:
            log(f"ydotoold failed to start: {exc}")
        for _ in range(20):
            time.sleep(0.25)
            if _ydotool_ready():
                return
    raise RuntimeError(
        "ydotool cannot reach ydotoold. The daemon needs access to "
        "/dev/uinput: add yourself to the input group once "
        "(sudo usermod -aG input $USER, then log back in) or start the "
        "packaged service (sudo systemctl start ydotoold) and retry.")


def _ydotool(*args, input_text=None):
    ensure_ydotool()
    res = _run(["ydotool", *args], timeout=30, input_text=input_text)
    if res.returncode != 0:
        raise RuntimeError(
            f"ydotool {' '.join(args[:2])} failed: {res.stderr.strip()[:200]}")
    return res


def move_mouse(x, y):
    _ydotool("mousemove", "--absolute", str(int(x)), str(int(y)))


def cursor_pos():
    # Wayland has no global cursor query. On X11, xdotool can answer.
    if os.environ.get("XDG_SESSION_TYPE") == "x11" and shutil.which("xdotool"):
        try:
            out = _run(["xdotool", "getmouselocation", "--shell"],
                       timeout=5).stdout
            mx = re.search(r"^X=(\d+)", out, re.M)
            my = re.search(r"^Y=(\d+)", out, re.M)
            if mx and my:
                return int(mx.group(1)), int(my.group(1))
        except Exception:
            pass
    return None


_BUTTON_CODES = {"left": "0xC0", "right": "0xC1", "middle": "0xC2"}


def click_at(x, y, button="left", clicks=1):
    move_mouse(x, y)
    time.sleep(0.05)
    code = _BUTTON_CODES.get(button, _BUTTON_CODES["left"])
    for _ in range(max(1, int(clicks))):
        _ydotool("click", code)
        time.sleep(0.06)
    time.sleep(0.15)


def scroll(direction, amount, x=None, y=None):
    clicks = max(1, min(int(amount), 50))
    # The Debian ydotool build has no wheel command (see ydotool(1): only
    # type, key, mousemove, click). On X11, xdotool wheel buttons work.
    if os.environ.get("XDG_SESSION_TYPE") == "x11" and shutil.which("xdotool"):
        if x is not None and y is not None:
            _run(["xdotool", "mousemove", str(int(x)), str(int(y))], timeout=5)
            time.sleep(0.05)
        button = "4" if direction == "up" else "5"
        _run(["xdotool", "click", "--repeat", str(clicks), button], timeout=10)
        time.sleep(0.1)
        return
    raise RuntimeError(
        "wheel scroll is not available on Wayland with the Debian ydotool "
        "build (it has no wheel command). Use computer_key_press with "
        "'pagedown'/'pageup', or click the scrollbar with "
        "computer_click_at.")


# Evdev keycodes (linux/input-event-codes.h), US layout.
KEYCODES = {
    "esc": 1, "escape": 1,
    "1": 2, "2": 3, "3": 4, "4": 5, "5": 6, "6": 7, "7": 8, "8": 9,
    "9": 10, "0": 11, "-": 12, "=": 13, "backspace": 14, "tab": 15,
    "q": 16, "w": 17, "e": 18, "r": 19, "t": 20, "y": 21, "u": 22,
    "i": 23, "o": 24, "p": 25, "[": 26, "]": 27, "enter": 28, "return": 28,
    "ctrl": 29, "control": 29,
    "a": 30, "s": 31, "d": 32, "f": 33, "g": 34, "h": 35, "j": 36,
    "k": 37, "l": 38, ";": 39, "'": 40, "`": 41, "shift": 42, "\\": 43,
    "z": 44, "x": 45, "c": 46, "v": 47, "b": 48, "n": 49, "m": 50,
    ",": 51, ".": 52, "/": 53,
    "alt": 56, "space": 57, "capslock": 58,
    "home": 102, "up": 103, "pageup": 104, "left": 105, "right": 106,
    "end": 107, "down": 108, "pagedown": 109, "insert": 110, "delete": 111,
    "del": 111, "win": 125, "windows": 125, "super": 125, "meta": 125,
}
KEYCODES.update({f"f{i}": 58 + i for i in range(1, 11)})
KEYCODES.update({"f11": 87, "f12": 88})


def key_press(keys):
    """Press a key or a '+' combo, e.g. 'enter', 'ctrl+l', 'alt+tab'."""
    tokens = [t for t in re.split(r"\+", keys) if t.strip()]
    if not tokens:
        raise RuntimeError("empty key press")
    if len(tokens) == 1 and len(tokens[0].strip()) == 1 and tokens[0].strip().isprintable():
        type_text(tokens[0].strip())
        return
    codes = []
    for tok in tokens:
        code = KEYCODES.get(tok.strip().lower())
        if code is None:
            raise RuntimeError(f"unknown key: {tok!r}")
        codes.append(code)
    events = [f"{c}:1" for c in codes] + [f"{c}:0" for c in reversed(codes)]
    _ydotool("key", *events)
    time.sleep(0.1)


def type_text(text):
    # --file - reads the text from stdin: no shell quoting, any characters.
    _ydotool("type", "--file", "-", input_text=text)
    time.sleep(0.05)


# --------------------------------------------------------------------------
# Screenshot: spectacle (KDE) -> grim (wlroots) -> scrot (X11).
# Returns (png_bytes, full_width, full_height). The PNG is downscaled to
# at most 1344 wide when Pillow is available, to keep vision tokens cheap;
# coordinates are always reported against the full display size.
# --------------------------------------------------------------------------

_screen_size_cache = None


def _png_size(data):
    if data[:8] != b"\x89PNG\r\n\x1a\n":
        raise RuntimeError("screenshot tool did not produce a PNG")
    width, height = struct.unpack(">II", data[16:24])
    return width, height


def take_screenshot():
    global _screen_size_cache
    fd, path = tempfile.mkstemp(suffix=".png", prefix="computer-use-")
    os.close(fd)
    try:
        errors = []
        done = False
        if shutil.which("spectacle"):
            res = _run(["spectacle", "-f", "-b", "-n", "-o", path], timeout=30)
            done = res.returncode == 0 and os.path.getsize(path) > 0
            if not done:
                errors.append(f"spectacle: {res.stderr.strip()[:120]}")
        if not done and shutil.which("grim"):
            res = _run(["grim", path], timeout=30)
            done = res.returncode == 0 and os.path.getsize(path) > 0
            if not done:
                errors.append(f"grim: {res.stderr.strip()[:120]}")
        if not done and shutil.which("scrot"):
            res = _run(["scrot", "-z", path], timeout=30)
            done = res.returncode == 0 and os.path.getsize(path) > 0
            if not done:
                errors.append(f"scrot: {res.stderr.strip()[:120]}")
        if not done:
            raise RuntimeError(
                "no screenshot tool worked (tried spectacle, grim, scrot). "
                "setup-debian.sh installs spectacle on KDE. "
                f"Details: {'; '.join(errors) or 'none of them are installed'}")
        with open(path, "rb") as fh:
            data = fh.read()
    finally:
        try:
            os.unlink(path)
        except OSError:
            pass
    width, height = _png_size(data)
    _screen_size_cache = (width, height)
    try:
        from PIL import Image
        if width > 1344:
            img = Image.open(io.BytesIO(data))
            img = img.resize((1344, round(height * 1344 / width)), Image.LANCZOS)
            buf = io.BytesIO()
            img.save(buf, format="PNG")
            data = buf.getvalue()
    except ImportError:
        pass  # full-size PNG still grounds correctly, it just costs more tokens
    return data, width, height


def screen_size():
    if _screen_size_cache is not None:
        return _screen_size_cache
    _, width, height = take_screenshot()
    return width, height


# --------------------------------------------------------------------------
# Vision model (UI-TARS served by llama.cpp on :8081)
# --------------------------------------------------------------------------

_vision_proc = None


def vision_up():
    try:
        req = urllib.request.Request(BASE_URL + "/models", method="GET")
        with urllib.request.urlopen(req, timeout=2) as resp:
            return resp.status == 200
    except Exception:
        return False


def _coding_server_up():
    try:
        with urllib.request.urlopen(CODING_HEALTH_URL, timeout=2) as resp:
            return resp.status == 200
    except Exception:
        return False


def _stop_vision():
    global _vision_proc
    if _vision_proc is not None and _vision_proc.poll() is None:
        _vision_proc.terminate()
        try:
            _vision_proc.wait(timeout=10)
        except Exception:
            _vision_proc.kill()
    _vision_proc = None


def ensure_vision():
    """Start the UI-TARS server if needed. It is a plugin convenience, not
    a mode: the bridge spawns it on the first vision call and stops it on
    exit. The 16GB card is the one hard limit (see the module docstring)."""
    global _vision_proc
    if vision_up():
        return
    if not AUTOSTART:
        raise RuntimeError(
            f"UI-TARS server is not answering at {BASE_URL} and autostart "
            "is off (COMPUTER_USE_AUTOSTART=0). Start a llama-server with "
            f"the UI-TARS model ({VISION_REPO}) on port 8081 and retry.")
    if _coding_server_up():
        raise RuntimeError(
            "the coding server is holding the GPU (port 8080 is healthy), "
            "and on a 16GB card the vision model cannot run alongside it. "
            "Stop the coding server (Ctrl+C in its terminal) and retry; "
            "the direct input tools keep working in the meantime.")
    if not os.path.isfile(LLAMA_SERVER):
        raise RuntimeError(
            f"llama-server not found at {LLAMA_SERVER}. Run "
            "setup-debian.sh first (or set LLAMA_SERVER).")
    log(f"starting UI-TARS server: {VISION_REPO}")
    log_dir = os.path.join(INSTALL_ROOT, "logs")
    os.makedirs(log_dir, exist_ok=True)
    log_file = open(os.path.join(log_dir, "vision-server.log"), "ab")
    _vision_proc = subprocess.Popen(
        [LLAMA_SERVER,
         "-hf", VISION_REPO,
         "--alias", MODEL,
         "--host", "127.0.0.1", "--port", "8081",
         "-c", "8192", "--jinja",
         "-ngl", "99",
         "-fa", "on",
         "--cache-type-k", "q4_0", "--cache-type-v", "q4_0"],
        stdout=log_file, stderr=log_file, start_new_session=True)
    atexit.register(_stop_vision)
    deadline = time.time() + 900  # first run downloads ~5GB
    while time.time() < deadline:
        if _vision_proc.poll() is not None:
            raise RuntimeError(
                "the vision server exited while loading. See "
                f"{os.path.join(log_dir, 'vision-server.log')}")
        if vision_up():
            log("UI-TARS server is up")
            return
        time.sleep(3)
    raise RuntimeError(
        "the vision server did not become ready in 15 minutes. See "
        f"{os.path.join(log_dir, 'vision-server.log')}")


def vision_chat(prompt, png_bytes, max_tokens=256):
    ensure_vision()
    b64 = base64.b64encode(png_bytes).decode("ascii")
    payload = {
        "model": MODEL,
        "temperature": 0.0,
        "max_tokens": max_tokens,
        "messages": [{
            "role": "user",
            "content": [
                {"type": "text", "text": prompt},
                {"type": "image_url",
                 "image_url": {"url": f"data:image/png;base64,{b64}"}},
            ],
        }],
    }
    req = urllib.request.Request(
        BASE_URL + "/chat/completions",
        data=json.dumps(payload).encode("utf-8"),
        headers={"Content-Type": "application/json",
                 "Authorization": "Bearer local"},
        method="POST",
    )
    try:
        with urllib.request.urlopen(req, timeout=180) as resp:
            data = json.loads(resp.read().decode("utf-8"))
    except urllib.error.URLError as exc:
        raise RuntimeError(f"UI-TARS server is not answering at {BASE_URL} ({exc}).")
    try:
        return data["choices"][0]["message"]["content"] or ""
    except (KeyError, IndexError, TypeError):
        raise RuntimeError(f"unexpected reply from the vision server: {data!r:.300}")


def parse_point(text, width, height):
    """Pull a point out of a UI-TARS reply. Coordinates are expected in the
    model's 0-1000 space; values above 1000 are treated as raw pixels."""
    pair = None
    m = re.search(r'"x"\s*:\s*(\d+(?:\.\d+)?)\s*,\s*"y"\s*:\s*(\d+(?:\.\d+)?)', text)
    if m:
        pair = (float(m.group(1)), float(m.group(2)))
    if pair is None:
        m = re.search(r"<point>\s*(\d+(?:\.\d+)?)[\s,]+(\d+(?:\.\d+)?)\s*</point>", text)
        if m:
            pair = (float(m.group(1)), float(m.group(2)))
    if pair is None:
        m = re.search(r"\(\s*(\d+(?:\.\d+)?)\s*,\s*(\d+(?:\.\d+)?)\s*\)", text)
        if m:
            pair = (float(m.group(1)), float(m.group(2)))
    if pair is None:
        nums = re.findall(r"\d+(?:\.\d+)?", text)
        if len(nums) >= 2:
            pair = (float(nums[0]), float(nums[1]))
    if pair is None:
        raise RuntimeError(f"could not find coordinates in the model reply: {text!r:.200}")
    x, y = pair
    px = round(x / 1000 * (width - 1)) if x <= 1000 else round(x)
    py = round(y / 1000 * (height - 1)) if y <= 1000 else round(y)
    return max(0, min(px, width - 1)), max(0, min(py, height - 1))


FIND_PROMPT = (
    "You are a GUI grounding model. Look at the screenshot and find the UI "
    "element described below. Respond with ONLY the center point of the "
    "element as JSON in 0-1000 coordinates, like {{\"x\": 500, \"y\": 500}}. "
    "No other text.\nElement: {desc}"
)

DESCRIBE_PROMPT = (
    "Describe the current screen for a coding agent that cannot see it. "
    "Name the active application or window, list the main visible UI "
    "elements with approximate locations in 0-1000 coordinates, and include "
    "any readable text that matters. Be concise."
)

ACTION_PROMPT = (
    "You are a computer-use agent looking at a screenshot. The task step "
    "to perform right now is:\n{instruction}\n\n"
    "Respond with exactly ONE action and nothing else, in one of these "
    "forms (coordinates are 0-1000):\n"
    "click(x, y)\n"
    "double_click(x, y)\n"
    "right_click(x, y)\n"
    "type(\"text to type\")\n"
    "hotkey(\"ctrl+l\")\n"
    "scroll(down, 3) or scroll(up, 3)\n"
    "wait(1)\n"
    "finished(\"short summary\")"
)


def find_element(description):
    png, width, height = take_screenshot()
    reply = vision_chat(FIND_PROMPT.format(desc=description), png, max_tokens=128)
    x, y = parse_point(reply, width, height)
    return x, y, reply.strip()


def do_one_action(instruction):
    png, width, height = take_screenshot()
    reply = vision_chat(ACTION_PROMPT.format(instruction=instruction), png,
                        max_tokens=256)
    text = reply.strip()
    low = text.lower()
    if "finished" in low or low.startswith("done"):
        m = re.search(r'finished\(\s*["\'](.*?)["\']\s*\)', text, re.S)
        return f"model reports the step is finished: {m.group(1) if m else text}"
    m = re.search(r"(double_click|right_click|click|type|hotkey|key|scroll|wait)\s*\(",
                  low)
    if not m:
        raise RuntimeError(f"could not parse an action from the model reply: {text!r:.200}")
    kind = m.group(1)
    if kind in ("click", "double_click", "right_click"):
        x, y = parse_point(text, width, height)
        button = "right" if kind == "right_click" else "left"
        clicks = 2 if kind == "double_click" else 1
        click_at(x, y, button=button, clicks=clicks)
        return f"did {kind} at pixel ({x}, {y})"
    if kind == "type":
        tm = re.search(r'type\(\s*["\'](.*?)["\']\s*\)', text, re.S)
        if not tm:
            raise RuntimeError(f"could not parse the text to type: {text!r:.200}")
        type_text(tm.group(1))
        return f"typed {tm.group(1)!r:.80}"
    if kind in ("hotkey", "key"):
        km = re.search(r'(?:hotkey|key)\(\s*["\'](.*?)["\']\s*\)', text, re.S)
        if not km:
            raise RuntimeError(f"could not parse the key combo: {text!r:.200}")
        key_press(km.group(1))
        return f"pressed {km.group(1)}"
    if kind == "scroll":
        direction = "up" if "up" in low else "down"
        nums = re.findall(r"\d+", text[m.end():])
        amount = int(nums[0]) if nums else 3
        scroll(direction, amount)
        return f"scrolled {direction} {amount}"
    if kind == "wait":
        nums = re.findall(r"\d+(?:\.\d+)?", text[m.end():])
        secs = min(float(nums[0]) if nums else 1.0, 10.0)
        time.sleep(secs)
        return f"waited {secs}s"
    raise RuntimeError(f"unhandled action kind: {kind}")


# --------------------------------------------------------------------------
# MCP tools
# --------------------------------------------------------------------------

TOOLS = [
    {
        "name": "computer_screen_info",
        "description": "Get the primary display size, the current cursor "
                       "position (X11 only), and whether the UI-TARS "
                       "vision server is up. Call this first if unsure "
                       "about the setup.",
        "inputSchema": {"type": "object", "properties": {}},
    },
    {
        "name": "computer_find_element",
        "description": "Find a UI element on screen by description using "
                       "the local UI-TARS vision model. Returns pixel "
                       "coordinates; does not click. The vision server "
                       "starts automatically when the GPU is free.",
        "inputSchema": {
            "type": "object",
            "properties": {
                "description": {"type": "string",
                                "description": "What to find, e.g. 'the Save button'"},
            },
            "required": ["description"],
        },
    },
    {
        "name": "computer_click_element",
        "description": "Find a UI element by description with the vision "
                       "model and click it. The vision server starts "
                       "automatically when the GPU is free.",
        "inputSchema": {
            "type": "object",
            "properties": {
                "description": {"type": "string"},
                "button": {"type": "string", "enum": ["left", "right", "middle"],
                           "default": "left"},
                "clicks": {"type": "integer", "default": 1},
            },
            "required": ["description"],
        },
    },
    {
        "name": "computer_click_at",
        "description": "Click at exact pixel coordinates on the primary "
                       "display.",
        "inputSchema": {
            "type": "object",
            "properties": {
                "x": {"type": "integer"}, "y": {"type": "integer"},
                "button": {"type": "string", "enum": ["left", "right", "middle"],
                           "default": "left"},
                "clicks": {"type": "integer", "default": 1},
            },
            "required": ["x", "y"],
        },
    },
    {
        "name": "computer_type_text",
        "description": "Type text at the current keyboard focus, as if "
                       "typed on a physical keyboard.",
        "inputSchema": {
            "type": "object",
            "properties": {"text": {"type": "string"}},
            "required": ["text"],
        },
    },
    {
        "name": "computer_key_press",
        "description": "Press a key or a '+' combo, e.g. 'enter', 'tab', "
                       "'ctrl+l', 'ctrl+shift+esc', 'alt+tab', 'super+r'.",
        "inputSchema": {
            "type": "object",
            "properties": {"keys": {"type": "string"}},
            "required": ["keys"],
        },
    },
    {
        "name": "computer_scroll",
        "description": "Scroll the mouse wheel, optionally at given pixel "
                       "coordinates. X11 only (the Debian ydotool build "
                       "has no wheel command on Wayland).",
        "inputSchema": {
            "type": "object",
            "properties": {
                "direction": {"type": "string", "enum": ["up", "down"]},
                "amount": {"type": "integer", "default": 3,
                           "description": "Wheel clicks, 1-50"},
                "x": {"type": "integer"}, "y": {"type": "integer"},
            },
            "required": ["direction"],
        },
    },
    {
        "name": "computer_describe_screen",
        "description": "Ask the vision model to describe what is on screen "
                       "right now (active app, main elements, readable "
                       "text). The vision server starts automatically "
                       "when the GPU is free.",
        "inputSchema": {"type": "object", "properties": {}},
    },
    {
        "name": "computer_do_action",
        "description": "Perform ONE computer-use step for a plain-language "
                       "instruction: the vision model looks at the screen, "
                       "picks a single action (click, type, hotkey, scroll, "
                       "wait), and the bridge executes it. Call repeatedly "
                       "to work through a GUI task, checking progress with "
                       "computer_describe_screen between steps. The vision "
                       "server starts automatically when the GPU is free.",
        "inputSchema": {
            "type": "object",
            "properties": {"instruction": {"type": "string"}},
            "required": ["instruction"],
        },
    },
]


def call_tool(name, args):
    args = args or {}
    if name == "computer_screen_info":
        width, height = screen_size()
        pos = cursor_pos()
        pos_text = f"({pos[0]}, {pos[1]})" if pos else "unknown (Wayland)"
        up = vision_up()
        return (f"display: {width}x{height}, cursor at {pos_text}, "
                f"vision server ({BASE_URL}, model {MODEL}): "
                f"{'up' if up else 'down (starts automatically on the first vision call, if the coding server is stopped)'}")
    if name == "computer_find_element":
        x, y, raw = find_element(args["description"])
        return f"found '{args['description']}' at pixel ({x}, {y}) [model said: {raw}]"
    if name == "computer_click_element":
        x, y, raw = find_element(args["description"])
        click_at(x, y, button=args.get("button", "left"),
                 clicks=int(args.get("clicks", 1)))
        return f"clicked '{args['description']}' at pixel ({x}, {y})"
    if name == "computer_click_at":
        click_at(int(args["x"]), int(args["y"]),
                 button=args.get("button", "left"),
                 clicks=int(args.get("clicks", 1)))
        return f"clicked at pixel ({args['x']}, {args['y']})"
    if name == "computer_type_text":
        type_text(args["text"])
        return f"typed {len(args['text'])} characters at the current focus"
    if name == "computer_key_press":
        key_press(args["keys"])
        return f"pressed {args['keys']}"
    if name == "computer_scroll":
        scroll(args["direction"], int(args.get("amount", 3)),
               args.get("x"), args.get("y"))
        return f"scrolled {args['direction']} {args.get('amount', 3)}"
    if name == "computer_describe_screen":
        png, _, _ = take_screenshot()
        return vision_chat(DESCRIBE_PROMPT, png, max_tokens=512)
    if name == "computer_do_action":
        return do_one_action(args["instruction"])
    raise RuntimeError(f"unknown tool: {name}")


# --------------------------------------------------------------------------
# MCP stdio transport: newline-delimited JSON-RPC 2.0
# --------------------------------------------------------------------------

def main():
    out = sys.stdout.buffer
    for raw_line in sys.stdin.buffer:
        line = raw_line.strip()
        if not line:
            continue
        try:
            msg = json.loads(line)
        except ValueError:
            continue
        method = msg.get("method")
        msg_id = msg.get("id")
        if method == "exit":
            break
        if msg_id is None:
            continue  # notification, nothing to answer
        try:
            if method == "initialize":
                params = msg.get("params") or {}
                result = {
                    "protocolVersion": params.get("protocolVersion", "2024-11-05"),
                    "capabilities": {"tools": {}},
                    "serverInfo": {"name": "local-computer-use", "version": "1.0.0"},
                }
            elif method == "ping":
                result = {}
            elif method == "tools/list":
                result = {"tools": TOOLS}
            elif method == "tools/call":
                params = msg.get("params") or {}
                try:
                    text = call_tool(params.get("name"),
                                     params.get("arguments") or {})
                    result = {"content": [{"type": "text", "text": text}],
                              "isError": False}
                except Exception as exc:  # tool errors are results, not protocol errors
                    result = {"content": [{"type": "text", "text": str(exc)}],
                              "isError": True}
            elif method == "resources/list":
                result = {"resources": []}
            elif method == "prompts/list":
                result = {"prompts": []}
            else:
                reply = {"jsonrpc": "2.0", "id": msg_id,
                         "error": {"code": -32601,
                                   "message": f"method not found: {method}"}}
                out.write(json.dumps(reply).encode("utf-8") + b"\n")
                out.flush()
                continue
        except Exception as exc:
            reply = {"jsonrpc": "2.0", "id": msg_id,
                     "error": {"code": -32603, "message": str(exc)}}
            out.write(json.dumps(reply).encode("utf-8") + b"\n")
            out.flush()
            continue
        reply = {"jsonrpc": "2.0", "id": msg_id, "result": result}
        out.write(json.dumps(reply).encode("utf-8") + b"\n")
        out.flush()
    return 0


if __name__ == "__main__":
    sys.exit(main())
