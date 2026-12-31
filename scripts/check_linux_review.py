#!/usr/bin/env python3
"""Exercise the resident Linux shell queue with a single local model review over SSH."""

import argparse
import os
import re
import subprocess
import threading
from http.server import HTTPServer

from check_live_model import LiveBridge


class Review(LiveBridge):
    def do_POST(self):
        size = int(self.headers.get("Content-Length", 0))
        if self.path != "/review" or self.server.calls or not 1 <= size <= 1024:
            return self.send_error(400)
        patch = self.rfile.read(size).decode()
        # Refuse any additional content, including other files from the temporary repo.
        if not re.fullmatch(
            r"diff --git a/Bounds\.swift b/Bounds\.swift\nnew file mode 100644\n"
            r"index 0+\.\.[0-9a-f]+\n--- /dev/null\n\+\+\+ b/Bounds\.swift\n@@ -0,0 \+1,3 @@\n"
            r"\+func inBounds\(_ index: Int, _ count: Int\) -> Bool \{\n"
            r"\+    index >= 0 && index <= count\n\+}\n",
            patch,
        ):
            return self.send_error(400, "Unexpected test diff")
        response, _ = self.infer(
            "linux-review",
            [
                {
                    "role": "system",
                    "content": "Review this Swift array bounds check. Explain the bug in one sentence and show the corrected expression with spaces around operators.",
                },
                {"role": "user", "content": patch},
            ],
        )
        body = response.encode()
        self.send_response(200)
        self.send_header("Content-Type", "text/plain")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)
        print(response, flush=True)


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("--model", required=True)
    parser.add_argument(
        "--host", required=True, help="known Linux SSH alias with private Unix socket forwarding"
    )
    opts = parser.parse_args()
    with HTTPServer(("127.0.0.1", 0), Review) as server:
        server.model = opts.model
        server.calls = []
        threading.Thread(target=server.serve_forever, daemon=True).start()
        try:
            subprocess.run(
                ["swift", "test", "--filter", "LinuxWorkspaceTests.testLiveLinuxWorkspace"],
                env=dict(
                    os.environ, ORKYN_LINUX_HOST=opts.host, ORKYN_LINUX_REVIEW_PORT=str(server.server_port)
                ),
                check=True,
            )
            assert len(server.calls) == 1
        finally:
            server.shutdown()
