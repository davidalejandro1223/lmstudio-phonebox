#!/usr/bin/env python3
"""LM Studio -> PhoneBox collector.

Runs on the machine where LM Studio runs. It reads LM Studio's own prediction stats
(`lms log stream --source model --filter output --stats --json`) and the loaded models
(`lms ps --json`), and pushes a summary to a PhoneBox agent over its webhook API
(https://<pc>:8766, Bearer webhook key, self-signed certificate pinned by SHA-256).

Nothing has to change in the apps that use LM Studio: every prediction LM Studio makes
is counted, whoever asked for it. Prompts and responses are never kept or sent: only
token counts, timings and model names leave this machine.

Standard library only (Python 3.9+). Works on macOS, Linux and Windows.
"""

import argparse
import datetime as dt
import hashlib
import http.client
import json
import logging
import logging.handlers
import os
import shutil
import signal
import socket
import ssl
import subprocess
import sys
import threading
import time
import urllib.error
import urllib.parse
import urllib.request

VERSION = "0.2.0"
log = logging.getLogger("lmstudio-phonebox")

DEFAULTS = {
    "phonebox_url": "https://192.168.1.10:8766",  # the PhoneBox PC, Wi-Fi port
    "webhook_key": "",                            # Settings > General > Wi-Fi & Tailscale > webhook key
    "cert_sha256": "",                            # PhoneBox certificate fingerprint (see --fingerprint)
    "push_key": "lmstudio",                       # key of the pushed value on the panel
    "lms_path": "",                               # empty: ~/.lmstudio/bin/lms(.exe), then lms on PATH
    "lmstudio_url": "http://127.0.0.1:1234",      # only used to tell whether the server answers
    "lmstudio_api_token": "",                     # if "Require authentication" is on in LM Studio
    "poll_seconds": 5,                            # how often loaded models are read
    "heartbeat_seconds": 30,                      # push at least this often even without changes
    "notify_model_changes": True,                 # toast on the phone when a model is loaded / unloaded
    "host_label": "",                             # shown on the widget; defaults to the hostname
    "state_file": "~/.cache/lmstudio-phonebox/state.json",
}


# ------------------------------------------------------------------ config

def config_path_default():
    return os.path.expanduser("~/.config/lmstudio-phonebox/config.json")


def load_config(path):
    cfg = dict(DEFAULTS)
    if path and os.path.exists(path):
        with open(path, encoding="utf-8") as f:
            cfg.update(json.load(f))
    # environment overrides (handy for testing; keeps the key out of argv)
    for k in DEFAULTS:
        env = os.environ.get("LMSP_" + k.upper())
        if env is not None:
            cfg[k] = type(DEFAULTS[k])(env) if not isinstance(DEFAULTS[k], bool) else env.lower() in ("1", "true", "yes")
    cfg["state_file"] = os.path.expanduser(cfg["state_file"])
    cfg["lms_path"] = find_lms(cfg["lms_path"])
    cfg["cert_sha256"] = clean_fp(cfg.get("cert_sha256", ""))
    cfg["phonebox_url"] = cfg["phonebox_url"].rstrip("/")
    cfg["host_label"] = cfg.get("host_label") or socket.gethostname().split(".")[0]
    return cfg


IS_WINDOWS = os.name == "nt"
# lms is a console program: on Windows, keep it from opening a window when we run without one (pythonw, a task)
NO_WINDOW = {"creationflags": getattr(subprocess, "CREATE_NO_WINDOW", 0)} if IS_WINDOWS else {}
# lms prints UTF-8; Windows would otherwise decode it with the ANSI code page
TEXT = {"text": True, "encoding": "utf-8", "errors": "replace"}


def find_lms(configured):
    """The lms CLI: the configured path, else LM Studio's default place, else lms on PATH."""
    if configured:
        p = os.path.expanduser(configured)
        if not os.path.exists(p) and IS_WINDOWS and os.path.exists(p + ".exe"):
            p += ".exe"
        return p
    base = os.path.join(os.path.expanduser("~"), ".lmstudio", "bin", "lms")
    for p in (base + ".exe", base) if IS_WINDOWS else (base,):
        if os.path.exists(p):
            return p
    return shutil.which("lms") or base


