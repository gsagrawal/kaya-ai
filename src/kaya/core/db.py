"""Postgres connections for the serverless services."""

import psycopg

CONNECT_TIMEOUT_S = 5


def connect(url: str) -> psycopg.Connection:
    """Open a connection that is safe behind the Supabase pooler in transaction mode.

    The pooler hands each transaction to any server connection, so server-side prepared statements
    (which live on one server connection) must be off: prepare_threshold=None.
    """
    return psycopg.connect(url, prepare_threshold=None, connect_timeout=CONNECT_TIMEOUT_S)


async def connect_async(url: str) -> psycopg.AsyncConnection:
    """The same, for the async MCP service."""
    return await psycopg.AsyncConnection.connect(
        url, prepare_threshold=None, connect_timeout=CONNECT_TIMEOUT_S
    )
