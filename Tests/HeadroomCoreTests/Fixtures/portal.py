"""A Wi-Fi login page like the hostel's: everything redirects to the form until someone signs in."""
import http.server, sys, urllib.parse

style, signed_in, attempts = sys.argv[1], False, 0


class Portal(http.server.BaseHTTPRequestHandler):
    def log_message(self, *_):
        pass

    def reply(self, status, body="", **headers):
        self.send_response(status)
        for name, value in headers.items():
            self.send_header(name, value)
        self.end_headers()
        self.wfile.write(body.encode())

    def do_GET(self):
        login = "/cgi-bin/authlogin?URI=http://captive.apple.com/"
        if self.path == "/attempts":
            return self.reply(200, str(attempts))
        if self.path.startswith("/cgi-bin/authlogin"):
            return self.reply(200, FORM.replace('"/cgi-bin', '"http://evil.example/cgi-bin') if style == "elsewhere" else FORM)
        if signed_in:
            return self.reply(200, "<HTML><BODY>Success</BODY></HTML>")
        if style == "script":
            return self.reply(200, f"<html><script>window.location.href = '{login}';</script></html>")
        if style == "meta":
            return self.reply(200, f'<meta http-equiv="refresh" content="0; url={login}">')
        self.reply(302, Location=login)

    def do_POST(self):
        global signed_in, attempts
        attempts += 1
        fields = dict(urllib.parse.parse_qsl(self.rfile.read(int(self.headers["Content-Length"])).decode(), keep_blank_values=True))
        signed_in = fields == {"userId": "26MCA0000", "password": "p&ss w=rd+é", "serviceName": "ProntoAuthentication", "Submit22": "Login"}
        self.reply(200, "ok" if signed_in else "Sorry, please check your username and password and try again.")


FORM = """<html><body><form name="search" action="/find"><input type="text" name="q"></form>
<form name="loginForm" method="post" action="/cgi-bin/authlogin?URI=http://captive.apple.com/&amp;x=1">
<input type="hidden" name="serviceName" value="ProntoAuthentication">
<input type="text" name="userId" id=user><input name='password' type='password'>
<input type="submit" name="Submit22" value="Login"></form></body></html>"""

server = http.server.HTTPServer(("127.0.0.1", 0), Portal)
print(server.server_port, flush=True)
server.serve_forever()
