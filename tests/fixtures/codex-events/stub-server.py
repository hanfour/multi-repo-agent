import json
import sys
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

LOG = sys.argv[2]

ERR = {
    "s503": (503, {"error": {"message": "Service Unavailable", "type": "server_error", "code": None}}),
    "s500": (500, {"error": {"message": "The server had an error while processing your request.", "type": "server_error"}}),
    "s529": (529, {"type": "error", "error": {"type": "overloaded_error", "message": "Overloaded"}}),
    "s429": (429, {"error": {"message": "Rate limit reached. Please try again in 1s.", "type": "requests", "code": "rate_limit_exceeded"}}),
    "quota429": (429, {"error": {"message": "You exceeded your current quota, please check your plan and billing details.", "type": "insufficient_quota", "code": "insufficient_quota"}}),
    "s401": (401, {"error": {"message": "Incorrect API key provided: sk-fake***. You can find your API key at https://platform.openai.com/account/api-keys.", "type": "invalid_request_error", "code": "invalid_api_key"}}),
    "ctx400": (400, {"error": {"message": "Your input exceeds the context window of this model. Please adjust your input and try again.", "type": "invalid_request_error", "param": "input", "code": "context_length_exceeded"}}),
}


def sse(events):
    return "".join(f"event: {e['type']}\ndata: {json.dumps(e)}\n\n" for e in events).encode()


SSE_FAILED = {
    "ctxsse": {"code": "context_length_exceeded", "message": "Your input exceeds the context window of this model. Please adjust your input and try again."},
    "quotasse": {"code": "insufficient_quota", "message": "You exceeded your current quota, please check your plan and billing details."},
    "s5xxsse": {"code": "server_error", "message": "An error occurred while processing your request."},
}


class H(BaseHTTPRequestHandler):
    def log_message(self, *a):
        pass

    def do_POST(self):
        n = int(self.headers.get("content-length", 0) or 0)
        self.rfile.read(n)
        mode = self.path.strip("/").split("/")[0]
        with open(LOG, "a") as f:
            f.write(f"{time.time():.3f} POST {self.path} mode={mode}\n")
        if mode in ERR:
            code, body = ERR[mode]
            raw = json.dumps(body).encode()
            self.send_response(code)
            self.send_header("content-type", "application/json")
            self.send_header("content-length", str(len(raw)))
            self.end_headers()
            self.wfile.write(raw)
            return
        if mode in SSE_FAILED:
            rid = "resp_stub"
            raw = sse([
                {"type": "response.created", "response": {"id": rid}},
                {"type": "response.failed", "response": {"id": rid, "status": "failed", "error": SSE_FAILED[mode]}},
            ])
            self.send_response(200)
            self.send_header("content-type", "text/event-stream")
            self.send_header("content-length", str(len(raw)))
            self.end_headers()
            self.wfile.write(raw)
            return
        self.send_response(404)
        self.end_headers()

    do_GET = do_POST


ThreadingHTTPServer(("127.0.0.1", int(sys.argv[1])), H).serve_forever()