def clean_fp(fp):
    return "".join(c for c in (fp or "").lower() if c in "0123456789abcdef")


# ------------------------------------------------------------------ PhoneBox client (pinned TLS)

class PinnedHTTPSConnection(http.client.HTTPSConnection):
    """HTTPS that trusts exactly one certificate, by SHA-256 fingerprint (PhoneBox's is self-signed)."""

    def __init__(self, host, port, fingerprint, timeout=10):
        ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_CLIENT)
        ctx.check_hostname = False
        ctx.verify_mode = ssl.CERT_NONE  # verified below, against the pinned fingerprint
        super().__init__(host, port, timeout=timeout, context=ctx)
        self._fp = fingerprint

    def connect(self):
        super().connect()
        der = self.sock.getpeercert(binary_form=True)
        got = hashlib.sha256(der).hexdigest()
        if not self._fp or got != self._fp:
            self.sock.close()
            raise ssl.SSLError("PhoneBox certificate fingerprint mismatch: got %s" % got)


class PhoneBox:
    def __init__(self, cfg):
        u = urllib.parse.urlsplit(cfg["phonebox_url"])
        if u.scheme not in ("https", "http"):
            raise ValueError("phonebox_url must be https://host:port")
        self.scheme, self.host, self.port = u.scheme, u.hostname, u.port or (443 if u.scheme == "https" else 80)
        self.key = cfg["webhook_key"]
        self.fp = cfg["cert_sha256"]

    def _conn(self):
        if self.scheme == "http":  # only sensible for 127.0.0.1:8765 (no key needed there)
            return http.client.HTTPConnection(self.host, self.port, timeout=10)
        return PinnedHTTPSConnection(self.host, self.port, self.fp)

    def post(self, path, payload):
        body = json.dumps(payload, separators=(",", ":")).encode()
        headers = {"Content-Type": "application/json", "User-Agent": "lmstudio-phonebox/" + VERSION}
        if self.key:
            headers["Authorization"] = "Bearer " + self.key
        c = self._conn()
        try:
            c.request("POST", path, body=body, headers=headers)
            r = c.getresponse()
            r.read()
            if r.status >= 300:
                raise RuntimeError("PhoneBox answered %s %s on %s" % (r.status, r.reason, path))
        finally:
            c.close()

    def push(self, key, data, ttl):
        self.post("/api/push/%s?ttl=%d" % (urllib.parse.quote(key, safe=""), ttl), data)

    def notify(self, title, text, level="info"):
        self.post("/api/notify", {"title": title, "text": text, "level": level, "seconds": 6})


def fetch_fingerprint(url):
    u = urllib.parse.urlsplit(url)
    ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_CLIENT)
    ctx.check_hostname = False
    ctx.verify_mode = ssl.CERT_NONE
    with socket.create_connection((u.hostname, u.port or 443), timeout=8) as s:
        with ctx.wrap_socket(s, server_hostname=u.hostname) as t:
            return hashlib.sha256(t.getpeercert(binary_form=True)).hexdigest()


# ------------------------------------------------------------------ collector

