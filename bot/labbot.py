"""
labbot - Telegram control for the Hyper-V VMs on this host.

* Runs on the Windows HOST as the low-privilege 'labbot' account (Hyper-V Administrators only).
* Long polling: outbound HTTPS only, no listening ports.
* Answers only the owner's Telegram user ID; everyone else is ignored (and reported to the owner).
* Destructive / exposing actions need a 6-digit TOTP code.
* The only thing it can execute is hv.ps1 with a fixed action list.
"""
import asyncio
import base64
import json
import logging
import os
import re
import socket
import subprocess
import time
from logging.handlers import RotatingFileHandler

import pyotp
import win32crypt
from telegram import InlineKeyboardButton, InlineKeyboardMarkup, Update
from telegram.ext import (Application, CallbackQueryHandler, CommandHandler,
                          ContextTypes, MessageHandler, filters)

ROOT = r"C:\ProgramData\labbot"
APP = os.path.join(ROOT, "app")
HV = os.path.join(APP, "hv.ps1")
DATA = os.path.join(ROOT, "data")          # the only folder labbot can write to
STATE_FILE = os.path.join(DATA, "state.json")
NAME_RE = re.compile(r"^[\w .\-]{1,64}$")

# ---------------------------------------------------------------- config / secrets
with open(os.path.join(ROOT, "config.json"), encoding="utf-8") as f:
    CFG = json.load(f)


def unprotect(b64: str) -> str:
    return win32crypt.CryptUnprotectData(base64.b64decode(b64), None, None, None, 0)[1].decode()


TOKEN = unprotect(CFG["token"])
TOTP = pyotp.TOTP(unprotect(CFG["totp"]))
OWNER = int(CFG["owner_id"])
DEFAULT_CLEAN = CFG.get("default_clean_checkpoint", "01-clean")
VM_CFG = CFG.get("vms", {})            # {"redlab": {"clean": "01-clean", "switch": "Default Switch"}}
HIDDEN = set(CFG.get("hidden_vms", []))  # VMs the bot must never touch

# ---------------------------------------------------------------- logging
log = logging.getLogger("labbot")
log.setLevel(logging.INFO)
_h = RotatingFileHandler(os.path.join(DATA, "labbot.log"), maxBytes=2_000_000, backupCount=5, encoding="utf-8")
_h.setFormatter(logging.Formatter("%(asctime)s %(levelname)s %(message)s"))
log.addHandler(_h)
logging.getLogger("httpx").setLevel(logging.WARNING)

# ---------------------------------------------------------------- state
def load_state() -> dict:
    try:
        with open(STATE_FILE, encoding="utf-8") as f:
            return json.load(f)
    except Exception:
        return {}


def save_state(s: dict) -> None:
    with open(STATE_FILE, "w", encoding="utf-8") as f:
        json.dump(s, f)


STATE = load_state()                 # remembers which switch an isolated VM was on
PENDING: dict = {}                   # action awaiting a TOTP code
FAILS = {"count": 0, "until": 0.0}   # TOTP lockout
LAST_TOTP_STEP = {"step": -1}        # no code reuse
LAST_STRANGER_ALERT = {"t": 0.0}

# Actions that need a TOTP code
PROTECTED = {"kill", "revert", "reconnect", "lockdown", "lockdown_all"}
LABELS = {
    "status": "🔄 Refresh", "start": "▶️ Start", "shutdown": "⏹ Shut down", "reboot": "🔁 Reboot",
    "isolate": "🔌 Isolate network", "reconnect": "🌐 Reconnect 🔐", "checkpoint": "📸 Checkpoint",
    "kill": "💀 Power off 🔐", "revert": "⏪ Revert to clean 🔐", "lockdown": "🚨 Lockdown 🔐",
}

