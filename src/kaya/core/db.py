"""Postgres connections for the serverless services."""

import psycopg


def connect(url: str) -> psycopg.Connection:
    """Open a connection that is safe behind the Supabase pooler in transaction mode.

    The pooler hands each transaction to any server connection, so server-side prepared statements
    (which live on one server connection) must be off: prepare_threshold=None.
    """
    return psycopg.connect(url, prepare_threshold=None)
