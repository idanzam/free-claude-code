"""Container entrypoint for the Docker deployment of Free Claude Code.

FCC's Admin UI admits only loopback clients (``api/admin_security.py``). Docker
Desktop delivers published-port traffic from a bridge address, so the Admin UI
would answer 403 to the workstation that owns it. FCC itself therefore listens on
``127.0.0.1:${PORT}`` inside the container, and this process also runs a small
byte-for-byte TCP relay on ``0.0.0.0:${FCC_RELAY_PORT}`` that forwards to it.

Security boundary: Compose publishes the relay only on the host loopback
interface (``127.0.0.1``) and the container sits on a dedicated network with no
other members, so only processes on the workstation can reach it. That is the
same population that can reach a native FCC bound to loopback.

The relay runs in a daemon thread of the FCC process (one container, one PID
tree). If the relay stops unexpectedly the process signals itself so FCC shuts
down gracefully and Docker's restart policy brings both back.
"""

import asyncio
import os
import signal
import sys
import threading

_BUFFER_SIZE = 64 * 1024
_CONNECT_TIMEOUT_SECONDS = 10.0


def _env_int(name: str, default: int) -> int:
    raw = os.environ.get(name, "").strip()
    return int(raw) if raw else default


async def _pipe(reader: asyncio.StreamReader, writer: asyncio.StreamWriter) -> None:
    try:
        while data := await reader.read(_BUFFER_SIZE):
            writer.write(data)
            await writer.drain()
    except ConnectionError, asyncio.IncompleteReadError:
        pass
    finally:
        # Propagate a half-close so request bodies and SSE streams end cleanly.
        try:
            if writer.can_write_eof():
                writer.write_eof()
        except OSError, RuntimeError:
            pass


async def _handle(
    client_reader: asyncio.StreamReader,
    client_writer: asyncio.StreamWriter,
    target_host: str,
    target_port: int,
) -> None:
    try:
        upstream_reader, upstream_writer = await asyncio.wait_for(
            asyncio.open_connection(target_host, target_port),
            timeout=_CONNECT_TIMEOUT_SECONDS,
        )
    except OSError, TimeoutError:
        client_writer.close()
        return
    try:
        await asyncio.gather(
            _pipe(client_reader, upstream_writer),
            _pipe(upstream_reader, client_writer),
        )
    finally:
        for writer in (client_writer, upstream_writer):
            try:
                writer.close()
                await writer.wait_closed()
            except OSError, RuntimeError:
                pass


async def _serve_relay(
    listen_host: str, listen_port: int, target_host: str, target_port: int
) -> None:
    server = await asyncio.start_server(
        lambda r, w: _handle(r, w, target_host, target_port),
        host=listen_host,
        port=listen_port,
        reuse_address=True,
    )
    print(
        f"fcc-relay: forwarding {listen_host}:{listen_port} -> "
        f"{target_host}:{target_port}",
        file=sys.stderr,
        flush=True,
    )
    async with server:
        await server.serve_forever()


def _run_relay(listen_port: int, target_port: int) -> None:
    try:
        asyncio.run(_serve_relay("0.0.0.0", listen_port, "127.0.0.1", target_port))
    except BaseException as exc:  # noqa: BLE001 - any relay exit is fatal
        print(f"fcc-relay: stopped unexpectedly: {exc!r}", file=sys.stderr, flush=True)
    finally:
        # Without the relay the published port is dead; let Docker restart us.
        os.kill(os.getpid(), signal.SIGTERM)


def main() -> None:
    target_port = _env_int("PORT", 8082)
    relay_port = _env_int("FCC_RELAY_PORT", 18082)
    if os.environ.get("HOST", "") != "127.0.0.1":
        sys.exit("fcc-entrypoint: HOST must be 127.0.0.1 inside the container.")
    if relay_port == target_port:
        sys.exit("fcc-entrypoint: FCC_RELAY_PORT must differ from PORT.")

    threading.Thread(
        target=_run_relay,
        args=(relay_port, target_port),
        name="fcc-loopback-relay",
        daemon=True,
    ).start()

    from free_claude_code.cli.entrypoints import serve

    serve(sys.argv[1:])


if __name__ == "__main__":
    main()