class Collector:
    def __init__(self, cfg):
        self.cfg = cfg
        self.pb = PhoneBox(cfg)
        self.lock = threading.Lock()
        self.changed = threading.Event()
        self.stop = threading.Event()
        self.loaded = []          # from lms ps
        self.loaded_ok = False
        self.server_up = None
        self.stream_ok = False
        self.today = self._empty_day()
        self.last = None
        self.last_push_ok = None
        self._load_state()

    # --- persistent daily counters
    @staticmethod
    def _empty_day():
        return {"date": dt.date.today().isoformat(), "requests": 0, "prompt_tokens": 0,
                "predicted_tokens": 0, "gen_seconds": 0.0, "by_model": {}}

    def _load_state(self):
        try:
            with open(self.cfg["state_file"], encoding="utf-8") as f:
                s = json.load(f)
            if s.get("today", {}).get("date") == dt.date.today().isoformat():
                self.today = s["today"]
            self.last = s.get("last")
        except (OSError, ValueError):
            pass

    def _save_state(self):
        path = self.cfg["state_file"]
        os.makedirs(os.path.dirname(path), exist_ok=True)
        tmp = path + ".tmp"
        with open(tmp, "w", encoding="utf-8") as f:
            json.dump({"today": self.today, "last": self.last}, f)
        os.replace(tmp, path)

    def _roll_day(self):
        if self.today["date"] != dt.date.today().isoformat():
            self.today = self._empty_day()

    # --- lms helpers
    def _lms(self, *args, timeout=15):
        return subprocess.run([self.cfg["lms_path"], *args], capture_output=True, timeout=timeout, **TEXT, **NO_WINDOW)

    # --- thread: prediction stats from LM Studio's log stream
    def stream_loop(self):
        backoff = 2
        while not self.stop.is_set():
            cmd = [self.cfg["lms_path"], "log", "stream", "--source", "model",
                   "--filter", "output", "--stats", "--json"]
            try:
                p = subprocess.Popen(cmd, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, bufsize=1, **TEXT, **NO_WINDOW)
            except OSError as e:
                log.error("cannot start %s: %s", cmd[0], e)
                self.stop.wait(30)
                continue
            log.info("log stream started (pid %s)", p.pid)
            started = time.time()
            self.stream_ok = True
            try:
                for line in p.stdout:
                    if self.stop.is_set():
                        break
                    line = line.strip()
                    if line.startswith("{"):
                        self._on_event(line)
            finally:
                if p.poll() is None:
                    p.terminate()
                    try:
                        p.wait(5)
                    except subprocess.TimeoutExpired:
                        p.kill()
            self.stream_ok = False
            if self.stop.is_set():
                break
            backoff = 2 if time.time() - started > 60 else min(backoff * 2, 60)
            log.warning("log stream ended; restarting in %ss", backoff)
            self.stop.wait(backoff)

    def _on_event(self, line):
        try:
            ev = json.loads(line)
        except ValueError:
            return
        d = ev.get("data") or {}
        if d.get("type") != "llm.prediction.output":
            return
        st = d.get("stats") or {}
        model = d.get("modelIdentifier") or "?"
        # d["output"] holds the generated text: deliberately never read or kept.
        prompt = int(st.get("promptTokensCount") or 0)
        pred = int(st.get("predictedTokensCount") or 0)
        total_s = float(st.get("totalTimeSec") or 0)
        with self.lock:
            self._roll_day()
            t = self.today
            t["requests"] += 1
            t["prompt_tokens"] += prompt
            t["predicted_tokens"] += pred
            t["gen_seconds"] = round(t["gen_seconds"] + total_s, 3)
            m = t["by_model"].setdefault(model, {"requests": 0, "prompt_tokens": 0, "predicted_tokens": 0})
            m["requests"] += 1
            m["prompt_tokens"] += prompt
            m["predicted_tokens"] += pred
            self.last = {
                "model": model,
                "at": int(ev.get("timestamp") or time.time() * 1000),
                "tokens_per_second": round(float(st.get("tokensPerSecond") or 0), 2),
                "ttft_seconds": round(float(st.get("timeToFirstTokenSec") or 0), 3),
                "total_seconds": round(total_s, 3),
                "prompt_tokens": prompt,
                "predicted_tokens": pred,
                "stop_reason": st.get("stopReason"),
            }
            self._save_state()
        log.info("prediction: %s %d+%d tok, %.1f tok/s", model, prompt, pred, self.last["tokens_per_second"])
        self.changed.set()

    # --- thread: loaded models + server reachability
    def poll_loop(self):
        while not self.stop.is_set():
            self._poll_models()
            self._poll_server()
            self.stop.wait(self.cfg["poll_seconds"])

    def _poll_models(self):
        try:
            r = self._lms("ps", "--json")
            raw = json.loads(r.stdout) if r.returncode == 0 and r.stdout.strip().startswith("[") else None
        except (OSError, ValueError, subprocess.TimeoutExpired):
            raw = None
        if raw is None:
            with self.lock:
                if self.loaded_ok:
                    self.loaded_ok = False
                    self.changed.set()
            return
        models = []
        for m in raw:
            models.append({
                "id": m.get("identifier") or m.get("modelKey"),
                "name": m.get("displayName") or m.get("modelKey"),
                "type": m.get("type"),
                "status": m.get("status") or "idle",
                "queued": int(m.get("queued") or 0),
                "parallel": m.get("parallel"),
                "context": m.get("contextLength"),
                "max_context": m.get("maxContextLength"),
                "size_bytes": m.get("sizeBytes"),
                "params": m.get("paramsString"),
                "quant": (m.get("quantization") or {}).get("name"),
                "arch": m.get("architecture"),
                "vision": bool(m.get("vision")),
                "tools": bool(m.get("trainedForToolUse")),
            })
        with self.lock:
            before = {m["id"] for m in self.loaded} if self.loaded_ok else None
            now = {m["id"] for m in models}
            if models != self.loaded or not self.loaded_ok:
                self.changed.set()
            self.loaded, self.loaded_ok = models, True
        if before is not None and self.cfg["notify_model_changes"]:
            for mid in sorted(now - before):
                self._notify_safe("Modelo cargado: %s" % mid, "ok")
            for mid in sorted(before - now):
                self._notify_safe("Modelo descargado: %s" % mid, "info")

    def _poll_server(self):
        req = urllib.request.Request(self.cfg["lmstudio_url"].rstrip("/") + "/v1/models")
        if self.cfg["lmstudio_api_token"]:
            req.add_header("Authorization", "Bearer " + self.cfg["lmstudio_api_token"])
        try:
            with urllib.request.urlopen(req, timeout=3) as r:
                up = r.status < 500
        except urllib.error.HTTPError as e:
            up = e.code < 500  # 401 with auth on still means it is running
        except (OSError, ValueError):
            up = False
        with self.lock:
            if up != self.server_up:
                self.server_up = up
                self.changed.set()

    def _notify_safe(self, text, level):
        try:
            self.pb.notify("LM Studio · " + self.cfg["host_label"], text, level)
        except Exception as e:  # noqa: BLE001 - never let a toast kill the poller
            log.warning("notify failed: %s", e)

    # --- payload
    def payload(self):
        with self.lock:
            self._roll_day()
            t = self.today
            loaded = list(self.loaded) if self.loaded_ok else []
            busy = [m for m in loaded if m["status"] != "idle"]
            queued = sum(m["queued"] for m in loaded)
            up = self.server_up
            last = dict(self.last) if self.last else None
        total = t["prompt_tokens"] + t["predicted_tokens"]
        if up is False and not loaded:
            level, sub = "error", "servidor apagado"
        elif busy:
            level, sub = "warn", "generando · %s" % ", ".join(m["id"] for m in busy)
        else:
            level = "ok"
            sub = "%d cargado%s" % (len(loaded), "" if len(loaded) == 1 else "s")
            if last and last.get("tokens_per_second"):
                sub += " · %.0f tok/s" % last["tokens_per_second"]
        return {
            # fields the stock "Pushed value" widget understands
            "title": "LM Studio",
            "value": fmt_tokens(total),
            "unit": "tok hoy",
            "sub": sub,
            "level": level,
            "items": [{"label": m["id"], "value": status_es(m["status"], m["queued"]),
                       "level": "warn" if m["status"] != "idle" else "ok"} for m in loaded],
            # full data for the Custom HTML widget
            "lmstudio": {
                "v": 1,
                "host": self.cfg["host_label"],
                "updated_at": int(time.time() * 1000),
                "server_up": up,
                "cli_ok": self.loaded_ok,
                "stats_stream_ok": self.stream_ok,
                "loaded": loaded,
                "active": len(busy),
                "queued": queued,
                "today": {
                    "date": t["date"],
                    "requests": t["requests"],
                    "prompt_tokens": t["prompt_tokens"],
                    "predicted_tokens": t["predicted_tokens"],
                    "total_tokens": total,
                    "avg_tokens_per_second": round(t["predicted_tokens"] / t["gen_seconds"], 1) if t["gen_seconds"] else None,
                    "by_model": t["by_model"],
                },
                "last": last,
            },
        }

    def push_once(self):
        data = self.payload()
        ttl = max(60, int(self.cfg["heartbeat_seconds"]) * 4)  # vanishes if the collector stops
        self.pb.push(self.cfg["push_key"], data, ttl)
        return data

    def push_loop(self):
        backoff = 5
        next_beat = 0
        while not self.stop.is_set():
            woke = self.changed.wait(timeout=max(0.5, next_beat - time.time()))
            if self.stop.is_set():
                break
            if woke:
                self.stop.wait(1)  # gather bursts (a model load changes several things)
            self.changed.clear()
            try:
                self.push_once()
                if self.last_push_ok is not True:
                    log.info("pushing to %s as '%s'", self.cfg["phonebox_url"], self.cfg["push_key"])
                self.last_push_ok, backoff = True, 5
                next_beat = time.time() + self.cfg["heartbeat_seconds"]
            except Exception as e:  # noqa: BLE001
                if self.last_push_ok is not False:
                    log.warning("push failed: %s", e)
                self.last_push_ok = False
                next_beat = time.time() + backoff
                backoff = min(backoff * 2, 120)

    def run(self):
        threads = [threading.Thread(target=f, name=f.__name__, daemon=True)
                   for f in (self.stream_loop, self.poll_loop, self.push_loop)]
        for th in threads:
            th.start()
        self.changed.set()
        while not self.stop.is_set():
            self.stop.wait(1)


