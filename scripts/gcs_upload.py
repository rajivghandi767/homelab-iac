#!/usr/bin/env python3
"""Write-only resumable uploader for Google Cloud Storage.

Uses only the GCS JSON Resumable Upload API with ``ifGenerationMatch=0`` so a
service account holding strictly ``roles/storage.objectCreator`` (with no
``storage.objects.get``, ``list``, or ``delete`` permissions) can upload
immutable backup archives without requiring ``gcloud storage cp``.
"""

from __future__ import annotations

import argparse
import base64
from http import HTTPStatus
import http.client
import json
import os
from pathlib import Path
import ssl
import subprocess
import sys
import tempfile
import time
from typing import Final
import urllib.error
import urllib.parse
import urllib.request

OAUTH_TOKEN_URL: Final[str] = "https://oauth2.googleapis.com/token"
GCS_UPLOAD_API_BASE: Final[str] = "https://storage.googleapis.com/upload/storage/v1/b"
GCS_UPLOAD_SCOPE: Final[str] = "https://www.googleapis.com/auth/devstorage.read_write"
JWT_GRANT_TYPE: Final[str] = "urn:ietf:params:oauth:grant-type:jwt-bearer"
JWT_LIFETIME_SECONDS: Final[int] = 3600

# GCS requires resumable chunk sizes to be multiples of 256 KiB.
CHUNK_SIZE_BYTES: Final[int] = 16 * 1024 * 1024
HTTP_TIMEOUT_SECONDS: Final[int] = 120
MAX_RETRIES: Final[int] = 4
BASE_RETRY_DELAY_SECONDS: Final[float] = 2.0
TRANSIENT_HTTP_STATUSES: Final[frozenset[int]] = frozenset(
    {
        HTTPStatus.REQUEST_TIMEOUT,
        HTTPStatus.TOO_MANY_REQUESTS,
        HTTPStatus.INTERNAL_SERVER_ERROR,
        HTTPStatus.BAD_GATEWAY,
        HTTPStatus.SERVICE_UNAVAILABLE,
        HTTPStatus.GATEWAY_TIMEOUT,
    }
)


def _b64url_encode(raw: bytes) -> str:
    return base64.urlsafe_b64encode(raw).rstrip(b"=").decode("ascii")


def _sign_rs256(signing_input: bytes, private_key_pem: str, staging_dir: Path) -> bytes:
    """Sign JWT input with RS256 using system OpenSSL and a 0600 ephemeral key."""
    fd, tmp_path = tempfile.mkstemp(prefix=".sa_jwt_", suffix=".pem", dir=str(staging_dir))
    key_path = Path(tmp_path)
    try:
        os.chmod(key_path, 0o600)
        with os.fdopen(fd, "w", encoding="utf-8") as handle:
            handle.write(private_key_pem)
        proc = subprocess.run(
            ["openssl", "dgst", "-sha256", "-sign", str(key_path)],
            input=signing_input,
            capture_output=True,
            check=True,
        )
        return proc.stdout
    finally:
        try:
            size = key_path.stat().st_size
            with key_path.open("r+b") as handle:
                handle.write(b"\x00" * size)
                handle.flush()
                os.fsync(handle.fileno())
        except OSError:
            pass
        try:
            key_path.unlink(missing_ok=True)
        except OSError:
            pass


