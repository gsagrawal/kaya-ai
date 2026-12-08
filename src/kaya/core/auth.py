"""Bearer-token authentication shared by both services."""

import hmac

MIN_TOKEN_LENGTH = 32  # 256 random bits is 43+ characters in any common encoding


def validate_tokens(*tokens: str | None) -> tuple[str, ...]:
    """The configured (non-empty) tokens; weak ones are refused so bad config fails at startup."""
    configured = tuple(t for t in tokens if t)
    if not configured:
        raise ValueError("no token configured")
    if any(len(t) < MIN_TOKEN_LENGTH for t in configured):
        raise ValueError(f"tokens must be at least {MIN_TOKEN_LENGTH} characters")
    return configured


def bearer_token(authorization: str | None) -> str | None:
    """Extract the token from an `Authorization: Bearer <token>` header, or None."""
    if not authorization:
        return None
    scheme, _, token = authorization.partition(" ")
    if scheme.lower() != "bearer" or not token:
        return None
    return token.strip()


def token_matches(presented: str | None, accepted: tuple[str, ...]) -> bool:
    """Constant-time check against every accepted slot (current and next), with no early exit."""
    if presented is None:
        return False
    candidate = presented.encode()
    matches = [hmac.compare_digest(candidate, token.encode()) for token in accepted]
    return any(matches)
