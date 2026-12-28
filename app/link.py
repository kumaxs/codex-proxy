"""Point-to-point macOS link. Addresses belong to the private deployment."""
import json
import ipaddress
import asyncio
import collections
import logging
import logging.handlers
from pathlib import Path
import resource
import socket
import sys

LOOP = "127.0.0.1"


def routes(config):
    client, server = (ipaddress.IPv4Address(config[k]) for k in ("client", "server"))
    subnet = ipaddress.IPv4Network("100.64.0.0/10")
    port, upstream = config["linkPort"], config["upnetPort"]
    if (client == server or client not in subnet or server not in subnet or
            any(type(p) is not int or not 1024 <= p <= 65535 for p in (port, upstream))):
        raise ValueError("invalid private link endpoints")
    a, b = str(client), str(server)
    return {
        "gateway": ((b, port), a, (LOOP, upstream), LOOP),
        "client": ((LOOP, port), LOOP, (b, port), a),
    }


stats = collections.Counter()
connections = set()


def tune(writer):
    sock = writer.get_extra_info("socket")
    sock.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
    sock.setsockopt(socket.SOL_SOCKET, socket.SO_KEEPALIVE, 1)
    # Darwin TCP_KEEPALIVE is missing from Apple's Python 3.9.
    sock.setsockopt(socket.IPPROTO_TCP, 0x10, 15)
    sock.setsockopt(socket.IPPROTO_TCP, socket.TCP_KEEPINTVL, 5)
    sock.setsockopt(socket.IPPROTO_TCP, socket.TCP_KEEPCNT, 3)


async def copy_stream(reader, writer, direction):
    while True:
        data = await reader.read(65536)
        if not data:
            writer.write_eof()
            return
        writer.write(data)
        await writer.drain()
        stats[direction] += len(data)


async def connect(dst, source):
    # Only retry while no user data has been forwarded. Never replay HTTP.
    for attempt in range(2):
        try:
            return await asyncio.wait_for(
                asyncio.open_connection(*dst, local_addr=(source, 0),
                                        family=socket.AF_INET), timeout=2.5)
        except (asyncio.TimeoutError, OSError):
            if attempt:
                raise
            stats["dial_retries"] += 1
            await asyncio.sleep(0.15)


async def handle(reader, client, route):
    _, allowed, dst, source = route
    if client.get_extra_info("peername")[0] != allowed or stats["open"] >= 1500:
        stats["rejected"] += 1
        client.close()
        return
    stats["open"] += 1
    stats["accepted"] += 1
    upstream = None
    tasks = []
    try:
        tune(client)
        other, upstream = await connect(dst, source)
        tune(upstream)
        stats["connected"] += 1
        tasks = [asyncio.create_task(copy_stream(reader, upstream, "tx")),
                 asyncio.create_task(copy_stream(other, client, "rx"))]
        done, pending = await asyncio.wait(tasks, return_when=asyncio.FIRST_COMPLETED)
        for task in done:
            task.result()
        if pending:
            # This is an HTTP proxy. Allow the final reply after a client FIN,
            # then reclaim half-closed sockets. No timer on active tunnels.
            grace = 5 if tasks[1] in done else 300
            try:
                await asyncio.wait_for(next(iter(pending)), timeout=grace)
            except asyncio.TimeoutError:
                stats["half_closed_expired"] += 1
    except (OSError, asyncio.TimeoutError) as exc:
        stage = "transfer" if upstream else "dial"
        stats[stage + "_" + type(exc).__name__] += 1
    finally:
        for task in tasks:
            task.cancel()
        for writer in (client, upstream):
            if writer:
                writer.close()
        if tasks:
            await asyncio.gather(*tasks, return_exceptions=True)
        stats["open"] -= 1


def accept(reader, writer, route):
    # Python 3.9's StreamReaderProtocol discards the handler task reference.
    # Keep it alive until both directions have been shut down.
    task = asyncio.create_task(handle(reader, writer, route))
    connections.add(task)
    task.add_done_callback(connections.discard)


async def serve(role):
    route = ROUTES[role]
    server = await asyncio.start_server(
        lambda r, w: accept(r, w, route), *route[0],
        family=socket.AF_INET, backlog=256, reuse_address=True)
    logging.info("%s listening on %s, file limits %s", role, route[0],
                 resource.getrlimit(resource.RLIMIT_NOFILE))
    async with server:
        while True:
            await asyncio.sleep(60)
            logging.info("cumulative %s", dict(stats))


if __name__ == "__main__":
    config = json.loads((Path.home() / "Library/Application Support/Codex Proxy/config/route.json").read_text())
    ROUTES = routes(config)
    if sys.platform != "darwin" or len(sys.argv) != 2 or config["role"] not in ROUTES:
        sys.exit("macOS only. Specify the configured role.")
    role = config["role"]
    argument = sys.argv[1]
    if argument != config.get("jobRole", role) or not argument.isalnum():
        sys.exit("mismatched link role")
    handler = logging.handlers.RotatingFileHandler(
        Path(__file__).with_name(argument + ".log"), maxBytes=1048576, backupCount=2)
    logging.basicConfig(level=logging.INFO, handlers=[handler],
                        format="%(asctime)s %(levelname)s %(message)s")
    try:
        asyncio.run(serve(role))
    except Exception:
        logging.exception("relay stopped")
        sys.exit(1)
