#!/usr/bin/env xonsh

# Copyright (c) 2026 Toradex
# SPDX-License-Identifier: MIT

##
# This script opens the application page on the remote Chromium only after the
# VS Code debugger is attached, so breakpoints hit while the page loads are not
# missed. It uses only the Python standard library to talk to Chromium.
##

# use the xonsh environment to update the OS environment
$UPDATE_OS_ENVIRON = True
# Get the full log of error
$XONSH_SHOW_TRACEBACK = True
# always return if a cmd fails
$XONSH_SUBPROC_CMD_RAISE_ERROR = True


import base64
import json
import os
import socket
import struct
import sys
import time
import urllib.request
from urllib.parse import urlparse
from torizon_templates_utils.args import get_arg_not_empty
from torizon_templates_utils.errors import Error,Error_Out


CONNECT_TIMEOUT = 30
ATTACH_TIMEOUT = 60


class DevTools:
    """Minimal WebSocket client for the Chromium DevTools protocol"""

    def __init__(self, host, port):
        version_url = f"http://{host}:{port}/json/version"
        with urllib.request.urlopen(version_url, timeout=5) as response:
            path = urlparse(json.load(response)["webSocketDebuggerUrl"]).path

        self._id = 0
        self._socket = socket.create_connection((host, port), timeout=10)
        self._stream = self._socket.makefile("rb")
        key = base64.b64encode(os.urandom(16)).decode()
        self._socket.sendall((
            f"GET {path} HTTP/1.1\r\n"
            f"Host: {host}:{port}\r\n"
            "Upgrade: websocket\r\n"
            "Connection: Upgrade\r\n"
            f"Sec-WebSocket-Key: {key}\r\n"
            "Sec-WebSocket-Version: 13\r\n\r\n"
        ).encode())

        status = self._stream.readline()
        if b" 101 " not in status:
            raise ConnectionError(f"WebSocket refused: {status}")
        while self._stream.readline().strip():
            pass

    def _read(self, size):
        data = self._stream.read(size)
        if len(data) != size:
            raise ConnectionError("Chromium closed the connection")
        return data

    def call(self, method, params={}, **extra):
        self._id += 1
        data = json.dumps(
            {"id": self._id, "method": method, "params": params, **extra}
        ).encode()
        # a zeroed mask is valid and leaves the data as it is
        if len(data) < 126:
            header = struct.pack("!2BI", 0x81, 0x80 | len(data), 0)
        else:
            header = struct.pack("!2BHI", 0x81, 0x80 | 126, len(data), 0)
        self._socket.sendall(header + data)

        # Chromium sends each message in a single frame
        while True:
            size = self._read(2)[1]
            if size == 126:
                size = int.from_bytes(self._read(2), "big")
            elif size == 127:
                size = int.from_bytes(self._read(8), "big")
            response = json.loads(self._read(size))

            if response.get("id") == self._id:
                if "error" in response:
                    raise RuntimeError(f"{method}: {response['error']}")
                return response["result"]


if len(sys.argv) != 5:
    Error_Out(
        f"Error: Expected 4 arguments, but got {len(sys.argv) -1}.\n" +
        "Report on https://github.com/torizon/vscode-torizon-templates/issues",
        Error.EINVAL
    )


torizon_ip = get_arg_not_empty(1)
debug_port = int(get_arg_not_empty(2))
page_url = get_arg_not_empty(3)
wait_sync = float(get_arg_not_empty(4))

deadline = time.monotonic() + CONNECT_TIMEOUT
while True:
    try:
        devtools = DevTools(torizon_ip, debug_port)
        break
    except OSError as e:
        if time.monotonic() > deadline:
            Error_Out(f"Could not connect to Chromium: {e}", Error.EFAIL)
        time.sleep(1)

# The cdp-ready task problem matcher waits for this text to attach the debugger
print("CDP ready", flush=True)

deadline = time.monotonic() + ATTACH_TIMEOUT
while True:
    targets = devtools.call("Target.getTargets")["targetInfos"]
    page = next(t for t in targets if t["type"] == "page")
    if page["attached"] or time.monotonic() > deadline:
        break
    time.sleep(0.2)

if page["attached"]:
    # Being attached does not mean that the breakpoints were already sent
    print("Debugger attached", flush=True)
    time.sleep(wait_sync)
else:
    print("Debugger did not attach, breakpoints may be missed", flush=True)

session = devtools.call(
    "Target.attachToTarget", {"targetId": page["targetId"], "flatten": True}
)["sessionId"]
result = devtools.call("Page.navigate", {"url": page_url}, sessionId=session)

if result.get("errorText"):
    Error_Out(f"Could not open {page_url}: {result['errorText']}", Error.EFAIL)

print(f"Opened {page_url}", flush=True)
