"""Error handlers, logging set-up and the clock, without changing main.app."""

import logging
from datetime import UTC, datetime, timedelta

from fastapi import FastAPI
from fastapi.testclient import TestClient
from starlette.exceptions import HTTPException

import main
from conftest import assert_problem
from errors import register_error_handlers


def make_app() -> FastAPI:
    app = FastAPI()
    register_error_handlers(app)

    @app.get("/gone")
    def gone():
        raise HTTPException(404, "This plan was removed")

    @app.get("/teapot")
    def teapot():
        raise HTTPException(418, "I am a teapot", headers={"X-Reason": "test"})

    return app


def test_http_404_with_own_detail_keeps_that_detail():
    body = assert_problem(TestClient(make_app()).get("/gone"), 404, "NOT_FOUND")
    assert body["detail"] == "This plan was removed"


def test_other_http_status_maps_to_validation_and_keeps_headers():
    response = TestClient(make_app()).get("/teapot")
    body = assert_problem(response, 418, "VALIDATION")
    assert body["detail"] == "I am a teapot"
    assert response.headers["X-Reason"] == "test"


def test_configure_logging_twice_adds_no_second_handler():
    before = {name: list(logging.getLogger(name).handlers) for name in main.SERVICE_LOGGERS}
    main.configure_logging()  # already ran once at import
    for name in main.SERVICE_LOGGERS:
        logger = logging.getLogger(name)
        assert logger.handlers == before[name]
        assert sum(isinstance(h, main._StderrHandler) for h in logger.handlers) == 1
        assert logger.level == logging.INFO


def test_utc_now_is_the_real_clock_in_utc():
    before = datetime.now(UTC)
    now = main.utc_now()
    after = datetime.now(UTC)
    assert now.tzinfo is UTC
    assert before <= now <= after
    assert after - before < timedelta(seconds=5)
