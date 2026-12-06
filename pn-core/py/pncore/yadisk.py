"""Yandex Disk REST transport for disk.DiskSyncClient.

Endpoints (docs: yandex.ru/dev/yandex-360/disk/rest):
  GET  /v1/disk/resources/download?path=..  -> {"href": ...} -> GET href = bytes
  GET  /v1/disk/resources?path=..           -> meta (modified/size/custom_properties)
  GET  /v1/disk/resources/upload?path=..&overwrite=true -> {"href"} -> PUT bytes
Auth: `Authorization: OAuth <token>`. No CAS in the API — the sha256
post-condition check in DiskSyncClient is the safety net; `sha()` uses the
`custom_properties` marker written alongside (meta-add) and falls back to a
full download hash.
"""
from __future__ import annotations

import hashlib
from typing import Any

import httpx

API = "https://cloud-api.yandex.net/v1/disk"
# app:/ (с слэшем!) — папка приложения, авто-создаётся в «Приложения/<app>»
# (docs concepts/app-folders); без слэша API отдаёт DiskPathFormatError.
DEFAULT_PATH = "app:/PersonalNotes.pnote"
SHA_PROP = "pnsha"


class YandexDiskTransport:
    """transport iface for disk.DiskSyncClient: get/put/sha."""

    def __init__(self, token: str, path: str = DEFAULT_PATH,
                 client: httpx.Client | None = None, timeout: float = 60.0):
        self.token = token
        self.path = path
        self._http = client or httpx.Client(timeout=timeout)
        self._sha_cache: str | None = None   # last known remote sha

    def _h(self) -> dict[str, str]:
        return {"Authorization": f"OAuth {self.token}"}

    def _meta(self) -> dict[str, Any] | None:
        r = self._http.get(f"{API}/resources", params={"path": self.path},
                           headers=self._h())
        if r.status_code == 404:
            return None
        r.raise_for_status()
        return r.json()

    def get(self) -> bytes | None:
        m = self._meta()
        if m is None:
            self._sha_cache = None
            return None
        r = self._http.get(f"{API}/resources/download",
                           params={"path": self.path}, headers=self._h())
        r.raise_for_status()
        href = r.json()["href"]
        # download href carries auth in the URL; no OAuth header here.
        # href 302-редиректит на mds.storage.yandex.net — follow (live-test).
        d = self._http.get(href, follow_redirects=True)
        d.raise_for_status()
        self._sha_cache = hashlib.sha256(d.content).hexdigest()
        return d.content

    def put(self, data: bytes) -> None:
        sha = hashlib.sha256(data).hexdigest()
        r = self._http.get(f"{API}/resources/upload",
                           params={"path": self.path, "overwrite": "true"},
                           headers=self._h())
        r.raise_for_status()
        href = r.json()["href"]
        u = self._http.put(href, content=data, follow_redirects=True)
        u.raise_for_status()
        self._sha_cache = sha
        # marker for cheap sha() (custom prop; docs meta-add: PATCH /resources/
        # + JSON body; limit 1024 chars total). sha256 stays authoritative
        # via download if the property is unavailable.
        try:
            self._http.patch(f"{API}/resources/",
                             params={"path": self.path}, headers=self._h(),
                             json={"custom_properties": {SHA_PROP: sha}})
        except Exception:  # noqa: BLE001
            pass

    def sha(self) -> str | None:
        m = self._meta()
        if m is None:
            self._sha_cache = None
            return None
        prop = ((m.get("custom_properties") or {}).get(SHA_PROP)
                or (m.get("custom_properties") or {}).get(f"disk#pnsha"))
        if prop:
            return str(prop)
        self.get()                    # fallback: full download hash
        return self._sha_cache