def _mint_access_token(sa_info: dict[str, str], staging_dir: Path) -> str:
    """Exchange a self-signed Service Account JWT for a short-lived OAuth2 token."""
    now = int(time.time())
    header = {"alg": "RS256", "typ": "JWT"}
    if key_id := sa_info.get("private_key_id"):
        header["kid"] = key_id

    claims = {
        "iss": sa_info["client_email"],
        "scope": GCS_UPLOAD_SCOPE,
        "aud": sa_info.get("token_uri", OAUTH_TOKEN_URL),
        "iat": now,
        "exp": now + JWT_LIFETIME_SECONDS,
    }

    encoded_header = _b64url_encode(json.dumps(header, separators=(",", ":")).encode("utf-8"))
    encoded_claims = _b64url_encode(json.dumps(claims, separators=(",", ":")).encode("utf-8"))
    signing_input = f"{encoded_header}.{encoded_claims}".encode("ascii")
    signature = _sign_rs256(signing_input, sa_info["private_key"], staging_dir)
    assertion = f"{encoded_header}.{encoded_claims}.{_b64url_encode(signature)}"

    form_body = urllib.parse.urlencode(
        {"grant_type": JWT_GRANT_TYPE, "assertion": assertion}
    ).encode("ascii")
    token_uri = sa_info.get("token_uri", OAUTH_TOKEN_URL)
    req = urllib.request.Request(
        token_uri,
        data=form_body,
        headers={"Content-Type": "application/x-www-form-urlencoded"},
        method="POST",
    )
    with urllib.request.urlopen(req, timeout=HTTP_TIMEOUT_SECONDS) as resp:
        payload = json.loads(resp.read().decode("utf-8"))
    token = payload.get("access_token")
    if not isinstance(token, str) or not token:
        raise RuntimeError("OAuth2 token endpoint returned no access_token.")
    return token


def _start_resumable_session(
    access_token: str,
    bucket: str,
    object_name: str,
    file_size: int,
) -> str:
    """Initiate a write-once (ifGenerationMatch=0) GCS resumable upload session."""
    query = urllib.parse.urlencode(
        {
            "uploadType": "resumable",
            "name": object_name,
            "ifGenerationMatch": "0",
        }
    )
    url = f"{GCS_UPLOAD_API_BASE}/{urllib.parse.quote(bucket, safe='')}/o?{query}"
    metadata = json.dumps({"name": object_name}).encode("utf-8")
    req = urllib.request.Request(
        url,
        data=metadata,
        headers={
            "Authorization": f"Bearer {access_token}",
            "Content-Type": "application/json; charset=UTF-8",
            "X-Upload-Content-Type": "application/octet-stream",
            "X-Upload-Content-Length": str(file_size),
        },
        method="POST",
    )
    with urllib.request.urlopen(req, timeout=HTTP_TIMEOUT_SECONDS) as resp:
        if resp.status != HTTPStatus.OK:
            raise RuntimeError(f"Unexpected status starting resumable session: {resp.status}")
        location = resp.headers.get("Location")
    if not isinstance(location, str) or not location:
        raise RuntimeError("GCS resumable session response missing Location header.")
    return location


def _put_chunk(
    session_url: str,
    chunk: bytes,
    start: int,
    total_size: int,
    ssl_context: ssl.SSLContext,
) -> tuple[int, bytes]:
    parsed = urllib.parse.urlsplit(session_url)
    path_and_query = parsed.path + (f"?{parsed.query}" if parsed.query else "")
    headers: dict[str, str] = {
        "Content-Type": "application/octet-stream",
        "Content-Length": str(len(chunk)),
    }
    if total_size > 0:
        end = start + len(chunk) - 1
        headers["Content-Range"] = f"bytes {start}-{end}/{total_size}"

    conn = http.client.HTTPSConnection(
        parsed.hostname or "storage.googleapis.com",
        parsed.port or http.client.HTTPS_PORT,
        timeout=HTTP_TIMEOUT_SECONDS,
        context=ssl_context,
    )
    try:
        conn.request("PUT", path_and_query, body=chunk, headers=headers)
        resp = conn.getresponse()
        body = resp.read()
        return resp.status, body
    finally:
        conn.close()


def _parse_json_object(raw: bytes) -> dict[str, object]:
    parsed: object = json.loads(raw.decode("utf-8"))
    if not isinstance(parsed, dict):
        raise RuntimeError("Expected JSON object response from GCS.")
    return parsed


