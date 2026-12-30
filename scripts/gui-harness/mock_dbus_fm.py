#!/usr/bin/env python3
"""Server D-Bus isolato per scripts/gui-check.sh.

Si registra come org.freedesktop.FileManager1 su un dbus-daemon --session privato
e annota ogni chiamata ShowItems(as, s) nel file di log passato come primo argomento.
Con un terzo argomento N si registra invece come org.freedesktop.portal.Desktop e
risponde N a Settings.Read (color-scheme: 1 = scuro, 2 = chiaro).
Nessuna dipendenza Python esterna.
"""
import os
import socket
import struct
import sys


def pad4(n: int) -> int:
    return (n + 3) & ~3


def pad8(n: int) -> int:
    return (n + 7) & ~7


def align(buf: bytearray, a: int) -> None:
    while len(buf) % a != 0:
        buf.append(0)


def enc_str(buf: bytearray, s: str) -> None:
    align(buf, 4)
    b = s.encode("utf-8")
    buf += struct.pack("<I", len(b)) + b + b"\x00"


def enc_sig(buf: bytearray, s: str) -> None:
    b = s.encode("ascii")
    buf += struct.pack("<B", len(b)) + b + b"\x00"


def enc_u32(buf: bytearray, v: int) -> None:
    align(buf, 4)
    buf += struct.pack("<I", v)


def build_msg(msg_type: int, serial: int, fields: list, body: bytes) -> bytes:
    arr = bytearray()
    for code, sig, val in fields:
        align(arr, 8)
        arr.append(code)
        enc_sig(arr, sig)
        if sig in ("s", "o"):
            enc_str(arr, val)
        elif sig == "g":
            enc_sig(arr, val)
        elif sig == "u":
            enc_u32(arr, val)
    hdr = bytearray(struct.pack("<BBBBIII", ord("l"), msg_type, 0, 1, len(body), serial, len(arr)))
    hdr += arr
    align(hdr, 8)
    hdr += body
    return bytes(hdr)


def recv_exact(sock: socket.socket, n: int) -> bytes:
    out = bytearray()
    while len(out) < n:
        chunk = sock.recv(n - len(out))
        if not chunk:
            raise EOFError("D-Bus closed")
        out += chunk
    return bytes(out)


def read_msg(sock: socket.socket):
    fixed = recv_exact(sock, 16)
    endian, mtype, _flags, _ver, body_len, serial, fields_len = struct.unpack("<BBBBIII", fixed)
    e = "<" if endian == ord("l") else ">"
    fields_padded = pad8(16 + fields_len) - 16
    fields_bytes = recv_exact(sock, fields_padded)[:fields_len]
    body = recv_exact(sock, body_len)
    pos = 0
    fmap = {}
    while pos < len(fields_bytes):
        pos = pad8(pos)
        if pos >= len(fields_bytes):
            break
        code = fields_bytes[pos]
        pos += 1
        slen = fields_bytes[pos]
        sig = fields_bytes[pos + 1 : pos + 1 + slen].decode("ascii")
        pos += 1 + slen + 1
        if sig in ("s", "o"):
            pos = pad4(pos)
            vlen = struct.unpack(e + "I", fields_bytes[pos : pos + 4])[0]
            pos += 4
            val = fields_bytes[pos : pos + vlen].decode("utf-8", errors="replace")
            pos += vlen + 1
        elif sig == "g":
            vlen = fields_bytes[pos]
            val = fields_bytes[pos + 1 : pos + 1 + vlen].decode("ascii")
            pos += 1 + vlen + 1
        elif sig == "u":
            pos = pad4(pos)
            val = struct.unpack(e + "I", fields_bytes[pos : pos + 4])[0]
            pos += 4
        else:
            break
        fmap[code] = val
    return mtype, serial, fmap, body, e


def main() -> None:
    log_path, ready_path = sys.argv[1], sys.argv[2]
    scheme = int(sys.argv[3]) if len(sys.argv) > 3 else None
    addr = os.environ["DBUS_SESSION_BUS_ADDRESS"]
    sock_path = addr.split("unix:path=", 1)[1].split(",", 1)[0]

    s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    s.connect(sock_path)
    uid_hex = str(os.getuid()).encode("ascii").hex()
    s.sendall(f"\x00AUTH EXTERNAL {uid_hex}\r\n".encode("ascii"))
    line = b""
    while not line.endswith(b"\r\n"):
        line += s.recv(1)
    assert line.startswith(b"OK "), f"auth failed: {line!r}"
    s.sendall(b"BEGIN\r\n")

    serial = 1
    s.sendall(build_msg(1, serial, [
        (1, "o", "/org/freedesktop/DBus"),
        (2, "s", "org.freedesktop.DBus"),
        (3, "s", "Hello"),
        (6, "s", "org.freedesktop.DBus"),
    ], b""))
    serial += 1

    rn_body = bytearray()
    enc_str(rn_body, "org.freedesktop.FileManager1" if scheme is None else "org.freedesktop.portal.Desktop")
    enc_u32(rn_body, 0)
    s.sendall(build_msg(1, serial, [
        (1, "o", "/org/freedesktop/DBus"),
        (2, "s", "org.freedesktop.DBus"),
        (3, "s", "RequestName"),
        (6, "s", "org.freedesktop.DBus"),
        (8, "g", "su"),
    ], bytes(rn_body)))
    rn_serial = serial
    serial += 1

    while True:
        try:
            mtype, mser, fmap, body, e = read_msg(s)
        except EOFError:
            break
        if mtype == 2 and fmap.get(5) == rn_serial:
            with open(ready_path, "w", encoding="utf-8") as f:
                f.write("ready\n")
        elif mtype == 1 and fmap.get(3) == "Read" and scheme is not None:
            rbody = bytearray()
            enc_sig(rbody, "v")
            enc_sig(rbody, "u")
            enc_u32(rbody, scheme)
            s.sendall(build_msg(2, serial, [
                (5, "u", mser), (6, "s", fmap.get(7, "")), (8, "g", "v"),
            ], bytes(rbody)))
            serial += 1
        elif mtype == 1 and fmap.get(3) == "ShowItems":
            pos = 0
            arr_len = struct.unpack(e + "I", body[pos : pos + 4])[0]
            pos += 4
            end = pos + arr_len
            uris = []
            while pos < end:
                pos = pad4(pos)
                ulen = struct.unpack(e + "I", body[pos : pos + 4])[0]
                pos += 4
                uris.append(body[pos : pos + ulen].decode("utf-8", errors="replace"))
                pos += ulen + 1
            with open(log_path, "a", encoding="utf-8") as f:
                for u in uris:
                    f.write(f"{u}\n")
            sender = fmap.get(7, "")
            rfields = [(5, "u", mser)]
            if sender:
                rfields.append((6, "s", sender))
            s.sendall(build_msg(2, serial, rfields, b""))
            serial += 1


if __name__ == "__main__":
    main()
