"""The error handlers on a small app of their own, so main.app is never changed.

main.app raises no AppError and no custom HTTPException today; these tests pin the
contract the handlers promise for when it does.
"""

import asyncio
from datetime import datetime, timedelta, timezone
from http import HTTPStatus

import httpx
from fastapi import FastAPI
from fastapi.testclient import TestClient
from starlette.exceptions import HTTPException

import config
import main
from conftest import assert_problem
from errors import AppError, register_error_handlers


def make_app() -> FastAPI:
    app = FastAPI()
    register_error_handlers(app)

    @app.get("/app-error")
    def app_error():
        raise AppError(422, "VALIDATION", "lat must be a number")

    @app.get("/gone")
    def gone():
        raise HTTPException(404, "Forecast for this cell was removed")

    @app.get("/teapot")
    def teapot():
        raise HTTPException(418, "I am a teapot", headers={"X-Reason": "test"})

    return app


def test_app_error_is_problem_json_with_its_own_status_code_and_detail():
    response = TestClient(make_app()).get("/app-error")
    body = assert_problem(response, 422, "VALIDATION")
    assert body["detail"] == "lat must be a number"
    assert body["title"] == HTTPStatus(422).phrase  # the wording differs between Python versions


def test_http_404_with_own_detail_keeps_that_detail():
    response = TestClient(make_app()).get("/gone")
    body = assert_problem(response, 404, "NOT_FOUND")
    assert body["detail"] == "Forecast for this cell was removed"


def test_other_http_status_maps_to_validation_and_keeps_headers():
    response = TestClient(make_app()).get("/teapot")
    body = assert_problem(response, 418, "VALIDATION")
    assert body["detail"] == "I am a teapot"
    assert response.headers["X-Reason"] == "test"


def test_default_make_client_is_a_plain_async_client():
    # Only builds the client; no request is sent. Timeouts are applied per request
    # by provider.fetch_forecast, not here.
    client = main.make_client(config.get_settings())
    assert type(client) is httpx.AsyncClient
    assert type(client._transport) is httpx.AsyncHTTPTransport  # a real network transport
    assert not client.is_closed
    asyncio.run(client.aclose())
    assert client.is_closed


def test_utc_now_is_the_real_clock_in_utc():
    before = datetime.now(timezone.utc)
    now = main.utc_now()
    after = datetime.now(timezone.utc)
    assert now.tzinfo is timezone.utc
    assert before <= now <= after
    assert after - before < timedelta(seconds=5)