def _upload_file_chunks(session_url: str, file_path: Path, file_size: int) -> dict[str, object]:
    ssl_context = ssl.create_default_context()
    if file_size == 0:
        status, body = _put_chunk(session_url, b"", 0, 0, ssl_context)
        if status not in (HTTPStatus.OK, HTTPStatus.CREATED):
            raise RuntimeError(f"Empty object upload failed (HTTP {status}): {body[:300]!r}")
        return _parse_json_object(body)

    with file_path.open("rb") as handle:
        offset = 0
        while offset < file_size:
            handle.seek(offset)
            chunk = handle.read(CHUNK_SIZE_BYTES)
            if not chunk:
                break

            is_final = (offset + len(chunk)) >= file_size
            status = 0
            body = b""
            for attempt in range(MAX_RETRIES):
                try:
                    status, body = _put_chunk(session_url, chunk, offset, file_size, ssl_context)
                except (OSError, http.client.HTTPException) as exc:
                    if attempt == MAX_RETRIES - 1:
                        raise RuntimeError(f"Network error uploading chunk at offset {offset}: {exc}") from exc
                    time.sleep(BASE_RETRY_DELAY_SECONDS * (2**attempt))
                    continue

                if is_final and status in (HTTPStatus.OK, HTTPStatus.CREATED):
                    return _parse_json_object(body)
                # GCS uses HTTP 308 ("Resume Incomplete") for acknowledged intermediate chunks.
                if not is_final and status == HTTPStatus.PERMANENT_REDIRECT:
                    break
                if status in TRANSIENT_HTTP_STATUSES and attempt < MAX_RETRIES - 1:
                    time.sleep(BASE_RETRY_DELAY_SECONDS * (2**attempt))
                    continue
                raise RuntimeError(
                    f"GCS chunk upload failed at offset {offset} (HTTP {status}): {body[:300]!r}"
                )

            offset += len(chunk)

    raise RuntimeError("Upload loop exited without receiving final GCS completion response.")


def upload_archive(bucket: str, object_name: str, file_path: Path, staging_dir: Path) -> None:
    sa_json_raw = os.environ.get("GCS_SA_KEY_JSON", "").strip()
    if not sa_json_raw:
        raise RuntimeError("GCS_SA_KEY_JSON environment variable is empty or unset.")

    sa_info: dict[str, str] = json.loads(sa_json_raw)
    file_size = file_path.stat().st_size

    access_token = _mint_access_token(sa_info, staging_dir)
    session_url = _start_resumable_session(access_token, bucket, object_name, file_size)
    result = _upload_file_chunks(session_url, file_path, file_size)

    remote_size = int(str(result.get("size", "-1")))
    if remote_size != file_size:
        raise RuntimeError(
            f"Uploaded object size mismatch for {object_name}: local={file_size}, remote={remote_size}"
        )


def parse_args(argv: list[str]) -> argparse.Namespace:
    parser = argparse.ArgumentParser(description="Write-only resumable GCS backup uploader.")
    parser.add_argument("--bucket", required=True, help="Target GCS bucket name (without gs://).")
    parser.add_argument("--object", required=True, dest="object_name", help="Destination object path.")
    parser.add_argument("--file", required=True, type=Path, dest="file_path", help="Local archive to upload.")
    parser.add_argument(
        "--staging-dir",
        type=Path,
        default=None,
        help="0700 directory for ephemeral OpenSSL signing key (defaults to file parent).",
    )
    return parser.parse_args(argv)


def main(argv: list[str] | None = None) -> int:
    args = parse_args(sys.argv[1:] if argv is None else argv)
    file_path: Path = args.file_path
    if not file_path.is_file():
        print(f"Error: archive file not found: {file_path}", file=sys.stderr)
        return 1

    staging_dir = args.staging_dir if args.staging_dir is not None else file_path.parent
    try:
        upload_archive(
            bucket=args.bucket.removeprefix("gs://").strip("/"),
            object_name=args.object_name.lstrip("/"),
            file_path=file_path,
            staging_dir=staging_dir,
        )
    except urllib.error.HTTPError as exc:
        detail = exc.read().decode("utf-8", errors="replace")[:400]
        print(f"GCS HTTP error ({exc.code}): {detail}", file=sys.stderr)
        return 1
    except Exception as exc:
        print(f"GCS upload failed: {exc}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
