"""Who calls: an Auth0 login (JWT) or an API key (tk_...), checked on every route. No routes of its own."""
import hashlib
import logging
import time
import zlib
from typing import Annotated

from config import settings
from fastapi import Depends, HTTPException, Request, status
from fastapi.concurrency import run_in_threadpool
from fastapi.security import HTTPAuthorizationCredentials, HTTPBearer
from jose import jwt
import requests
import secrets

_log = logging.getLogger("uvicorn.error")

# What other files should import. Everything else here is internal (leading underscore).
__all__ = ["VerifyAuth", "TokenAuth", "Token", "new_api_key"]


_security = HTTPBearer(auto_error=False)


def _userinfo(token: str) -> dict:
  try:
    response = requests.get(f"https://{settings.AUTH_DOMAIN}/userinfo",
                            headers={"Authorization": f"Bearer {token}"}, timeout=5)
  except requests.RequestException:
    raise HTTPException(status.HTTP_503_SERVICE_UNAVAILABLE, "The login service cannot be reached: try again.")
  if response.status_code != 200:
    _log.info("Auth0 /userinfo answered %s: %s", response.status_code, response.text[:200])
    raise HTTPException(status.HTTP_401_UNAUTHORIZED,
                        "Your login does not share your email with this app: log in again.")
  return response.json()


class Token(dict):
  """A checked login: its claims, as a dict (a JWT's payload, or an API key's sub and auth_method).
  An Auth0 login also keeps the token as sent, for userinfo only: it never leaves this module."""

  def __init__(self, claims: dict, raw: str | None = None):
    super().__init__(claims)
    self._raw = raw

  async def userinfo(self) -> dict:
    """What Auth0 says about the person behind this Auth0 login (sub, email, email_verified, name,
    given_name, family_name), asked with the login's own token: needs the openid scope, which the
    Auth0 SDKs ask for by default. Auth0 limits how often it is asked: only for a first login."""
    if self._raw is None:
      raise HTTPException(status.HTTP_401_UNAUTHORIZED, "Only an Auth0 login has a profile at Auth0.")
    return await run_in_threadpool(_userinfo, self._raw)

_rsa_keys: dict[str, dict] = {}  # {kid: rsa_key}
_last_fetched_at = 0.0

def _download_rsa_keys() -> dict[str, dict]:
  url = f"https://{settings.AUTH_DOMAIN}/.well-known/jwks.json"
  response = requests.get(url, timeout=5)
  response.raise_for_status()
  return {
      key["kid"]: {
          "kty": key.get("kty"),
          "kid": key.get("kid"),
          "use": key.get("use"),
          "n": key.get("n"),
          "e": key.get("e"),
      }
      for key in response.json().get("keys", [])
      if key.get("kid")
  }

def _get_rsa_key(kid: str | None) -> dict | None:
  global _rsa_keys, _last_fetched_at

  # If we already have the key, use it instantly with zero network calls
  if kid and kid in _rsa_keys:
    return _rsa_keys[kid]

  # If the kid is missing from cache, Auth0 may have rotated keys.
  # Check cooldown (60s) to protect against malicious spam of fake kids.
  now = time.monotonic()
  if now - _last_fetched_at > 60:
    try:
      _rsa_keys = _download_rsa_keys()
      _last_fetched_at = now
    except requests.exceptions.RequestException as e:
      _log.warning("Auth0 JWKS could not be fetched: %s", e)
      if not _rsa_keys:
        raise HTTPException(
            status_code=status.HTTP_503_SERVICE_UNAVAILABLE,
            detail="Logins cannot be checked right now: try again in a moment.",
        )

  # Check again after the fetch
  return _rsa_keys.get(kid)

