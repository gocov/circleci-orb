#!/usr/bin/env python3
"""A stand-in for gocov's upload endpoint, for test/e2e.sh.

Answers POST /api/v1/upload the way the real server does on success
(201 + the JSON the CLI prints from) and writes what it received —
the Authorization header and every multipart field — to <out>/request.json,
so the test can assert on what the pinned CLI actually sent. Each request
also adds a line to <out>/requests.jsonl, so a test can count them. A
field sent more than once (`profiles`, one per file of a several-files
upload) is kept as a list, and the answer then carries `"files": <n>`, as
the real server's does. The answer is
always that of a commit failing its coverage gate: an upload passes over
that unless it was told to fail on the gate, and the test runs both.

    fake_server.py <port> <out-dir>
"""
import email.parser
import email.policy
import json
import os
import sys
from http.server import BaseHTTPRequestHandler, HTTPServer

port, out = int(sys.argv[1]), sys.argv[2]


class Handler(BaseHTTPRequestHandler):
    def do_POST(self):
        if self.path != "/api/v1/upload":
            self.send_error(404)
            return
        body = self.rfile.read(int(self.headers["Content-Length"]))
        msg = email.parser.BytesParser(policy=email.policy.HTTP).parsebytes(
            b"Content-Type: " + self.headers["Content-Type"].encode() + b"\r\n\r\n" + body)
        fields = {}
        for part in msg.iter_parts():
            name = part.get_param("name", header="content-disposition")
            value = part.get_payload(decode=True).decode()
            if name == "profiles":
                fields.setdefault(name, []).append(value)
            else:
                fields[name] = value
        req = {"authorization": self.headers.get("Authorization", ""), "fields": fields}
        with open(os.path.join(out, "request.json"), "w") as f:
            json.dump(req, f, indent=2)
        with open(os.path.join(out, "requests.jsonl"), "a") as f:
            f.write(json.dumps(req) + "\n")
        # `gate` is where the pinned CLI may still read the verdict from,
        # `gate_failed` where a newer one does; the real server sends both.
        answer = {"id": 1, "total_pct": 75.0, "covered_stmts": 3,
                  "total_stmts": 4, "build_status": "posted",
                  "gate": "failed: total coverage 75% is below the minimum 90%",
                  "gate_failed": True}
        n = len(fields.get("profiles", []))
        if n > 1:
            answer["files"] = n
        resp = json.dumps(answer).encode()
        self.send_response(201)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(resp)))
        self.end_headers()
        self.wfile.write(resp)

    def log_message(self, *args):
        pass


HTTPServer(("127.0.0.1", port), Handler).serve_forever()
