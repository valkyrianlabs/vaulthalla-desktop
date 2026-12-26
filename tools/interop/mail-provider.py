#!/usr/bin/env python3
"""A stand-in email provider for Desktop's live email test (design/interop-testing.md): it sends nothing.

    mail-provider.py <port>      listens on 127.0.0.1 only

Amazon SES (/v2/email/outbound-emails) and Resend (/emails) answers, chosen by the addresses:
  - a recipient at "sandbox." or a sender at "unverified." is refused the way the provider words it;
  - Resend refuses the key "bad"; everything else is taken.
"""
import json
import re
import sys
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer


def address(text):
    found = re.search(r"<([^>]+)>", text)
    return found.group(1) if found else text


class Provider(BaseHTTPRequestHandler):
    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers.get("Content-Length", 0))) or b"{}")
        ses = self.path.startswith("/v2/")
        sender = address(body.get("FromEmailAddress" if ses else "from", ""))
        to = [address(a) for a in (body.get("Destination", {}).get("ToAddresses", []) if ses else body.get("to", []))]
        if ses:
            failed = [a for a in [sender] if "@unverified." in a] + [a for a in to if "@sandbox." in a]
            if failed:
                return self.answer(400, {"message": "Email address is not verified. The following identities failed the "
                                                    "check in region US-EAST-1: " + ", ".join(failed)})
            return self.answer(200, {"MessageId": "stand-in"})
        if self.headers.get("Authorization") == "Bearer bad":
            return self.answer(401, {"statusCode": 401, "name": "validation_error", "message": "API key is invalid"})
        if "@unverified." in sender:
            domain = sender.split("@")[1]
            return self.answer(403, {"statusCode": 403, "name": "validation_error",
                                     "message": f"The {domain} domain is not verified. Please, add and verify your domain."})
        return self.answer(200, {"id": "stand-in"})

    def answer(self, status, body):
        data = json.dumps(body).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def log_message(self, *_):
        pass


if __name__ == "__main__":
    ThreadingHTTPServer(("127.0.0.1", int(sys.argv[1])), Provider).serve_forever()
