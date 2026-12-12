"""Unit tests for the API's per-process PostgreSQL connection pool (#40).

Every test injects fake connections through ``get_db`` (the pool's only way
to open a connection), so no database is needed. The ``api_client`` fixture
installs a fresh pool per test.
"""

import jwt
import psycopg2
import pytest


class _FakeCursor:
    def __init__(self, conn):
        self.conn = conn

    def __enter__(self):
        return self

    def __exit__(self, *_exc_info):
        return False

    def execute(self, query, params=None):
        self.conn.queries.append(query)
        if self.conn.dead:
            raise psycopg2.OperationalError("server closed the connection")

    def fetchall(self):
        return []

    def fetchone(self):
        return {"count": 0}


class _FakeConnection:
    def __init__(self, name):
        self.name = name
        self.closed = 0
        self.dead = False
        self.rollback_fails = False
        self.queries = []
        self.rollbacks = 0

    def cursor(self, *_args, **_kwargs):
        return _FakeCursor(self)

    def rollback(self):
        if self.rollback_fails:
            raise psycopg2.InterfaceError("connection already closed")
        self.rollbacks += 1

    def close(self):
        self.closed = 1


@pytest.fixture
def connections(api_module, api_client, monkeypatch):
    """Record every connection the pool opens through get_db()."""
    opened = []

    def connect():
        conn = _FakeConnection(f"conn-{len(opened)}")
        opened.append(conn)
        return conn

    monkeypatch.setattr(api_module, "get_db", connect)
    return opened


def _admin_headers(_api_client):
    # Mint the JWT directly: /api/v1/auth/token is rate-limited per process,
    # and other suites rely on its remaining budget.
    token = jwt.encode(
        {"sub": "test-admin", "role": "admin"},
        "test-only-jwt-secret-not-for-production",
        algorithm="HS256",
    )
    return {"Authorization": f"Bearer {token}"}


def test_sequential_requests_reuse_one_connection(api_client, connections):
    headers = _admin_headers(api_client)

    for _ in range(3):
        response = api_client.get("/api/v1/sessions", headers=headers)
        assert response.status_code == 200

    assert len(connections) == 1
    conn = connections[0]
    assert not conn.closed
    # Every return rolls back, so no request leaves a transaction open.
    assert conn.rollbacks == 3
    # The reused connection is pinged before each reuse.
    assert conn.queries.count("SELECT 1") == 2


def test_readiness_probe_uses_the_pool(api_client, connections):
    for _ in range(5):
        response = api_client.get("/health/ready")
        assert response.status_code == 200

    assert len(connections) == 1
    assert not connections[0].closed


def test_connection_is_returned_after_a_non_connection_error(api_module, connections):
    pool = api_module._DB_POOL

    with pytest.raises(psycopg2.ProgrammingError):
        with api_module.db_connection():
            raise psycopg2.ProgrammingError("bad query")

    assert pool.stats() == {"idle": 1, "in_use": 0}
    assert connections[0].rollbacks == 1
    assert not connections[0].closed


@pytest.mark.parametrize("error", [psycopg2.OperationalError, psycopg2.InterfaceError])
def test_broken_connection_is_discarded_not_reused(api_module, connections, error):
    pool = api_module._DB_POOL

    with pytest.raises(error):
        with api_module.db_connection():
            raise error("connection lost")

    assert connections[0].closed
    assert pool.stats() == {"idle": 0, "in_use": 0}

    with api_module.db_connection() as conn:
        assert conn is connections[1]


def test_connection_that_died_while_idle_is_replaced(api_module, connections):
    with api_module.db_connection():
        pass
    connections[0].dead = True  # e.g. PostgreSQL restarted while it sat idle

    with api_module.db_connection() as conn:
        assert conn is connections[1]

    assert connections[0].closed
    assert api_module._DB_POOL.stats() == {"idle": 1, "in_use": 0}


def test_first_request_after_an_outage_succeeds(api_client, connections):
    """The resilience test's recovery assertion, at unit scale."""
    headers = _admin_headers(api_client)
    assert api_client.get("/api/v1/sessions", headers=headers).status_code == 200

    connections[0].dead = True

    response = api_client.get("/api/v1/sessions", headers=headers)
    assert response.status_code == 200
    assert len(connections) == 2


def test_connection_that_cannot_roll_back_is_discarded(api_module, connections):
    with api_module.db_connection() as conn:
        conn.rollback_fails = True

    assert connections[0].closed
    assert api_module._DB_POOL.stats() == {"idle": 0, "in_use": 0}


def test_pool_is_bounded_and_exhaustion_is_a_503(
    api_module, api_client, connections, monkeypatch
):
    pool = api_module._ConnectionPool(2)
    monkeypatch.setattr(api_module, "_DB_POOL", pool)
    first = pool.acquire()
    second = pool.acquire()

    with pytest.raises(api_module.DatabasePoolExhausted):
        pool.acquire()
    assert len(connections) == 2

    # The exhausted path reaches clients as the retryable JSON 503.
    response = api_client.get("/api/v1/sessions", headers=_admin_headers(api_client))
    assert response.status_code == 503
    assert response.get_json() == {"error": "database unavailable"}

    pool.release(first)
    pool.release(second)
    assert pool.stats() == {"idle": 2, "in_use": 0}


def test_failed_connect_does_not_leak_a_slot(api_module, api_client, monkeypatch):
    pool = api_module._ConnectionPool(1)

    def unavailable():
        raise psycopg2.OperationalError("could not connect")

    monkeypatch.setattr(api_module, "get_db", unavailable)
    for _ in range(3):
        with pytest.raises(psycopg2.OperationalError):
            pool.acquire()

    assert pool.stats() == {"idle": 0, "in_use": 0}


def test_pool_is_never_shared_across_a_fork(api_module, connections, monkeypatch):
    pool = api_module._DB_POOL
    with api_module.db_connection():
        pass
    parent_conn = connections[0]

    # Simulate running in a forked child (e.g. gunicorn preload_app).
    child_pid = pool._pid + 1
    monkeypatch.setattr(api_module.os, "getpid", lambda: child_pid)

    with api_module.db_connection() as conn:
        assert conn is not parent_conn

    # The parent's connection is abandoned, not closed: closing it in the
    # child would terminate the parent's session on the shared socket.
    assert not parent_conn.closed
    assert pool.stats() == {"idle": 1, "in_use": 0}


def test_close_all_closes_idle_connections(api_module, connections):
    with api_module.db_connection():
        pass

    api_module._DB_POOL.close_all()

    assert connections[0].closed
    assert api_module._DB_POOL.stats() == {"idle": 0, "in_use": 0}


@pytest.mark.parametrize("raw", ["0", "65", "-1", "four", ""])
def test_pool_size_outside_its_domain_is_rejected(api_module, monkeypatch, raw):
    monkeypatch.setenv("ASH_DB_POOL_MAX", raw)

    with pytest.raises(RuntimeError, match="ASH_DB_POOL_MAX must be an integer 1-64"):
        api_module._pool_max_from_env()


@pytest.mark.parametrize("raw,expected", [("1", 1), ("4", 4), ("64", 64)])
def test_pool_size_inside_its_domain_is_accepted(
    api_module, monkeypatch, raw, expected
):
    monkeypatch.setenv("ASH_DB_POOL_MAX", raw)

    assert api_module._pool_max_from_env() == expected
