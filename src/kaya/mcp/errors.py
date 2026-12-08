"""The typed errors a tool can return (docs/06-mcp-design.md section 3, point 6).

Messages are fixed text chosen here. They never contain SQL, stack traces or anything a caller or the
data supplied, so an error cannot carry instructions either.
"""

import json

MESSAGES = {
    "invalid_argument": "One or more arguments are invalid. Check the tool's input schema.",
    "range_too_large": "The date range is longer than 92 days. Use a shorter range or call again per period.",
    "not_found": "No record matches that identifier.",
    "rate_limited": "Too many calls in the last minute. Wait a minute and try again.",
    "internal": "The request could not be completed. Try again, or use a smaller date range.",
}


class ToolFailure(Exception):
    """Raised by tool code; the server turns it into an error result and an audit row."""

    def __init__(self, code: str, message: str | None = None):
        super().__init__(code)
        self.code = code
        self.message = message or MESSAGES[code]

    def to_json(self) -> str:
        return json.dumps({"error": self.code, "message": self.message}, separators=(",", ":"))

    @property
    def audit_status(self) -> str:
        return "error" if self.code == "internal" else "rejected"