# --- API keys (iam.api_keys) ----------------------------------------------------------------
# A key is "tk_", 32 random characters and 8 of checksum (the CRC32 of the rest). The checksum is
# checked here without the database: a mistyped or made-up key is refused at once. It does not prove
# the key exists (anyone can compute a CRC32): access.py finds it by its SHA-256, the only form the
# database keeps. The key itself never reaches the database, its logs or its backups.

KEY_START = "tk_"


def _key_hash(key: str) -> bytes:
  return hashlib.sha256(key.encode("utf-8")).digest()


def _checksum(body: str) -> str:
  return format(zlib.crc32(body.encode("utf-8")), "08x")


def _checksum_ok(key: str) -> bool:
  return len(key) > len(KEY_START) + 8 and secrets.compare_digest(key[-8:], _checksum(key[:-8]))


def new_api_key() -> tuple[str, bytes, str]:
  """A new key: (the key, shown once; its hash, the only thing stored in iam.api_keys; its first
  characters, to recognise it in a list)."""
  body = KEY_START + secrets.token_urlsafe(24)
  key = body + _checksum(body)
  return key, _key_hash(key), key[:11]


# Dependency to verify the token and extract user information.
# Every login gives a payload with "sub". Logins that are not Auth0 also have "auth_method".
#   api_key     an API key, tk_... (iam.api_keys): its sub is the key's SHA-256
async def _verify_auth_token(
    request: Request,
    credentials: HTTPAuthorizationCredentials = Depends(_security),
):
  if not credentials:
    raise HTTPException(
        status_code=status.HTTP_401_UNAUTHORIZED,
        detail="Missing authentication credentials.",
    )

  token = credentials.credentials

  # An API key: its checksum here; whether it exists, in access.py (its hash in iam.api_keys)
  if token.startswith(KEY_START):
    if not _checksum_ok(token):
      raise HTTPException(status.HTTP_401_UNAUTHORIZED, "This API key is not valid.")
    return Token({
        "sub": _key_hash(token),
        "auth_method": "api_key",
    })

  #An Auth0 token (requests is blocking: run it outside the event loop)
  return await run_in_threadpool(_verify_jwt, request, token)


def _verify_jwt(request: Request, token: str) -> dict:
  # Get the 'origin' or 'referer' header from the incoming request
  origin = request.headers.get("origin")
  referer = request.headers.get("referer")

  try:
    unverified_header = jwt.get_unverified_header(token)
  except Exception:
    raise HTTPException(
        status_code=status.HTTP_401_UNAUTHORIZED,
        detail="Send a login or an API key (tk_...) as Authorization: Bearer ...",
    )

  rsa_key = _get_rsa_key(unverified_header.get("kid"))

  if not rsa_key:
    raise HTTPException(
        status_code=status.HTTP_401_UNAUTHORIZED,
        detail="This login is not valid: log in again.",
    )

  try:
    # Decode and validate signature, audience, issuer, and expiration
    payload = jwt.decode(
        token,
        rsa_key,
        algorithms=settings.ALGORITHMS,
        audience=settings.API_AUDIENCE,
        issuer=f"https://{settings.AUTH_DOMAIN}/",
    )    
    return Token(payload, raw=token)
  except jwt.ExpiredSignatureError:
    raise HTTPException(
        status_code=status.HTTP_401_UNAUTHORIZED, detail="Your login has expired: log in again."
    )
  except jwt.JWTClaimsError:
    raise HTTPException(
        status_code=status.HTTP_401_UNAUTHORIZED,
        detail="This login is not for this app: log in again.",
    )
  except Exception:
    raise HTTPException(
        status_code=status.HTTP_401_UNAUTHORIZED,
        detail="This login is not valid: log in again.",
    )

# Use in routers (this module has no routes of its own):
#   router-wide:   APIRouter(..., dependencies=[VerifyAuth])   every route needs a valid key or token
#   as parameter:  token: TokenAuth                            the verified token's contents (access.py)
VerifyAuth = Depends(_verify_auth_token)
TokenAuth = Annotated[Token, VerifyAuth]