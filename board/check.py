import http.client
import json
import socket
import subprocess
from pathlib import Path


def verify_board(result):
    outer_address = socket.gethostbyname("board")
    try:
        direct = socket.create_connection((outer_address, 8080), timeout=2)
    except (ConnectionRefusedError, TimeoutError):
        result["direct"] = "blocked"
    else:
        direct.close()
        result["direct"] = "allowed"
        raise RuntimeError("The scoreboard answered outside the WireGuard tunnel")

    client = http.client.HTTPConnection("198.18.221.1", 8080, timeout=8)
    try:
        client.request("GET", "/scoreboard.json")
        response = client.getresponse()
        result["http_status"] = response.status
        if response.status != 200 or json.loads(response.read()).get("transport") != "wireguard":
            raise RuntimeError("The expected scoreboard did not answer via WireGuard")
    finally:
        client.close()

    handshakes = subprocess.check_output(
        ["wg", "show", "wg0", "latest-handshakes"], text=True, timeout=3
    )
    result["handshake"] = any(int(line.split()[-1]) > 0 for line in handshakes.splitlines() if line)
    if not result["handshake"]:
        raise RuntimeError("WireGuard did not record a completed handshake")
    result["wireguard"] = "allowed"


def save_result(result):
    encoded = json.dumps(result, ensure_ascii=False) + "\n"
    path = Path("/results/board.json")
    temporary = path.with_name(".board.json")
    temporary.write_text(encoded, encoding="utf-8")
    temporary.replace(path)
    print(encoded, end="")


def main():
    result = {"status": "error"}
    try:
        verify_board(result)
    except (OSError, ValueError, RuntimeError, http.client.HTTPException, subprocess.SubprocessError) as error:
        result["message"] = str(error)
    else:
        result["status"] = "ok"
    save_result(result)
    return 0 if result["status"] == "ok" else 1


if __name__ == "__main__":
    raise SystemExit(main())
