"""Synthetic, loopback-only speech and chat endpoints for LoopbackTests."""
import base64
import io
import json
import signal
import wave
from email.parser import BytesParser
from email.policy import default
from http.server import BaseHTTPRequestHandler, HTTPServer


def verify_audio(data):
    with wave.open(io.BytesIO(data), "rb") as audio:
        assert audio.getnchannels() == 1 and audio.getframerate() == 16000
        assert audio.getsampwidth() == 2 and audio.getnframes() == 32000
        assert any(audio.readframes(32000))


speech = {"segments": [
    {"speaker": "one", "start": 0.0, "end": 0.8, "text": "When can you send it?"},
    {"speaker": "two", "start": 1.0, "end": 2.0, "text": "I can do Friday."},
]}
recap = {"overview": "Due Friday.", "items": [
    {"kind": "action", "body": "Send the draft", "line": 2, "owner": "p2", "due": "Friday"},
]}


class Handler(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def reply(self, body, status=200):
        content = json.dumps(body).encode()
        self.send_response(status)
        self.send_header("X-Request-Id", "req_json_" + str(status))
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(content)))
        self.end_headers()
        self.wfile.write(content)

    def do_GET(self):
        if self.path == "/v1/models":
            self.reply({"data": [{"id": "review"}, {"id": "speech"}]})
        elif self.path == "/api/tags":
            self.reply({"models": [{"model": "voice:latest", "size": 1, "digest": "fixture"}]})
        else:
            self.send_error(404)

    def do_POST(self):
        assert self.headers.get("Authorization") is None
        length = int(self.headers["Content-Length"])
        assert 0 < length < 256000
        data = self.rfile.read(length)
        assert b"Do not disclose" not in data and b"Private event" not in data
        if self.path == "/v1/audio/transcriptions":
            header = "Content-Type: " + self.headers["Content-Type"] + "\r\n\r\n"
            message = BytesParser(policy=default).parsebytes(header.encode() + data)
            fields = {p.get_param("name", header="Content-Disposition"): p for p in message.iter_parts()}
            assert fields["model"].get_content() == "speech"
            assert fields["response_format"].get_content() == "diarized_json"
            assert fields["file"].get_filename() == "clip.wav"
            verify_audio(fields["file"].get_payload(decode=True))
            self.reply(speech)
            return
        body = json.loads(data)
        if self.path == "/v1/responses":
            assert self.headers["Accept"] == "text/event-stream"
            assert body["stream"] is True and body["store"] is False
            parts = body["input"][0]["content"]
            prompt = parts[0]["text"]
            if prompt == "Server failure":
                return self.reply({"error": {"code": "backend_error", "message": "Service temporarily unavailable."}}, 503)
            if prompt == "Flat error":
                return self.reply({"type": "error", "code": "server_error", "message": "Error in JSON."})
            if prompt == "Denied":
                return self.reply({"error": {"code": "invalid_api_key", "message": "Incorrect API key provided: sk-example123"}}, 401)
            if prompt == "JSON error":
                return self.reply({"error": {"code": "insufficient_quota", "message": "private"}})
            if prompt == "JSON partial":
                return self.reply({"status": "incomplete", "output_text": "unfinished",
                                   "incomplete_details": {"reason": "max_output_tokens"}})
            if prompt == "JSON missing completion":
                return self.reply({"output_text": "unverified"})
            if prompt == "JSON complete":
                return self.reply({"status": "completed", "output_text": "verified"})
            if prompt == "Transcript":
                assert parts[1]["type"] == "input_audio"
                prefix, audio = parts[1]["audio_url"].split(",", 1)
                assert prefix == "data:audio/wav;base64"
                verify_audio(base64.b64decode(audio))
            self.send_response(200)
            self.send_header("Content-Type", "text/event-stream; charset=utf-8")
            self.send_header("x-ReQuEsT-iD", "req_stream_" + prompt.replace(" ", "_"))
            self.end_headers()
            if prompt == "Stream failure":
                error = {"code": "stream_error", "message": "Failed to start stream.", "request_id": "req_body"}
                event = {"type": "response.failed", "response": {"error": error, "id": "resp_example"}}
                self.wfile.write(("data: " + json.dumps(event) + "\r\n\r\n").encode())
                return
            if prompt == "Named failure":
                self.wfile.write(b'event: error\ndata: {"message":"Named error.","code":"request_timeout"}\n\n')
                return
            events = [{"type": "response.output_text.delta", "delta": text} for text in ["第", "一句"]]
            if prompt != "Interrupt":
                events.append({"type": "response.completed",
                               "response": {"status": "completed", "output_text": "completed"}})
            for event in events:
                self.wfile.write(("data: " + json.dumps(event, ensure_ascii=False) + "\r\n\r\n").encode())
                self.wfile.flush()
            return
        if self.path == "/api/show":
            assert body["model"] == "voice:latest:local"
            self.reply({"capabilities": ["completion", "audio"]})
            return
        user = body["messages"][-1]
        if "images" in user:
            assert self.path == "/api/chat"
            verify_audio(base64.b64decode(user["images"][0], validate=True))
            text = json.dumps(speech)
        else:
            assert "2 [short] 00:01 OK." in user["content"] or "2 p2 00:01 I can do Friday." in user["content"]
            text = json.dumps(recap)
        message = {"role": "assistant", "content": text}
        if self.path == "/api/chat":
            assert body["model"] == "voice:latest:local" and not body["stream"]
            self.reply({"message": message, "done": True, "done_reason": "stop"})
        elif self.path == "/v1/chat/completions":
            assert body["model"] == "review"
            self.reply({"choices": [{"message": message, "finish_reason": "stop"}]})
        else:
            self.send_error(404)


if __name__ == "__main__":
    signal.alarm(45)
    with HTTPServer(("127.0.0.1", 0), Handler) as server:
        print(server.server_port, flush=True)
        server.serve_forever()
