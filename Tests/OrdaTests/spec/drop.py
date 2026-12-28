"""Answers the first GET on each connection. Hangs up without a reply on a POST or a second request.
Prints its port, and logs every request line to stderr."""
import socket
import sys
import threading

server = socket.socket()
server.bind(("127.0.0.1", 0))
server.listen()
print(server.getsockname()[1], flush=True)

def handle(c):
    for reply in (b"HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\n{}", b""):
        data = c.recv(65536)
        if not data:
            break
        line = data.split(b"\r\n")[0].decode()
        print(line, file=sys.stderr, flush=True)
        if line.startswith("POST"):
            break                   # writes are never answered
        c.sendall(reply)
    c.close()

while True:
    threading.Thread(target=handle, args=(server.accept()[0],), daemon=True).start()
