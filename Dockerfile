FROM ubuntu:24.04

ENV DEBIAN_FRONTEND=noninteractive \
    PORT=8080 \
    LINK_PORT=8081 \
    IVT_ROLE=master \
    HOME=/tmp/ivt \
    TERM=xterm-256color \
    LANG=C.UTF-8 \
    PYTHONUNBUFFERED=1

RUN printf '#!/bin/sh\nexit 101\n' > /usr/sbin/policy-rc.d && chmod +x /usr/sbin/policy-rc.d

# ---------------------------------------------------------------------------
# Base packages + python venv  (build-time only — writes go away at runtime)
# ---------------------------------------------------------------------------
RUN apt-get update && \
    apt-get install -y --no-install-recommends \
      bash coreutils procps util-linux mawk ca-certificates curl wget sudo \
      python3 python3-venv openssh-client passwd \
      vim nano htop tmux screen git unzip zip tar less tree \
      net-tools iproute2 dnsutils iputils-ping traceroute \
      locales tzdata && \
    locale-gen C.UTF-8 && \
    python3 -m venv /opt/ivt-venv && \
    /opt/ivt-venv/bin/pip install --no-cache-dir aiohttp && \
    apt-get clean && \
    rm -rf /var/lib/apt/lists/* /usr/share/doc/* /usr/share/man/* /usr/share/info/* /var/cache/apt/*

# ---------------------------------------------------------------------------
# Ookla speedtest CLI
# ---------------------------------------------------------------------------
RUN cd /tmp && \
    curl -fLO https://install.speedtest.net/app/cli/ookla-speedtest-1.2.0-linux-x86_64.tgz && \
    tar -xzf ookla-speedtest-1.2.0-linux-x86_64.tgz && \
    install -m 0755 speedtest /usr/local/bin/speedtest && \
    speedtest --version && \
    rm -f /tmp/ookla-speedtest-1.2.0-linux-x86_64.tgz /tmp/speedtest /tmp/speedtest.md /tmp/speedtest.5

# ---------------------------------------------------------------------------
# os-release (for hostnamectl-style display on the dashboard)
# ---------------------------------------------------------------------------
RUN printf 'PRETTY_NAME="Ubuntu 24.04.1 LTS"\nNAME="Ubuntu"\nVERSION_ID="24.04"\nVERSION="24.04.1 LTS (Noble Numbat)"\nVERSION_CODENAME=noble\nID=ubuntu\nID_LIKE=debian\nHOME_URL="https://www.ubuntu.com/"\nSUPPORT_URL="https://help.ubuntu.com/"\nBUG_REPORT_URL="https://bugs.launchpad.net/ubuntu/"\nPRIVACY_POLICY_URL="https://www.ubuntu.com/legal/terms-and-policies/privacy-policy"\nUBUNTU_CODENAME=noble\nLOGO=ubuntu-logo\n' > /etc/os-release

RUN mkdir -p /ivt/os

# ===========================================================================
# /ivt/os/api.py — dashboard, WebSocket terminal (in-process PTY)
# ===========================================================================
RUN cat > /ivt/os/api.py << 'API_EOF'
#!/opt/ivt-venv/bin/python
import os
import json
import time
import socket
import asyncio
import secrets
import subprocess
import fcntl
import termios
import struct
import signal
import pty
from collections import deque
from aiohttp import web

PORT      = int(os.environ.get("PORT", 8080))
LINK_PORT = int(os.environ.get("LINK_PORT", 8081))

STATE_DIR = "/tmp/ivt"
RUN_DIR   = os.path.join(STATE_DIR, "run")
LOG_DIR   = os.path.join(STATE_DIR, "log")
SESSIONS  = {}
SCROLLBACK_LIMIT = 2 * 1024 * 1024


def run(cmd, timeout=5):
    try:
        r = subprocess.run(cmd, capture_output=True, text=True, timeout=timeout)
        return r.stdout.strip()
    except Exception as exc:
        return "ERROR: " + str(exc)


def system_metrics():
    cpu = "N/A"
    try:
        with open("/proc/loadavg") as f:
            cpu = f.read().split()[0]
    except Exception:
        pass

    mem = {}
    try:
        with open("/proc/meminfo") as f:
            for line in f:
                k, v = line.split(":", 1)
                mem[k] = int(v.strip().split()[0]) * 1024
    except Exception:
        pass

    total     = mem.get("MemTotal", 0)
    available = mem.get("MemAvailable", 0)
    used      = max(0, total - available)

    disk = {}
    try:
        s = os.statvfs("/")
        dt = s.f_blocks * s.f_frsize
        df = s.f_bavail * s.f_frsize
        disk = {"total": dt, "used": dt - df, "free": df}
    except Exception:
        pass

    return {
        "load": cpu,
        "memory_total": total,
        "memory_used": used,
        "memory_free": available,
        "memory_percent": round(used * 100 / total, 1) if total else 0,
        "disk": disk,
        "uptime": run(["uptime", "-p"]),
        "hostname": run(["hostname"]),
        "kernel": run(["uname", "-r"]),
        "platform": "Ubuntu 24.04",
    }


def is_port_open(port, timeout=1):
    try:
        s = socket.create_connection(("127.0.0.1", port), timeout=timeout)
        s.close()
        return True
    except Exception:
        return False


def service_data():
    return [
        {"name": "ivt-api",         "state": "active"},
        {"name": "ivt-link-master", "state": "active" if is_port_open(LINK_PORT) else "inactive"},
    ]


def read_log(name, lines=None):
    if name not in {"system", "ivt-api", "ivt-link-master"}:
        raise ValueError("Unknown log")
    path = os.path.join(LOG_DIR, "%s.log" % name)
    try:
        with open(path, "r", errors="replace") as f:
            if lines is None:
                return f.read()
            return "".join(deque(f, maxlen=lines))
    except FileNotFoundError:
        return "No log entries yet."
    except Exception:
        return "Log unavailable."


async def speedtest_result():
    try:
        def _run():
            return subprocess.run(
                ["speedtest", "--accept-license", "--accept-gdpr", "--format=json", "--progress=no"],
                capture_output=True, text=True, timeout=60,
            )
        proc = await asyncio.to_thread(_run)
        if proc.returncode != 0:
            return {"ok": False, "error": (proc.stderr or "speedtest failed")[:400]}
        data = json.loads(proc.stdout)
        return {
            "ok": True,
            "download": data.get("download", {}).get("bandwidth"),
            "upload":   data.get("upload", {}).get("bandwidth"),
            "latency":  data.get("ping", {}).get("latency"),
            "jitter":   data.get("ping", {}).get("jitter"),
            "packet_loss": data.get("packetLoss"),
            "isp":    data.get("isp"),
            "server": data.get("server", {}).get("name"),
            "url":    data.get("result", {}).get("url"),
        }
    except Exception as exc:
        return {"ok": False, "error": str(exc)[:400]}


PAGE = r"""<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<meta name="theme-color" content="#070b14">
<title>IVT Control</title>
<link rel="preconnect" href="https://fonts.googleapis.com">
<link rel="preconnect" href="https://fonts.gstatic.com" crossorigin>
<link href="https://fonts.googleapis.com/css2?family=Inter:wght@400;500;600;700;800&family=JetBrains+Mono:wght@400;500;700&display=swap" rel="stylesheet">
<link rel="stylesheet" href="https://cdn.jsdelivr.net/npm/xterm@5.3.0/css/xterm.css">
<script src="https://cdn.jsdelivr.net/npm/xterm@5.3.0/lib/xterm.min.js"></script>
<script src="https://cdn.jsdelivr.net/npm/xterm-addon-fit@0.8.0/lib/xterm-addon-fit.min.js"></script>
<script src="https://cdn.jsdelivr.net/npm/xterm-addon-search@0.11.0/lib/xterm-addon-search.min.js"></script>
<style>
:root{--bg:#f5f6f8;--panel:#fff;--ink:#1d1f23;--muted:#6b7280;--faint:#98a2b3;--line:#e3e6ec;--line2:#eef0f4;--subtle:#fafbfc;--subtle2:#fcfcfd;--iconbg:#f2f4f7;--btn:#fff;--btnhover:#f7f8fa;--text2:#344054;--text3:#475467;--icon:#667085;--orange:#f6821f;--orange-d:#cf6210;--orange-l:#fff4e8;--green:#12a150;--green-l:#e9f8ef;--green-b:#cceedd;--red:#d92d20;--red-l:#fef3f2;--red-b:#fbd5d2;--shadow:0 1px 2px rgba(16,24,40,.05);--shadowh:0 6px 20px rgba(16,24,40,.10);--scroll:#cbd2dc;--scrollh:#a9b2c0}
html[data-theme="dark"]{--bg:#101722;--panel:#1a2330;--ink:#eef3fb;--muted:#a3b1c6;--faint:#6d7d95;--line:#2b3749;--line2:#212c3b;--subtle:#1d2736;--subtle2:#18212e;--iconbg:#242f40;--btn:#1d2736;--btnhover:#283447;--text2:#dbe4f1;--text3:#bcc9db;--icon:#94a3b8;--orange:#ff8c2b;--orange-d:#ffb27a;--orange-l:#2b1c0f;--green:#34d399;--green-l:#0f2a20;--green-b:#1d4d3b;--red:#ff6b5e;--red-l:#2b1618;--red-b:#5a2a2d;--shadow:0 1px 2px rgba(0,0,0,.25);--shadowh:0 10px 28px rgba(0,0,0,.38);--scroll:#2b3648;--scrollh:#3d4b61}
*{box-sizing:border-box;scrollbar-width:thin;scrollbar-color:var(--scrollh) transparent}
::-webkit-scrollbar{width:5px;height:5px}::-webkit-scrollbar-track{background:transparent}
::-webkit-scrollbar-thumb{background:var(--scrollh);border-radius:8px}
html,body{height:100%}
body{margin:0;color:var(--ink);background:var(--bg);font-family:'Inter',-apple-system,BlinkMacSystemFont,'Segoe UI',sans-serif;font-size:13px;line-height:1.45;overflow:hidden}
button,input,select{font:inherit}button{cursor:pointer}svg{display:block}
.app{display:grid;grid-template-columns:238px minmax(0,1fr);height:100vh}
.side{background:linear-gradient(175deg,var(--panel),var(--subtle2));display:flex;flex-direction:column;overflow:hidden;box-shadow:1px 0 0 var(--line)}
.brand{height:62px;display:flex;align-items:center;gap:10px;padding:0 18px;flex:0 0 auto}
.mark{width:30px;height:30px;border-radius:9px 3px 9px 3px;display:grid;place-items:center;background:var(--orange);color:#fff;flex:0 0 auto;box-shadow:0 2px 8px rgba(246,130,31,.28)}
.mark svg{width:19px;height:19px}
.bname{font-size:14px;font-weight:700;letter-spacing:-.02em;line-height:1.1}
.bname small{display:block;font-size:9px;font-weight:600;letter-spacing:.13em;color:var(--faint);margin-top:2px}
.cap{font-size:10px;font-weight:700;letter-spacing:.1em;color:var(--faint);padding:18px 20px 8px;text-transform:uppercase}
.nav{display:grid;gap:1px;padding:0 8px}
.nav button{width:100%;height:38px;display:flex;align-items:center;gap:11px;padding:0 12px;border:0;border-radius:5px;background:transparent;color:var(--text3);font-size:12.5px;font-weight:500;text-align:left;position:relative}
.nav button svg{width:17px;height:17px;color:var(--icon)}
.nav button:hover{background:var(--subtle);color:var(--ink)}
.nav button.on{background:var(--orange-l);color:var(--orange-d);font-weight:650}
.nav button.on svg{color:var(--orange)}
.nav button.on:before{content:'';position:absolute;left:0;top:8px;bottom:8px;width:3px;border-radius:0 3px 3px 0;background:var(--orange)}
.sidefoot{margin:auto 14px 16px;padding:12px;border:1px solid var(--line);border-radius:6px;background:var(--subtle)}
.sidefoot b{font-size:10px;font-weight:700;letter-spacing:.08em;color:var(--text2);display:flex;align-items:center}
.dot{display:inline-block;width:7px;height:7px;border-radius:50%;background:var(--green);margin-right:7px;box-shadow:0 0 0 3px var(--green-l)}
.main{min-width:0;height:100vh;overflow:auto;overflow-x:hidden;display:flex;flex-direction:column}
.top{height:62px;flex:0 0 auto;display:flex;align-items:center;justify-content:space-between;gap:16px;padding:0 26px;background:linear-gradient(100deg,var(--panel),var(--subtle2));box-shadow:0 1px 0 var(--line)}
h1{margin:2px 0 0;font-size:19px;font-weight:700;letter-spacing:-.035em;line-height:1.2}
.tools{display:flex;align-items:center;gap:8px}
.pill{display:inline-flex;align-items:center;gap:7px;height:28px;padding:0 10px;border:1px solid var(--line);border-radius:5px;background:var(--subtle);font-size:11px;font-weight:650;color:var(--text2)}
.ib,.btn{display:inline-flex;align-items:center;justify-content:center;gap:6px;height:30px;padding:0 10px;border:1px solid var(--line);border-radius:5px;background:var(--btn);color:var(--text2);font-size:11.5px;font-weight:600}
.ib{width:30px;padding:0}
.ib svg,.btn svg{width:14px;height:14px;color:var(--icon)}
.ib:hover,.btn:hover{background:var(--btnhover);border-color:var(--faint)}
.btn.pri{background:var(--orange);border-color:var(--orange);color:#fff;box-shadow:0 2px 6px rgba(246,130,31,.22)}
.btn.pri svg{color:#fff}.btn.pri:hover{background:var(--orange-d);border-color:var(--orange-d)}
.btn.dan{color:var(--red);border-color:var(--red-b);background:var(--red-l)}.btn.dan svg{color:var(--red)}
.btn:disabled{opacity:.5;cursor:default}
.page{padding:16px 26px 22px;display:none}.page.on{display:block}
.grid{display:grid;gap:12px}
.metrics{grid-template-columns:repeat(4,minmax(0,1fr));margin-bottom:12px}
.card{min-width:0;background:var(--panel);border:1px solid var(--line);border-radius:15px 5px 15px 5px;padding:13px 15px;box-shadow:var(--shadow);overflow:hidden;position:relative}
.card.a{border-radius:5px 17px 5px 17px}.card.b{border-radius:17px 17px 5px 17px}.card.c{border-radius:5px 17px 17px 17px}
.card:hover{box-shadow:var(--shadowh);border-color:var(--faint)}
.card:before{content:'';position:absolute;top:0;left:16px;width:44px;height:3px;border-radius:0 0 3px 3px;background:var(--orange);transform:skewX(-28deg);transform-origin:top}
.card.a:before{left:auto;right:16px;background:var(--green)}
.card.b:before{background:#5b7cfa}
.card.c:before{right:16px;left:auto;background:var(--orange)}
.mh{display:flex;align-items:center;justify-content:space-between;gap:8px;font-size:10.5px;font-weight:700;letter-spacing:.08em;text-transform:uppercase;color:var(--faint)}
.tile{width:28px;height:28px;border-radius:9px 3px 9px 3px;display:grid;place-items:center;background:var(--iconbg);border:1px solid var(--line);color:var(--orange);transform:skewX(-9deg)}
.tile svg{transform:skewX(9deg);width:15px;height:15px;color:inherit}
.mv{font-size:23px;font-weight:700;letter-spacing:-.045em;margin:8px 0 2px;line-height:1.1;font-variant-numeric:tabular-nums}
.mv.sm{font-size:16px;letter-spacing:-.02em}
.mf{font-size:10.5px;color:var(--muted)}
.meter{height:3px;border-radius:3px;background:var(--line2);margin-top:10px;overflow:hidden}
.meter i{display:block;height:100%;border-radius:3px;background:linear-gradient(90deg,var(--orange),#fbbd6b);width:0;transition:width .5s}
.over{grid-template-columns:minmax(0,1.45fr) minmax(260px,.8fr);margin-bottom:12px}
.row2{grid-template-columns:1fr 1fr;margin-bottom:12px}
.hd{display:flex;align-items:center;justify-content:space-between;gap:10px;margin-bottom:13px}
.hd h2{margin:0;font-size:13.5px;font-weight:700;letter-spacing:-.015em}
.rows{display:grid;gap:0}
.row{display:flex;align-items:center;justify-content:space-between;gap:10px;padding:8px 11px;border-radius:6px;background:var(--subtle2);margin-bottom:5px}
.row:last-child{margin-bottom:0}
.row .n{font-size:12px;font-weight:600;display:flex;align-items:center;gap:9px;color:var(--text2)}
.row .n svg{width:14px;height:14px;color:var(--faint)}
.tag{display:inline-flex;align-items:center;gap:5px;font-size:10px;font-weight:700;padding:3px 8px;border-radius:6px 2px 6px 2px;background:var(--green-l);color:var(--green);border:1px solid var(--green-b);transform:skewX(-8deg)}
.tag:before{content:'';width:5px;height:5px;border-radius:50%;background:currentColor;transform:skewX(8deg)}
.tag.off{background:var(--red-l);color:var(--red);border-color:var(--red-b)}
.info{display:grid;gap:0}
.il{display:flex;justify-content:space-between;gap:14px;padding:7px 10px;font-size:11.5px;border-radius:5px}
.info .il:nth-child(odd){background:var(--subtle2)}
.il span{color:var(--muted)}.il strong{text-align:right;font-weight:600;overflow-wrap:anywhere;font-variant-numeric:tabular-nums}
.nt{display:grid;grid-template-columns:repeat(3,minmax(0,1fr));gap:10px}
.nv{font-size:16px;font-weight:700;letter-spacing:-.02em;margin-top:3px;font-variant-numeric:tabular-nums}
.quick{display:grid;grid-template-columns:repeat(3,minmax(0,1fr));gap:9px}
.qa{display:flex;align-items:center;gap:9px;padding:11px;border:1px solid var(--line);border-radius:6px;background:var(--panel);color:var(--text2);text-align:left;transition:.14s}
.qa:hover{border-color:var(--orange);background:var(--orange-l)}
.qa svg{width:17px;height:17px;flex:0 0 auto;color:var(--orange)}
.qa b{font-size:11.5px;display:block;font-weight:650}
.qa small{font-size:10px;color:var(--muted);display:block}
.tcard{padding:0;overflow:hidden}
.ttop{display:flex;align-items:center;justify-content:space-between;gap:10px;padding:11px 14px;flex-wrap:wrap}
.ttitle{font-size:12.5px;font-weight:700}
.acts{display:flex;gap:6px;flex-wrap:wrap}
.acts .btn{height:27px;padding:0 8px;font-size:10.5px}
.login{display:flex;gap:7px;align-items:center;flex-wrap:wrap;padding:10px 13px;background:var(--subtle2)}
.login input{width:150px;max-width:100%;height:30px;background:var(--panel);border:1px solid var(--line);color:var(--ink);border-radius:5px;padding:0 9px;outline:0;font-size:11.5px}
.login input:focus{border-color:var(--orange);box-shadow:0 0 0 3px rgba(246,130,31,.13)}
.lstat{font-size:10.5px;color:var(--muted);margin-left:auto}
.wrap{background:linear-gradient(180deg,rgba(255,255,255,.03),transparent 130px),#0b1320;padding:9px 11px;min-height:320px;overflow:hidden}
.inst{height:330px;min-width:0;width:100%}.inst .xterm{height:100%;width:100%!important;padding:4px}
.tfoot{display:flex;justify-content:space-between;gap:10px;flex-wrap:wrap;padding:8px 13px;background:var(--subtle);font-size:10.5px;color:var(--muted)}
table{width:100%;border-collapse:collapse;font-size:11.5px}
th,td{text-align:left;padding:10px 12px}
th{color:var(--faint);font-size:10px;letter-spacing:.08em;text-transform:uppercase;font-weight:700;background:var(--subtle)}
tbody tr:nth-child(even){background:var(--subtle2)}
.logbox{white-space:pre-wrap;overflow-wrap:anywhere;background:#0b1320;border:1px solid var(--line);border-radius:5px;padding:13px;min-height:260px;max-height:56vh;overflow:auto;font:11px/1.6 'JetBrains Mono',monospace;color:#ccd9ec}
select{height:30px;background:var(--panel);color:var(--ink);border:1px solid var(--line);border-radius:5px;padding:0 9px;font-size:11.5px}
.toast{position:fixed;right:20px;bottom:20px;z-index:99;padding:10px 14px;border-radius:6px;font-size:11.5px;font-weight:600;background:var(--text2);color:var(--panel);box-shadow:0 12px 32px rgba(0,0,0,.22);display:none}
.toast.on{display:block}
@media(max-width:900px){.app{grid-template-columns:64px minmax(0,1fr)}.bname,.cap,.sidefoot,.nav button span{display:none}.nav button{justify-content:center;padding:0}.page{padding:16px}.over,.row2{grid-template-columns:1fr}}
@media(max-width:640px){.app{display:block}.side{position:sticky;top:0;z-index:8;flex-direction:row;justify-content:space-between}.brand{height:52px}.nav{display:flex;padding:0 8px}.nav button{width:36px;height:36px}.top{padding:0 14px}.metrics{grid-template-columns:repeat(2,minmax(0,1fr))}}
</style>
</head>
<body>
<script>(function(){var t=localStorage.getItem('ivt-theme')||'light';document.documentElement.dataset.theme=t;window.toggleTheme=function(){var n=document.documentElement.dataset.theme==='dark'?'light':'dark';document.documentElement.dataset.theme=n;localStorage.setItem('ivt-theme',n);var u=document.querySelector('#themeBtn use');if(u)u.setAttribute('href',n==='dark'?'#i-sun':'#i-moon');};})();</script>
<svg width="0" height="0" style="position:absolute" aria-hidden="true">
 <symbol id="i-grid" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.7" stroke-linecap="round" stroke-linejoin="round"><rect x="3" y="3" width="7" height="7" rx="1.5"/><rect x="14" y="3" width="7" height="7" rx="1.5"/><rect x="3" y="14" width="7" height="7" rx="1.5"/><rect x="14" y="14" width="7" height="7" rx="1.5"/></symbol>
 <symbol id="i-term" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.7" stroke-linecap="round" stroke-linejoin="round"><rect x="2.5" y="4" width="19" height="16" rx="2"/><path d="M6.5 9l3 3-3 3m6 0h5"/></symbol>
 <symbol id="i-stack" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.7" stroke-linecap="round" stroke-linejoin="round"><path d="M12 3l9 4.5-9 4.5-9-4.5z"/><path d="M3 12l9 4.5 9-4.5M3 16.5l9 4.5 9-4.5"/></symbol>
 <symbol id="i-file" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.7" stroke-linecap="round" stroke-linejoin="round"><path d="M13 2H6a2 2 0 00-2 2v16a2 2 0 002 2h12a2 2 0 002-2V9z"/><path d="M13 2v7h7M8 13h8M8 17h5"/></symbol>
 <symbol id="i-cpu" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.7" stroke-linecap="round" stroke-linejoin="round"><rect x="6" y="6" width="12" height="12" rx="2"/><rect x="10" y="10" width="4" height="4" rx=".5"/><path d="M9 2v4m6-4v4M9 18v4m6-4v4M2 9h4m-4 6h4m12-6h4m-4 6h4"/></symbol>
 <symbol id="i-ref" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.7" stroke-linecap="round" stroke-linejoin="round"><path d="M20.5 11a8.5 8.5 0 10-2.4 6.5"/><path d="M20.5 4v7h-7"/></symbol>
 <symbol id="i-copy" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.7" stroke-linecap="round" stroke-linejoin="round"><rect x="8" y="8" width="12" height="12" rx="2"/><path d="M16 8V6a2 2 0 00-2-2H6a2 2 0 00-2 2v8a2 2 0 002 2h2"/></symbol>
 <symbol id="i-paste" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.7" stroke-linecap="round" stroke-linejoin="round"><rect x="5" y="5" width="14" height="16" rx="2"/><path d="M9 3h6v4H9zM9 12h6m-6 4h4"/></symbol>
 <symbol id="i-clear" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.7" stroke-linecap="round" stroke-linejoin="round"><path d="M4 7h16M9 7V4h6v3m-9 0l1 14h10l1-14M10 11v6m4-6v6"/></symbol>
 <symbol id="i-search" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.7" stroke-linecap="round" stroke-linejoin="round"><circle cx="10.5" cy="10.5" r="6.5"/><path d="M15.5 15.5L21 21"/></symbol>
 <symbol id="i-dl" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.7" stroke-linecap="round" stroke-linejoin="round"><path d="M12 3v12m-5-5l5 5 5-5M4 20h16"/></symbol>
 <symbol id="i-ex" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.7" stroke-linecap="round" stroke-linejoin="round"><path d="M8 3H3v5m13-5h5v5M8 21H3v-5m13 5h5v-5"/></symbol>
 <symbol id="i-bolt" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.7" stroke-linecap="round" stroke-linejoin="round"><path d="M13 2L4 14h7l-1 8 9-12h-7z"/></symbol>
 <symbol id="i-mem" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.7" stroke-linecap="round" stroke-linejoin="round"><rect x="2.5" y="7" width="19" height="10" rx="2"/><path d="M6 7v10m4-10v10m4-10v10m4-10v10"/></symbol>
 <symbol id="i-disk" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.7" stroke-linecap="round" stroke-linejoin="round"><circle cx="12" cy="12" r="9"/><circle cx="12" cy="12" r="3"/><path d="M12 3v6"/></symbol>
 <symbol id="i-clock" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.7" stroke-linecap="round" stroke-linejoin="round"><circle cx="12" cy="12" r="9"/><path d="M12 7v5l4 2"/></symbol>
 <symbol id="i-play" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.7" stroke-linecap="round" stroke-linejoin="round"><path d="M7 4.5l12 7.5-12 7.5z"/></symbol>
 <symbol id="i-stop" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.7" stroke-linecap="round" stroke-linejoin="round"><rect x="5" y="5" width="14" height="14" rx="2"/></symbol>
 <symbol id="i-restart" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.7" stroke-linecap="round" stroke-linejoin="round"><path d="M4 11a8 8 0 1014-5"/><path d="M4 4v7h7"/></symbol>
 <symbol id="i-moon" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.7" stroke-linecap="round" stroke-linejoin="round"><path d="M20 14.5A8.5 8.5 0 019.5 4a8.5 8.5 0 1010.5 10.5z"/></symbol>
 <symbol id="i-sun" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.7" stroke-linecap="round" stroke-linejoin="round"><circle cx="12" cy="12" r="4"/><path d="M12 2v2m0 16v2M4.9 4.9l1.4 1.4m11.4 11.4l1.4 1.4M2 12h2m16 0h2M4.9 19.1l1.4-1.4M17.7 6.3l1.4-1.4"/></symbol>
</svg>
<div class="app">
<aside class="side">
 <div class="brand"><div class="mark"><svg width="20" height="20" viewBox="0 0 32 32" fill="none" stroke="currentColor" stroke-width="2.6" stroke-linecap="round" stroke-linejoin="round"><path d="M16 3.2 27 7.6v7.2c0 6.4-4.4 10.7-11 13.2C9.4 25.5 5 21.2 5 14.8V7.6z"/></svg></div><div class="bname">IVT CONTROL<small>INFRASTRUCTURE</small></div></div>
 <div><div class="cap">WORKSPACE</div>
  <nav class="nav">
   <button class="on" data-p="dash"><svg><use href="#i-grid"/></svg><span>Overview</span></button>
   <button data-p="terminal"><svg><use href="#i-term"/></svg><span>Terminal</span></button>
   <button data-p="services"><svg><use href="#i-stack"/></svg><span>Services</span></button>
   <button data-p="logs"><svg><use href="#i-file"/></svg><span>Logs</span></button>
   <button data-p="system"><svg><use href="#i-cpu"/></svg><span>System</span></button>
  </nav>
 </div>
 <div class="sidefoot"><b><span class="dot"></span>SYSTEM ONLINE</b></div>
</aside>
<main class="main">
<header class="top">
 <div><h1 id="ttl">Command center</h1></div>
 <div class="tools"><div class="pill"><span class="dot"></span>LIVE</div><button class="ib" id="themeBtn" onclick="toggleTheme()"><svg><use href="#i-moon"/></svg></button><button class="ib" onclick="refreshAll()"><svg><use href="#i-ref"/></svg></button></div>
</header>
<section class="page on" id="dash">
 <div class="grid metrics">
  <div class="card"><div class="mh">CPU LOAD <span class="tile"><svg><use href="#i-bolt"/></svg></span></div><div class="mv" id="cpu">—</div></div>
  <div class="card a"><div class="mh">MEMORY <span class="tile"><svg><use href="#i-mem"/></svg></span></div><div class="mv" id="ram">—</div><div class="mf" id="ramf"></div><div class="meter"><i id="rmeter"></i></div></div>
  <div class="card b"><div class="mh">STORAGE <span class="tile"><svg><use href="#i-disk"/></svg></span></div><div class="mv" id="disk">—</div><div class="mf" id="diskf"></div><div class="meter"><i id="dmeter"></i></div></div>
  <div class="card c"><div class="mh">UPTIME <span class="tile"><svg><use href="#i-clock"/></svg></span></div><div class="mv sm" id="up">—</div></div>
 </div>
 <div class="grid over">
  <div class="card b">
   <div class="hd"><h2>Service health</h2><button class="btn" onclick="go('services')">Manage <svg><use href="#i-ex"/></svg></button></div>
   <div class="rows" id="srows">Loading…</div>
  </div>
  <div class="card a"><div class="hd"><h2>System overview</h2></div><div class="info" id="sinfo"></div></div>
 </div>
 <div class="grid row2">
  <div class="card">
   <div class="hd"><h2>Network &amp; speed</h2><button class="btn pri" id="stbtn" onclick="runSpeed()"><svg><use href="#i-bolt"/></svg>Run test</button></div>
   <div class="nt"><div><div class="mf">DOWN</div><div class="nv" id="sd">—</div></div><div><div class="mf">UP</div><div class="nv" id="su">—</div></div><div><div class="mf">PING</div><div class="nv" id="sp">—</div></div></div>
   <div class="mf" id="smsg" style="margin-top:8px"></div>
  </div>
  <div class="card a"><div class="hd"><h2>Quick actions</h2></div>
   <div class="quick">
    <button class="qa" onclick="go('terminal')"><svg><use href="#i-term"/></svg><span><b>SSH</b><small>Terminal</small></span></button>
    <button class="qa" onclick="go('logs')"><svg><use href="#i-file"/></svg><span><b>Logs</b><small>All logs</small></span></button>
    <button class="qa" onclick="go('services')"><svg><use href="#i-restart"/></svg><span><b>Units</b><small>Restart</small></span></button>
   </div>
  </div>
 </div>
</section>
<section class="page" id="terminal">
 <div class="card tcard">
  <div class="ttop"><div class="ttitle">Terminal</div>
   <div class="acts">
    <button class="btn" onclick="copySel()"><svg><use href="#i-copy"/></svg>Copy</button>
    <button class="btn" onclick="pasteClip()"><svg><use href="#i-paste"/></svg>Paste</button>
    <button class="btn" onclick="clearTerm()"><svg><use href="#i-clear"/></svg>Clear</button>
    <button class="btn" onclick="saveTerm()"><svg><use href="#i-dl"/></svg>Log</button>
   </div>
  </div>
  <div class="login"><button class="btn pri" onclick="connect(activeTerm())"><svg><use href="#i-play"/></svg>Connect</button><button class="btn dan" onclick="disconnect(activeTerm())"><svg><use href="#i-stop"/></svg>Disconnect</button><span class="lstat" id="tstat">Not connected</span></div>
  <div class="wrap"><div id="mterm" class="inst"></div></div>
  <div class="tfoot"><span id="conn">● Disconnected</span></div>
 </div>
</section>
<section class="page" id="services">
 <div class="card">
  <div class="hd"><h2>Service manager</h2><button class="btn" onclick="loadServices()"><svg><use href="#i-ref"/></svg>Refresh</button></div>
  <div style="overflow:auto"><table><thead><tr><th>Unit</th><th>Status</th><th style="text-align:right">Action</th></tr></thead><tbody id="stbl"></tbody></table></div>
 </div>
</section>
<section class="page" id="logs">
 <div class="card">
  <div class="hd"><h2>Logs</h2><div style="display:flex;gap:7px"><select id="ls" onchange="loadLogs()"><option value="system">System</option><option value="ivt-api">IVT API</option><option value="ivt-link-master">IVT Link Master</option></select><button class="btn" onclick="downloadLog()"><svg><use href="#i-dl"/></svg>Download</button><button class="btn" onclick="loadLogs()"><svg><use href="#i-ref"/></svg></button></div></div>
  <pre class="logbox" id="lout">Select a log.</pre>
 </div>
</section>
<section class="page" id="system">
 <div class="card">
  <div class="hd"><h2>System information</h2><button class="btn" onclick="loadSystem()"><svg><use href="#i-ref"/></svg>Refresh</button></div>
  <div class="info" id="sdet"></div>
 </div>
</section>
</main>
</div>
<div class="toast" id="toast"></div>
<script>
const $=id=>document.getElementById(id);
const ti=document.querySelector('#themeBtn use');if(ti)ti.setAttribute('href',document.documentElement.dataset.theme==='dark'?'#i-sun':'#i-moon');
const titles={dash:['Command center'],terminal:['Terminal'],services:['Service manager'],logs:['Logs'],system:['System information']};
function toast(m){const e=$('toast');e.textContent=m;e.classList.add('on');setTimeout(()=>e.classList.remove('on'),2600)}
function go(p){document.querySelectorAll('.page').forEach(x=>x.classList.remove('on'));$(p).classList.add('on');document.querySelectorAll('.nav button').forEach(b=>b.classList.toggle('on',b.dataset.p===p));$('ttl').textContent=titles[p][0];if(p==='terminal')setTimeout(fitAll,120);if(p==='services')loadServices();if(p==='logs')loadLogs();if(p==='system')loadSystem()}
document.querySelectorAll('.nav button').forEach(b=>b.onclick=()=>go(b.dataset.p));
async function jget(u){const r=await fetch(u,{cache:'no-store'});if(!r.ok)throw Error('HTTP '+r.status);return r.json()}
function bytes(n){if(!n)return '0 B';const u=['B','KB','MB','GB','TB'];let i=0;while(n>=1024&&i<u.length-1){n/=1024;i++}return n.toFixed(i?1:0)+' '+u[i]}
function esc(s){return String(s??'').replace(/[&<>"']/g,c=>({'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;',"'":'&#39;'}[c]))}
async function loadMetrics(){try{const d=await jget('/api/metrics');$('cpu').textContent=d.load;$('ram').textContent=d.memory_percent+'%';$('ramf').textContent=bytes(d.memory_used)+' / '+bytes(d.memory_total);$('disk').textContent=d.disk.total?Math.round(d.disk.used*100/d.disk.total)+'%':'N/A';$('diskf').textContent=bytes(d.disk.used)+' / '+bytes(d.disk.total);$('rmeter').style.width=d.memory_percent+'%';$('dmeter').style.width=(d.disk.total?Math.round(d.disk.used*100/d.disk.total):0)+'%';$('up').textContent=String(d.uptime).replace('up ','');$('sinfo').innerHTML=[['Host',d.hostname],['Platform',d.platform],['Kernel',d.kernel],['Available',bytes(d.memory_free)]].map(x=>'<div class="il"><span>'+x[0]+'</span><strong>'+esc(x[1])+'</strong></div>').join('')}catch(e){$('sinfo').textContent='Metrics unavailable'}}
async function loadServices(){try{const d=await jget('/api/services');const tag=s=>'<span class="tag '+(s==='active'?'':'off')+'">'+esc(s)+'</span>';$('srows').innerHTML=d.map(s=>'<div class="row"><span class="n"><svg><use href="#i-stack"/></svg>'+esc(s.name)+'</span>'+tag(s.state)+'</div>').join('');$('stbl').innerHTML=d.map(s=>'<tr><td>'+esc(s.name)+'</td><td>'+tag(s.state)+'</td><td style="text-align:right"><button class="btn" onclick="svcAction(\''+s.name+'\',\'restart\')"><svg><use href="#i-restart"/></svg>Restart</button></td></tr>').join('')}catch(e){$('srows').textContent='Services unavailable'}}
async function svcAction(n,a){toast('Sending '+a+' to '+n);try{const r=await fetch('/api/service/'+encodeURIComponent(n)+'/'+a,{method:'POST'});if(!r.ok)throw Error('HTTP '+r.status);toast('Request sent');setTimeout(loadServices,1200)}catch(e){toast('Failed: '+e.message)}}
async function loadSystem(){try{const d=await jget('/api/metrics');$('sdet').innerHTML=Object.entries({Hostname:d.hostname,Platform:d.platform,Kernel:d.kernel,'CPU load':d.load,Uptime:d.uptime,'Memory total':bytes(d.memory_total),'Memory used':bytes(d.memory_used),'Memory free':bytes(d.memory_free),'Disk total':bytes(d.disk.total),'Disk used':bytes(d.disk.used)}).map(x=>'<div class="il"><span>'+esc(x[0])+'</span><strong>'+esc(x[1])+'</strong></div>').join('')}catch(e){$('sdet').textContent='Unavailable'}}
async function loadLogs(){try{const n=$('ls').value;const r=await fetch('/api/logs/'+encodeURIComponent(n),{cache:'no-store'});$('lout').textContent=await r.text()}catch(e){$('lout').textContent='Log unavailable'}}
async function downloadLog(){const b=new Blob([await (await fetch('/api/logs/'+encodeURIComponent($('ls').value),{cache:'no-store'})).text()],{type:'text/plain'});const u=URL.createObjectURL(b);const a=document.createElement('a');a.href=u;a.download='ivt-full.log';a.click();URL.revokeObjectURL(u)}
function bps(v){return v?((v*8/1000000).toFixed(1)+' Mbps'):'N/A'}
async function runSpeed(){const b=$('stbtn');b.disabled=true;$('smsg').textContent='Measuring…';try{const d=await jget('/api/speedtest');if(!d.ok){$('smsg').textContent=d.error||'Test failed'}else{$('sd').textContent=bps(d.download);$('su').textContent=bps(d.upload);$('sp').textContent=d.latency!=null?d.latency.toFixed(2)+' ms':'N/A';$('smsg').textContent=(d.server||'')+' · '+(d.isp||'')}}catch(e){$('smsg').textContent='Test failed: '+e.message}b.disabled=false}
async function refreshAll(){await Promise.all([loadMetrics(),loadServices()]);if($('system').classList.contains('on'))loadSystem();if($('logs').classList.contains('on'))loadLogs()}
setInterval(refreshAll,5000);refreshAll();
const terms=[];let tabIndex=0,fsize=13;
function makeTerm(id){const t=new Terminal({cursorBlink:true,scrollback:12000,fontSize:fsize,fontFamily:"'JetBrains Mono',monospace",theme:{background:'#0b1320',foreground:'#dce6f5',cursor:'#f6821f',cursorAccent:'#0b1320',selectionBackground:'#2b426788',black:'#0b1320',red:'#ff6b6e',green:'#4ed7a1',yellow:'#f4bd62',blue:'#6c9dff',magenta:'#c792ea',cyan:'#4dd6e8',white:'#dce6f5',brightBlack:'#5b6b82',brightRed:'#ff9093',brightGreen:'#7ae8bb',brightYellow:'#ffd489',brightBlue:'#9bbaff',brightMagenta:'#dcb6ff',brightCyan:'#84e8f2',brightWhite:'#ffffff'}});const f=new FitAddon.FitAddon(),s=new SearchAddon.SearchAddon();t.loadAddon(f);t.loadAddon(s);t.open($(id));const o={term:t,fit:f,search:s,id:id,ws:null,sid:null,stop:false,retry:null};t.onData(d=>{if(o.ws&&o.ws.readyState===1)o.ws.send(JSON.stringify({type:'input',data:d}))});t.onResize(z=>{if(o.ws&&o.ws.readyState===1)o.ws.send(JSON.stringify({type:'resize',cols:z.cols,rows:z.rows}))});terms.push(o);setTimeout(()=>{try{f.fit()}catch(e){}},140);return o}
const mterm=makeTerm('mterm');
function activeTerm(){return terms[tabIndex]||mterm}
function fitAll(){terms.forEach(t=>{try{t.fit.fit()}catch(e){}})}
window.addEventListener('resize',()=>setTimeout(fitAll,120));
function sock(){return (location.protocol==='https:'?'wss://':'ws://')+location.host+'/terminal'}
function status(o,m){$('tstat').textContent=m;$('conn').textContent='● '+m}
function attach(o,mode,extra){if(o.ws)try{o.ws.close()}catch(e){}o.stop=false;const ws=new WebSocket(sock());o.ws=ws;ws.onopen=()=>ws.send(JSON.stringify(Object.assign({type:mode},extra)));ws.onmessage=e=>{let d;try{d=JSON.parse(e.data)}catch(x){o.term.write(e.data);return}if(d.type==='ready'){o.sid=d.session_id;try{localStorage.setItem('ivt-'+o.id,o.sid)}catch(x){}status(o,'Connected');if(d.resumed)o.term.writeln('\r\n[Session reconnected]\r\n');if(ws.readyState===1)ws.send(JSON.stringify({type:'resize',cols:o.term.cols,rows:o.term.rows}));o.term.focus()}else if(d.type==='output')o.term.write(d.data);else if(d.type==='error'){o.term.writeln('\r\n[ERROR] '+d.message+'\r\n');status(o,'Connection error')}else if(d.type==='closed'){o.term.writeln('\r\n[Process ended]\r\n');o.sid=null}};ws.onclose=()=>{if(o.ws===ws)o.ws=null;if(o.stop){status(o,'Disconnected');return}if(o.sid){status(o,'Reconnecting…');clearTimeout(o.retry);o.retry=setTimeout(()=>resume(o),2200)}else status(o,'Disconnected')};ws.onerror=()=>status(o,'Connection error')}
function resume(o){if(!o.sid){try{o.sid=localStorage.getItem('ivt-'+o.id)}catch(e){}}if(o.sid)attach(o,'resume',{session_id:o.sid})}
function connect(o){o.term.writeln('\r\n[Connecting to IVT Linux…]\r\n');attach(o,'login',{username:'container'})}
function disconnect(o){o.stop=true;clearTimeout(o.retry);if(o.ws)try{o.ws.close()}catch(e){}o.ws=null;o.sid=null;try{localStorage.removeItem('ivt-'+o.id)}catch(e){}status(o,'Disconnected')}
function clearTerm(){activeTerm().term.clear()}
async function copySel(){const s=activeTerm().term.getSelection();if(!s){toast('Select text first');return}try{await navigator.clipboard.writeText(s);toast('Copied')}catch(e){toast('Clipboard blocked')}}
async function pasteClip(){try{const v=await navigator.clipboard.readText();const o=activeTerm();if(o.ws&&o.ws.readyState===1)o.ws.send(JSON.stringify({type:'input',data:v}));else toast('Connect first')}catch(e){toast('Clipboard blocked')}}
function saveTerm(){const o=activeTerm(),b=o.term.buffer.active;let s='';for(let i=0;i<b.length;i++){const l=b.getLine(i);if(l)s+=l.translateToString(true)+'\n'}const u=URL.createObjectURL(new Blob([s],{type:'text/plain'}));const a=document.createElement('a');a.href=u;a.download='ivt-terminal.log';a.click();URL.revokeObjectURL(u)}
try{const saved=localStorage.getItem('ivt-mterm');if(saved){mterm.sid=saved;resume(mterm)}}catch(e){}
</script>
</body>
</html>
"""


# ---------------------------------------------------------------------------
# WebSocket terminal — in-process PTY (no sshd, no port 22)
# ---------------------------------------------------------------------------
class TerminalSession:
    def __init__(self, token, pid, master_fd, username):
        self.token      = token
        self.pid        = pid
        self.master_fd  = master_fd
        self.username   = username
        self.ws         = None
        self.buffer     = deque()
        self.buffer_size = 0
        self.lock       = asyncio.Lock()
        self.closed     = False
        self.created    = time.time()
        self.reader_task = None

    async def remember(self, text):
        self.buffer.append(text)
        self.buffer_size += len(text.encode("utf-8", errors="replace"))
        while self.buffer and self.buffer_size > SCROLLBACK_LIMIT:
            old = self.buffer.popleft()
            self.buffer_size -= len(old.encode("utf-8", errors="replace"))

    async def send(self, payload):
        async with self.lock:
            ws = self.ws
            if ws is not None and not ws.closed:
                try:
                    await ws.send_json(payload)
                except Exception:
                    self.ws = None

    async def read_output(self):
        loop  = asyncio.get_event_loop()
        queue = asyncio.Queue()

        def on_readable():
            try:
                data = os.read(self.master_fd, 4096)
                queue.put_nowait(data if data else None)
            except OSError:
                queue.put_nowait(None)

        try:
            loop.add_reader(self.master_fd, on_readable)
            while not self.closed:
                try:
                    data = await asyncio.wait_for(queue.get(), timeout=1.0)
                except asyncio.TimeoutError:
                    continue
                if data is None:
                    break
                text = data.decode("utf-8", errors="replace")
                await self.remember(text)
                await self.send({"type": "output", "data": text})
        except asyncio.CancelledError:
            raise
        except Exception as exc:
            await self.send({"type": "error", "message": str(exc)})
        finally:
            try:
                loop.remove_reader(self.master_fd)
            except Exception:
                pass
            self.closed = True
            await self.send({"type": "closed"})

    async def replay(self, ws):
        async with self.lock:
            if not ws.closed:
                for chunk in self.buffer:
                    await ws.send_json({"type": "output", "data": chunk})

    def write(self, data):
        try:
            os.write(self.master_fd, data.encode("utf-8"))
        except OSError:
            pass

    def resize(self, cols, rows):
        try:
            fcntl.ioctl(self.master_fd, termios.TIOCSWINSZ,
                        struct.pack("HHHH", rows, cols, 0, 0))
        except OSError:
            pass

    async def shutdown(self):
        self.closed = True
        try:
            os.kill(self.pid, signal.SIGHUP)
        except OSError:
            pass
        try:
            os.close(self.master_fd)
        except OSError:
            pass


def prune_sessions():
    for token in list(SESSIONS.keys()):
        s = SESSIONS[token]
        if s.closed or (s.reader_task and s.reader_task.done()):
            SESSIONS.pop(token, None)


async def dashboard(request):
    return web.Response(text=PAGE, content_type="text/html")

async def health(request):
    return web.Response(text="OK")

async def metrics(request):
    return web.json_response(system_metrics())

async def services(request):
    return web.json_response(service_data())

async def service_action(request):
    name   = request.match_info.get("name", "")
    action = request.match_info.get("action", "")
    if name not in ("ivt-api", "ivt-link-master") or action not in ("start", "stop", "restart"):
        raise web.HTTPNotFound()

    if name == "ivt-api":
        if action == "restart":
            asyncio.get_event_loop().call_later(0.4, lambda: os.execv(
                "/opt/ivt-venv/bin/python",
                ["/opt/ivt-venv/bin/python", "-u", "/ivt/os/api.py"],
            ))
            return web.json_response({"ok": True, "unit": name, "action": action, "note": "re-exec in progress"})
        return web.json_response({"ok": False, "error": "only 'restart' is supported for ivt-api"}, status=400)

    # ivt-link-master
    if action == "restart":
        try:
            subprocess.run(["pkill", "-f", "ivt-link-master.py"], timeout=2)
        except Exception:
            pass
        await asyncio.sleep(0.3)
        try:
            subprocess.Popen(
                ["/opt/ivt-venv/bin/python", "/ivt/os/ivt-link-master.py"],
                stdout=open(os.path.join(LOG_DIR, "ivt-link-master.log"), "a"),
                stderr=subprocess.STDOUT,
                start_new_session=True,
            )
            return web.json_response({"ok": True, "unit": name, "action": action})
        except Exception as exc:
            return web.json_response({"ok": False, "error": str(exc)}, status=500)
    return web.json_response({"ok": False, "error": "only 'restart' is supported"}, status=400)


async def logs(request):
    name = request.match_info.get("name", "system")
    try:
        return web.Response(text=read_log(name), content_type="text/plain")
    except ValueError:
        raise web.HTTPNotFound()


async def speed(request):
    return web.json_response(await speedtest_result())


async def create_session(username):
    master_fd, slave_fd = pty.openpty()

    def _preexec():
        try:
            os.setsid()
            fcntl.ioctl(0, termios.TIOCSCTTY, 0)
        except Exception:
            pass

    env = dict(os.environ)
    env.setdefault("TERM", "xterm-256color")
    proc = subprocess.Popen(
        ["/bin/bash", "-i"],
        stdin=slave_fd, stdout=slave_fd, stderr=slave_fd,
        preexec_fn=_preexec, env=env, close_fds=True,
    )
    os.close(slave_fd)

    token   = secrets.token_hex(16)
    session = TerminalSession(token, proc.pid, master_fd, username or "container")
    SESSIONS[token] = session
    session.reader_task = asyncio.create_task(session.read_output())
    return session


async def terminal(request):
    ws = web.WebSocketResponse(heartbeat=25, max_msg_size=2 * 1024 * 1024, compress=False)
    await ws.prepare(request)
    session = None

    try:
        first = await asyncio.wait_for(ws.receive(), timeout=30)
        if first.type != web.WSMsgType.TEXT:
            await ws.send_json({"type": "error", "message": "Login or resume required"})
            await ws.close()
            return ws

        try:
            data = json.loads(first.data)
        except Exception:
            await ws.send_json({"type": "error", "message": "Invalid request"})
            await ws.close()
            return ws

        mode = data.get("type")

        if mode == "login":
            session = await create_session(str(data.get("username", "")).strip() or "container")
        elif mode == "resume":
            token = str(data.get("session_id", ""))
            session = SESSIONS.get(token)
            if not session or session.closed:
                await ws.send_json({"type": "error", "message": "Session expired. Log in again."})
                await ws.close()
                return ws
        else:
            await ws.send_json({"type": "error", "message": "Unsupported request"})
            await ws.close()
            return ws

        prev = session.ws
        if prev is not None and prev is not ws and not prev.closed:
            try:
                await prev.close()
            except Exception:
                pass

        session.ws = ws
        await ws.send_json({
            "type": "ready",
            "session_id": session.token,
            "username": session.username,
            "resumed": mode == "resume",
        })
        await session.replay(ws)

        async for message in ws:
            if message.type == web.WSMsgType.TEXT:
                try:
                    item = json.loads(message.data)
                except Exception:
                    continue

                if item.get("type") == "input":
                    v = item.get("data", "")
                    if isinstance(v, str) and len(v) <= 65536 and not session.closed:
                        session.write(v)

                elif item.get("type") == "resize":
                    cols = max(20, min(300, int(item.get("cols", 120))))
                    rows = max(5,  min(120, int(item.get("rows", 35))))
                    session.resize(cols, rows)

                elif item.get("type") == "ping":
                    await ws.send_json({"type": "pong"})

            elif message.type == web.WSMsgType.ERROR:
                break

    except (asyncio.TimeoutError, asyncio.CancelledError):
        if not ws.closed:
            await ws.send_json({"type": "error", "message": "Connection timed out"})
        if isinstance(__import__("sys").exc_info()[1], asyncio.CancelledError):
            raise
    except Exception as exc:
        if not ws.closed:
            await ws.send_json({"type": "error", "message": str(exc)[:500]})
    finally:
        if session is not None and session.ws is ws:
            session.ws = None
        prune_sessions()
        if not ws.closed:
            await ws.close()
    return ws


async def cleanup_sessions(app):
    yield
    for s in list(SESSIONS.values()):
        await s.shutdown()
    SESSIONS.clear()


app = web.Application(client_max_size=2 * 1024 * 1024)
app.router.add_get("/", dashboard)
app.router.add_get("/health", health)
app.router.add_get("/api/metrics", metrics)
app.router.add_get("/api/services", services)
app.router.add_post("/api/service/{name}/{action}", service_action)
app.router.add_get("/api/logs/{name}", logs)
app.router.add_get("/api/speedtest", speed)
app.router.add_get("/terminal", terminal)
app.cleanup_ctx.append(cleanup_sessions)


if __name__ == "__main__":
    try:
        os.makedirs(os.path.join(RUN_DIR, "pids"), exist_ok=True)
        with open(os.path.join(RUN_DIR, "pids", "ivt-api.pid"), "w") as f:
            f.write(str(os.getpid()))
    except Exception:
        pass
    web.run_app(app, host="0.0.0.0", port=PORT, shutdown_timeout=5)
API_EOF

# ===========================================================================
# /ivt/os/ivt-link-master.py  (in-memory only — no disk writes)
# ===========================================================================
RUN cat > /ivt/os/ivt-link-master.py << 'LINK_EOF'
#!/usr/bin/env python3
import os, json, time, queue
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

LINK_SECRET  = os.environ.get("LINK_SECRET", "default-secret")
LINK_PORT    = int(os.environ.get("LINK_PORT", 8081))
STALE_AFTER  = 90

task_queue = queue.Queue()
worker_status = {"state": "DISCONNECTED", "ram": 0, "cpu": 0, "last_seen": 0}

def fresh():
    return worker_status["last_seen"] > 0 and (time.time() - worker_status["last_seen"]) < STALE_AFTER

class L(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    def log_message(self, *a): pass

    def _json(self, code, obj):
        body = json.dumps(obj).encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_POST(self):
        cl = int(self.headers.get("Content-Length", 0))
        try:
            data = json.loads(self.rfile.read(cl))
        except Exception:
            self._json(400, {"error": "invalid json"}); return

        if self.path == "/ivt-link/auth" and data.get("secret") == LINK_SECRET:
            worker_status["state"] = "CONNECTED"
            worker_status["last_seen"] = time.time()
            self._json(200, {"status": "auth_ok"}); return
        if self.path == "/ivt-link/heartbeat" and data.get("secret") == LINK_SECRET:
            worker_status["last_seen"] = time.time()
            worker_status["ram"] = data.get("ram", 0)
            worker_status["cpu"] = data.get("cpu", 0)
            worker_status["state"] = "CONNECTED"
            self._json(200, {"status": "ok"}); return
        if self.path == "/ivt-link/task" and data.get("secret") == LINK_SECRET:
            task_queue.put({k: v for k, v in data.items() if k != "secret"})
            self._json(200, {"status": "queued"}); return
        self._json(200, {"status": "ok"})

    def do_GET(self):
        if self.path == "/ivt-link/poll":
            try:
                self._json(200, task_queue.get(timeout=15))
            except queue.Empty:
                self.send_response(204); self.send_header("Content-Length", "0"); self.end_headers()
            return
        if self.path == "/ivt-link/status":
            if not fresh():
                worker_status["state"] = "DISCONNECTED"
            self._json(200, dict(worker_status)); return
        self.send_response(404); self.send_header("Content-Length", "0"); self.end_headers()

if __name__ == "__main__":
    print("[IVT-LINK MASTER] Listening on port %d" % LINK_PORT, flush=True)
    ThreadingHTTPServer(("0.0.0.0", LINK_PORT), L).serve_forever()
LINK_EOF

# ===========================================================================
# Entrypoint — non-fatal, no privileged ports, only writes to /tmp
# ===========================================================================
RUN cat > /entrypoint.sh << 'ENTRY_EOF'
#!/bin/sh
# NOTE: no "set -e" — every step is guarded.

echo "[ivt] ================================================"
echo "[ivt] IVT Master starting"
echo "[ivt] uid=$(id -u) gid=$(id -g) user=$(id -un 2>/dev/null || echo unknown)"
echo "[ivt] PORT=${PORT:-8080} LINK_PORT=${LINK_PORT:-8081}"
echo "[ivt] ================================================"

# All runtime state lives in /tmp — the only writable path at runtime.
mkdir -p \
  /tmp/ivt/run/ctrl \
  /tmp/ivt/run/pids \
  /tmp/ivt/run/state \
  /tmp/ivt/run/manual \
  /tmp/ivt/run/link \
  /tmp/ivt/log \
  2>/dev/null || echo "[ivt] WARN could not create /tmp/ivt dirs"

if (echo test > /tmp/ivt/run/.write_test) 2>/dev/null; then
  echo "[ivt] OK   /tmp/ivt/run is writable"
  rm -f /tmp/ivt/run/.write_test
else
  echo "[ivt] WARN /tmp/ivt/run is NOT writable — this is very unusual"
fi

# Start ivt-link-master in the background
if [ -x /opt/ivt-venv/bin/python ]; then
  /opt/ivt-venv/bin/python /ivt/os/ivt-link-master.py \
    > /tmp/ivt/log/ivt-link-master.log 2>&1 &
  LINK_PID=$!
  echo "$LINK_PID" > /tmp/ivt/run/pids/ivt-link-master.pid 2>/dev/null || true
  echo "[ivt] ivt-link-master started (pid $LINK_PID)"
else
  echo "[ivt] ERROR /opt/ivt-venv/bin/python is missing — venv broken"
fi

# Main process: api.py as PID 1
echo "[ivt] exec api.py on 0.0.0.0:${PORT:-8080}"
exec /opt/ivt-venv/bin/python -u /ivt/os/api.py
ENTRY_EOF

RUN chmod +x /entrypoint.sh /ivt/os/api.py /ivt/os/ivt-link-master.py

EXPOSE 8080 8081

HEALTHCHECK --interval=30s --timeout=5s --retries=3 \
    CMD curl -sf "http://127.0.0.1:${PORT:-8080}/health" || exit 1

ENTRYPOINT ["/entrypoint.sh"]
