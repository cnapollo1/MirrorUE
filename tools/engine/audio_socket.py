#!/usr/bin/env python3
"""AUSA/1 — MirrorUE Audio over Unix Socket broadcast.

Server: engine (this module). Client: the Swift app's AudioSocketReader.

Messages server → client are length-prefixed PCM chunks:

    [4-byte big-endian length][s16le 48 kHz stereo interleaved PCM]

The engine decodes the CoreDevice display service's AAC-ELD audio stream (see
live_mirror.MirrorEngine._audio_udp_recv) and broadcasts every 10 ms frame
(1920 bytes / 480 samples) here. The Swift app forwards the PCM to the web
`/v1/audio` WebSocket and plays it locally (AudioPlayback).
"""

from __future__ import annotations

import asyncio
import contextlib
import logging
import os
import struct

LOG = logging.getLogger("mirrorue.audio")

AUDIO_PATH = os.environ.get("MIRRORUE_AUDIO_SOCK", "/tmp/mirrorue_audio.sock")

# A stalled reader must not grow our write buffer without bound: skip chunks
# for that client until it drains (a live client stays far below this).
MAX_CLIENT_BUFFER = 2 * 1024 * 1024


class AudioSocketServer:
    def __init__(self, path: str = AUDIO_PATH) -> None:
        self._path = path
        self._server: asyncio.AbstractServer | None = None
        self._clients: set[asyncio.StreamWriter] = set()
        self._frames = 0
        self._bytes = 0

    @property
    def path(self) -> str:
        return self._path

    @property
    def client_count(self) -> int:
        return len(self._clients)

    @property
    def metrics(self) -> dict:
        return {"clients": len(self._clients), "frames": self._frames, "bytes": self._bytes}

    async def start(self) -> None:
        with contextlib.suppress(FileNotFoundError):
            os.unlink(self._path)
        self._server = await asyncio.start_unix_server(self._handle_client, self._path)
        LOG.info("audio socket %s", self._path)

    async def _handle_client(self, reader: asyncio.StreamReader, writer: asyncio.StreamWriter) -> None:
        self._clients.add(writer)
        LOG.info("audio client attached (%d)", len(self._clients))
        try:
            while await reader.read(4096):
                pass
        except (ConnectionError, asyncio.CancelledError):
            pass
        except Exception:
            LOG.debug("audio client read failed", exc_info=True)
        finally:
            self._clients.discard(writer)
            with contextlib.suppress(Exception):
                writer.close()
            LOG.info("audio client detached (%d)", len(self._clients))

    def push_pcm(self, pcm: bytes) -> None:
        """Broadcast one PCM chunk. Must be called on the asyncio loop thread."""
        if not pcm:
            return
        self._frames += 1
        self._bytes += len(pcm)
        if not self._clients:
            return
        msg = struct.pack(">I", len(pcm)) + pcm
        for w in list(self._clients):
            try:
                transport = w.transport
                if transport is not None and transport.get_write_buffer_size() > MAX_CLIENT_BUFFER:
                    continue
                w.write(msg)
            except Exception:
                self._clients.discard(w)
                with contextlib.suppress(Exception):
                    w.close()

    async def close(self) -> None:
        for w in list(self._clients):
            with contextlib.suppress(Exception):
                w.close()
        self._clients.clear()
        if self._server is not None:
            self._server.close()
            with contextlib.suppress(Exception):
                await self._server.wait_closed()
            self._server = None
        with contextlib.suppress(FileNotFoundError):
            os.unlink(self._path)