# ---------------------------------------------------------------- hv.ps1 bridge
async def hv(action: str, name: str | None = None, arg: str | None = None):
    for v in (name, arg):
        if v is not None and not NAME_RE.match(v):
            raise ValueError("invalid name")
    args = ["powershell.exe", "-NoProfile", "-NonInteractive", "-ExecutionPolicy", "Bypass",
            "-File", HV, "-Action", action]
    if name:
        args += ["-Name", name]
    if arg:
        args += ["-Arg", arg]
    proc = await asyncio.create_subprocess_exec(
        *args, stdout=asyncio.subprocess.PIPE, stderr=asyncio.subprocess.PIPE,
        creationflags=subprocess.CREATE_NO_WINDOW)
    out, err = await asyncio.wait_for(proc.communicate(), timeout=300)
    text = out.decode("utf-8", "replace").strip()
    try:
        data = json.loads(text.splitlines()[-1]) if text else {}
    except json.JSONDecodeError:
        raise RuntimeError((text or err.decode("utf-8", "replace"))[:300])
    if not data.get("ok"):
        raise RuntimeError(data.get("error") or err.decode("utf-8", "replace")[:300])
    return data.get("data")


async def visible_vms() -> list[dict]:
    vms = await hv("list") or []
    return [v for v in vms if v["name"] not in HIDDEN]


async def check_vm(name: str) -> None:
    if name in HIDDEN or name not in [v["name"] for v in await visible_vms()]:
        raise ValueError(f"Unknown VM '{name}'")


# ---------------------------------------------------------------- formatting
ICON = {"Running": "🟢", "Off": "⚫", "Saved": "💾", "Paused": "⏸", "Starting": "🟡", "Stopping": "🟠"}


def fmt_vm(v: dict) -> str:
    net = ", ".join(v.get("network") or []) or "-"
    lines = [f"{ICON.get(v['state'], '❔')} <b>{v['name']}</b> — {v['state']}",
             f"Network: {net}"]
    if v["state"] == "Running":
        lines.append(f"Up {v['uptimeMin']} min · RAM {v['memMB']} MB · CPU {v['cpu']}%")
        if v.get("ips"):
            lines.append("IP: " + ", ".join(v["ips"]))
    if v.get("checkpoints") is not None:
        cps = v["checkpoints"] or ["(none)"]
        lines.append("Checkpoints:\n  " + "\n  ".join(cps))
    return "\n".join(lines)


def vm_keyboard(name: str) -> InlineKeyboardMarkup:
    def b(a):
        return InlineKeyboardButton(LABELS[a], callback_data=f"a|{a}|{name}")
    rows = [[b("status")], [b("start"), b("shutdown"), b("reboot")],
            [b("isolate"), b("reconnect")], [b("checkpoint"), b("kill")],
            [b("revert")], [b("lockdown")],
            [InlineKeyboardButton("⬅️ All VMs", callback_data="vms")]]
    return InlineKeyboardMarkup(rows)


# ---------------------------------------------------------------- auth helpers
def is_owner(update: Update) -> bool:
    u = update.effective_user
    return u is not None and u.id == OWNER


async def stranger(update: Update, ctx: ContextTypes.DEFAULT_TYPE) -> None:
    u = update.effective_user
    who = f"{u.id} @{u.username}" if u else "unknown"
    log.warning("Ignored message from stranger %s", who)
    if time.time() - LAST_STRANGER_ALERT["t"] > 600:
        LAST_STRANGER_ALERT["t"] = time.time()
        await ctx.bot.send_message(OWNER, f"⚠️ Someone else messaged labbot and was ignored: {who}")