def fmt_tokens(n):
    if n >= 1_000_000:
        return "%.1fM" % (n / 1_000_000)
    if n >= 10_000:
        return "%.0fk" % (n / 1000)
    if n >= 1000:
        return "%.1fk" % (n / 1000)
    return str(n)


def status_es(status, queued):
    s = {"idle": "en espera", "generating": "generando", "processingprompt": "leyendo prompt",
         "loading": "cargando"}.get(str(status).lower(), str(status))
    return s + (" · %d en cola" % queued if queued else "")


# ------------------------------------------------------------------ CLI

def main():
    ap = argparse.ArgumentParser(description="Push LM Studio stats to a PhoneBox panel.")
    ap.add_argument("-c", "--config", default=config_path_default(), help="config file (JSON)")
    ap.add_argument("--fingerprint", metavar="URL", help="print the SHA-256 certificate fingerprint of a PhoneBox URL and exit")
    ap.add_argument("--once", action="store_true", help="read once, push once, print the payload and exit")
    ap.add_argument("--dry-run", action="store_true", help="with --once: print the payload without pushing")
    ap.add_argument("--log-file", help="also write the log to this file (rotated at 1 MB); for runs without a console")
    ap.add_argument("-v", "--verbose", action="store_true")
    ap.add_argument("--version", action="version", version=VERSION)
    a = ap.parse_args()
    handlers = [logging.StreamHandler()] if sys.stderr else []  # pythonw on Windows has no stderr
    if a.log_file:
        path = os.path.expanduser(a.log_file)
        os.makedirs(os.path.dirname(os.path.abspath(path)), exist_ok=True)
        handlers.append(logging.handlers.RotatingFileHandler(path, maxBytes=1_000_000, backupCount=2, encoding="utf-8"))
    logging.basicConfig(level=logging.DEBUG if a.verbose else logging.INFO,
                        format="%(asctime)s %(levelname)s %(message)s", handlers=handlers or [logging.NullHandler()])

    if a.fingerprint:
        print(fetch_fingerprint(a.fingerprint))
        return 0

    cfg = load_config(a.config)
    if not a.dry_run:
        if cfg["phonebox_url"].startswith("https://") and not cfg["cert_sha256"]:
            ap.error("cert_sha256 is not set (get it with --fingerprint %s)" % cfg["phonebox_url"])
        if cfg["phonebox_url"].startswith("https://") and not cfg["webhook_key"]:
            ap.error("webhook_key is not set")
    if not os.path.exists(cfg["lms_path"]):
        ap.error("lms not found at %s (set lms_path)" % cfg["lms_path"])

    c = Collector(cfg)
    if a.once:
        c._poll_models()
        c._poll_server()
        data = c.payload() if a.dry_run else c.push_once()
        print(json.dumps(data, indent=2, ensure_ascii=False))
        return 0

    def bye(*_):
        c.stop.set()
    signal.signal(signal.SIGTERM, bye)
    signal.signal(signal.SIGINT, bye)
    log.info("lmstudio-phonebox %s on %s", VERSION, cfg["host_label"])
    c.run()
    return 0


if __name__ == "__main__":
    sys.exit(main())