def verify_totp(code: str) -> tuple[bool, str]:
    now = time.time()
    if now < FAILS["until"]:
        return False, f"Locked for {int(FAILS['until'] - now)}s after too many wrong codes."
    for offset in (-1, 0, 1):
        step = int(now // 30) + offset
        if pyotp.utils.strings_equal(TOTP.at(step * 30), code):
            if step <= LAST_TOTP_STEP["step"]:
                return False, "That code was already used. Wait for the next one."
            LAST_TOTP_STEP["step"] = step
            FAILS["count"] = 0
            return True, ""
    FAILS["count"] += 1
    if FAILS["count"] >= 5:
        FAILS["until"] = now + 900
        FAILS["count"] = 0
        return False, "Wrong code. Locked for 15 minutes."
    return False, "Wrong code."


# ---------------------------------------------------------------- actions
async def run_action(action: str, name: str | None) -> str:
    if action == "lockdown_all":
        results = []
        for v in await visible_vms():
            if v["state"] != "Off":
                results.append(await run_action("lockdown", v["name"]))
        return "\n\n".join(results) or "Nothing running."

    await check_vm(name)
    vcfg = VM_CFG.get(name, {})

    if action == "status":
        return fmt_vm(await hv("status", name))
    if action in ("start", "shutdown", "reboot", "kill"):
        return f"✅ {action} done\n" + fmt_vm(await hv(action, name))
    if action == "isolate":
        r = await hv("isolate", name)
        if r["previousSwitches"]:
            STATE.setdefault("switch", {})[name] = r["previousSwitches"][0]
            save_state(STATE)
        return "🔌 Network disconnected\n" + fmt_vm(r["vm"])
    if action == "reconnect":
        sw = STATE.get("switch", {}).get(name) or vcfg.get("switch") or "Default Switch"
        return f"🌐 Reconnected to '{sw}'\n" + fmt_vm(await hv("reconnect", name, sw))
    if action == "checkpoint":
        return "📸 " + await hv("checkpoint", name)
    if action == "revert":
        cp = vcfg.get("clean", DEFAULT_CLEAN)
        return f"⏪ Reverted to '{cp}'\n" + fmt_vm(await hv("revert", name, cp))
    if action == "lockdown":
        r = await hv("isolate", name)
        if r["previousSwitches"]:
            STATE.setdefault("switch", {})[name] = r["previousSwitches"][0]
            save_state(STATE)
        await hv("kill", name)
        return f"🚨 {name}: network cut and powered off. Use ⏪ Revert to wipe it."
    raise ValueError(f"Unknown action {action}")


async def do(update: Update, ctx: ContextTypes.DEFAULT_TYPE, action: str, name: str | None) -> None:
    chat = update.effective_chat.id
    if action in PROTECTED:
        PENDING[OWNER] = {"action": action, "name": name, "expires": time.time() + 90}
        target = "ALL VMs" if action == "lockdown_all" else name
        await ctx.bot.send_message(chat, f"🔐 <b>{action}</b> on <b>{target}</b>\nSend your 6-digit code within 90 s.",
                                   parse_mode="HTML")
        return
    await execute(ctx, chat, action, name)


async def execute(ctx: ContextTypes.DEFAULT_TYPE, chat: int, action: str, name: str | None) -> None:
    log.info("ACTION %s %s", action, name)
    msg = await ctx.bot.send_message(chat, f"⏳ {action} {name or ''}…")
    try:
        text = await run_action(action, name)
        markup = vm_keyboard(name) if name and action != "lockdown_all" else None
        await msg.edit_text(text, parse_mode="HTML", reply_markup=markup)
        log.info("OK %s %s", action, name)
    except Exception as e:  # noqa: BLE001
        log.error("FAIL %s %s: %s", action, name, e)
        await msg.edit_text(f"❌ {action} {name or ''} failed: {e}")


# ---------------------------------------------------------------- handlers
HELP = (
    "<b>labbot</b> – Hyper-V control\n\n"
    "/vms – list VMs (tap one for buttons)\n"
    "/vm &lt;name&gt; – one VM with buttons\n"
    "/host – host status\n"
    "/checkpoint &lt;vm&gt; [name] – take a checkpoint\n"
    "/lockdown – 🔐 cut network + power off <b>every</b> VM\n\n"
    "🔐 = needs your authenticator code"
)


async def cmd_help(update: Update, ctx: ContextTypes.DEFAULT_TYPE) -> None:
    await update.message.reply_text(HELP, parse_mode="HTML")


async def show_vms(chat: int, ctx: ContextTypes.DEFAULT_TYPE, edit_msg=None) -> None:
    vms = await visible_vms()
    if not vms:
        text, kb = "No VMs found.", None
    else:
        text = "\n".join(f"{ICON.get(v['state'], '❔')} {v['name']} — {v['state']}" for v in vms)
        kb = InlineKeyboardMarkup([[InlineKeyboardButton(v["name"], callback_data=f"v|{v['name']}")] for v in vms])
    if edit_msg:
        await edit_msg.edit_text(text, reply_markup=kb)
    else:
        await ctx.bot.send_message(chat, text, reply_markup=kb)


async def cmd_vms(update: Update, ctx: ContextTypes.DEFAULT_TYPE) -> None:
    await show_vms(update.effective_chat.id, ctx)


async def cmd_vm(update: Update, ctx: ContextTypes.DEFAULT_TYPE) -> None:
    if not ctx.args:
        await update.message.reply_text("Usage: /vm <name>")
        return
    name = " ".join(ctx.args)
    await execute(ctx, update.effective_chat.id, "status", name)


async def cmd_host(update: Update, ctx: ContextTypes.DEFAULT_TYPE) -> None:
    try:
        h = await hv("host")
        text = (f"🖥 <b>{h['host']}</b>\nUp {h['uptimeHrs']} h · RAM free {h['ramFreeGB']}/{h['ramTotalGB']} GB · "
                f"C: free {h['diskFreeGB']} GB\n" + "\n".join(h["services"]))
    except Exception as e:  # noqa: BLE001
        text = f"❌ {e}"
    await update.message.reply_text(text, parse_mode="HTML")


async def cmd_checkpoint(update: Update, ctx: ContextTypes.DEFAULT_TYPE) -> None:
    if not ctx.args:
        await update.message.reply_text("Usage: /checkpoint <vm> [name]")
        return
    name = ctx.args[0]
    cp = ctx.args[1] if len(ctx.args) > 1 else None
    chat = update.effective_chat.id
    try:
        await check_vm(name)
        await ctx.bot.send_message(chat, "📸 " + await hv("checkpoint", name, cp))
    except Exception as e:  # noqa: BLE001
        await ctx.bot.send_message(chat, f"❌ {e}")


async def cmd_lockdown(update: Update, ctx: ContextTypes.DEFAULT_TYPE) -> None:
    await do(update, ctx, "lockdown_all", None)


async def on_code(update: Update, ctx: ContextTypes.DEFAULT_TYPE) -> None:
    p = PENDING.pop(OWNER, None)
    if not p or time.time() > p["expires"]:
        await update.message.reply_text("No action waiting for a code.")
        return
    ok, why = verify_totp(update.message.text.strip())
    if not ok:
        log.warning("TOTP rejected for %s %s", p["action"], p["name"])
        await update.message.reply_text(f"❌ {why}")
        return
    await execute(ctx, update.effective_chat.id, p["action"], p["name"])


async def on_button(update: Update, ctx: ContextTypes.DEFAULT_TYPE) -> None:
    q = update.callback_query
    if not is_owner(update):
        await q.answer()
        await stranger(update, ctx)
        return
    await q.answer()
    data = q.data or ""
    if data == "vms":
        await show_vms(q.message.chat.id, ctx, edit_msg=q.message)
    elif data.startswith("v|"):
        name = data[2:]
        try:
            await check_vm(name)
            await q.message.edit_text(fmt_vm(await hv("status", name)), parse_mode="HTML",
                                      reply_markup=vm_keyboard(name))
        except Exception as e:  # noqa: BLE001
            await q.message.edit_text(f"❌ {e}")
    elif data.startswith("a|"):
        _, action, name = data.split("|", 2)
        if action not in LABELS:
            return
        await do(update, ctx, action, name)


async def on_startup(app: Application) -> None:
    log.info("labbot started")
    try:
        await app.bot.send_message(OWNER, f"🤖 labbot online on {socket.gethostname()}. /vms")
    except Exception as e:  # noqa: BLE001
        log.error("startup message failed: %s", e)


def main() -> None:
    app = Application.builder().token(TOKEN).post_init(on_startup).build()
    me = filters.User(user_id=OWNER)
    app.add_handler(CommandHandler(["start", "help"], cmd_help, filters=me))
    app.add_handler(CommandHandler("vms", cmd_vms, filters=me))
    app.add_handler(CommandHandler("vm", cmd_vm, filters=me))
    app.add_handler(CommandHandler("host", cmd_host, filters=me))
    app.add_handler(CommandHandler("checkpoint", cmd_checkpoint, filters=me))
    app.add_handler(CommandHandler("lockdown", cmd_lockdown, filters=me))
    app.add_handler(MessageHandler(me & filters.Regex(r"^\s*\d{6}\s*$"), on_code))
    app.add_handler(CallbackQueryHandler(on_button))
    app.add_handler(MessageHandler(~me, stranger))
    app.run_polling(allowed_updates=["message", "callback_query"], drop_pending_updates=True)


if __name__ == "__main__":
    main()
