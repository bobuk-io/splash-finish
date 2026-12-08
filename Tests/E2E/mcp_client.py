# /// script
# requires-python = ">=3.10"
# dependencies = ["mcp==2.3.0"]
# ///
"""An MCP client for the Splash Finish end-to-end tests, built on the official `mcp` package.

It connects over stdio (`--command`, `--arg`) or Streamable HTTP (`--url`, `--token`), lists the
tools, calls `ask_choice` once and prints one JSON object on stdout:

    {"tools": [...], "result": {...} | null, "cancelled": bool, "late_responses": [...], "error": str | null}

Scenarios:
  answer   wait for the result of the call.
  timeout  the same; the server's own timeout ends the call.
  cancel   cancel the call once `--cancel-file` exists (the client sends notifications/cancelled),
           then keep the connection open for `--linger` seconds and report every answer the
           server still sent for a request that was no longer pending in `late_responses`.
           Errors the SDK makes up itself when a stream closes (CONNECTION_CLOSED) are not
           answers from the server; they go to `client_errors`.

Run it with `uv run --script Tests/E2E/mcp_client.py ...`; diagnostics go to stderr only.
"""

from __future__ import annotations

import argparse
import json
import logging
import os
import sys
import traceback
import warnings

import anyio
from mcp import Client
from mcp.client.stdio import StdioServerParameters
from mcp.client.streamable_http import CONNECTION_CLOSED, streamable_http_client
from mcp.shared import jsonrpc_dispatcher
from mcp.shared._httpx_utils import create_mcp_http_client


class LateResponses:
    """Responses the SDK drops because their request is no longer pending.

    The SDK only logs the id of such a response, so this wraps the one place that drops them
    (`JSONRPCDispatcher._resolve_pending`, mcp==2.3.0) to keep what was dropped.
    """

    def __init__(self) -> None:
        self.server: list[dict] = []
        self.client: list[dict] = []
        dispatcher = jsonrpc_dispatcher.JSONRPCDispatcher
        original = dispatcher._resolve_pending
        late = self

        def resolve_pending(self, request_id, outcome):  # noqa: ANN001 - the SDK's private signature
            pending = self._pending.get(jsonrpc_dispatcher.coerce_request_id(request_id)) if request_id is not None else None
            if pending is None:
                if isinstance(outcome, dict):
                    late.server.append({"id": str(request_id), "result": outcome})
                elif getattr(outcome, "code", None) == CONNECTION_CLOSED:
                    late.client.append({"id": str(request_id), "error": outcome.message})
                else:
                    late.server.append({"id": str(request_id), "error": getattr(outcome, "message", str(outcome))})
            return original(self, request_id, outcome)

        dispatcher._resolve_pending = resolve_pending


def parse_arguments() -> argparse.Namespace:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--command", help="stdio: the server executable")
    parser.add_argument("--arg", action="append", default=[], help="stdio: one server argument (repeat)")
    parser.add_argument("--url", help="Streamable HTTP: the endpoint")
    parser.add_argument("--token", help="Streamable HTTP: the Bearer token")
    parser.add_argument("--scenario", choices=["answer", "cancel", "timeout"], required=True)
    parser.add_argument("--question", required=True)
    parser.add_argument("--option", action="append", default=[], help="an option label (repeat)")
    parser.add_argument("--multiple", action="store_true")
    parser.add_argument("--allow-custom", action="store_true")
    parser.add_argument("--project")
    parser.add_argument("--cancel-file", help="cancel: cancel the call once this file exists")
    parser.add_argument("--linger", type=float, default=2.0, help="cancel: seconds to wait for a late response")
    parser.add_argument("--read-timeout", type=float, default=120.0, help="seconds the client waits for the result")
    arguments = parser.parse_args()
    if (arguments.command is None) == (arguments.url is None):
        parser.error("pass exactly one of --command or --url")
    if arguments.scenario == "cancel" and not arguments.cancel_file:
        parser.error("cancel needs --cancel-file")
    return arguments


def server_for(arguments: argparse.Namespace):
    if arguments.command:
        # The server gets exactly this process's environment, which the test reduced.
        return StdioServerParameters(command=arguments.command, args=arguments.arg, env=dict(os.environ))
    headers = {"Authorization": f"Bearer {arguments.token}"} if arguments.token else None
    return streamable_http_client(arguments.url, http_client=create_mcp_http_client(headers=headers))


async def run(arguments: argparse.Namespace, late: LateResponses) -> dict:
    report: dict = {"tools": [], "result": None, "cancelled": False, "late_responses": [], "client_errors": [],
                    "error": None}
    call = {"question": arguments.question, "options": [{"label": label} for label in arguments.option]}
    if arguments.multiple:
        call["multiple"] = True
    if arguments.allow_custom:
        call["allow_custom"] = True
    if arguments.project:
        call["project"] = arguments.project
    async with Client(server_for(arguments), read_timeout_seconds=arguments.read_timeout) as client:
        report["protocolVersion"] = client.protocol_version
        report["tools"] = [tool.name for tool in (await client.list_tools()).tools]
        if arguments.scenario in ("answer", "timeout"):
            result = await client.call_tool("ask_choice", call, read_timeout_seconds=arguments.read_timeout)
            report["result"] = result.model_dump(mode="json", by_alias=True, exclude_none=True)
            return report
        async with anyio.create_task_group() as group:
            async def ask() -> None:
                result = await client.call_tool("ask_choice", call, read_timeout_seconds=arguments.read_timeout)
                report["result"] = result.model_dump(mode="json", by_alias=True, exclude_none=True)

            group.start_soon(ask)
            with anyio.fail_after(arguments.read_timeout):
                while not os.path.exists(arguments.cancel_file) and report["result"] is None:
                    await anyio.sleep(0.05)
            if report["result"] is None:
                group.cancel_scope.cancel()
                report["cancelled"] = True
        # Any response to the cancelled call arrives before the answer to a later request.
        await anyio.sleep(arguments.linger)
        with warnings.catch_warnings():
            # ping exists on the handshake-era protocol versions Splash Finish serves.
            warnings.simplefilter("ignore")
            await client.send_ping()
        report["late_responses"] = list(late.server)
        report["client_errors"] = list(late.client)
        return report


def main() -> int:
    arguments = parse_arguments()
    late = LateResponses()
    logging.basicConfig(level=logging.WARNING, stream=sys.stderr)
    logging.getLogger("mcp").setLevel(logging.DEBUG)
    try:
        report = anyio.run(run, arguments, late)
    except BaseException as error:  # noqa: BLE001 - the test reads the failure from stdout
        traceback.print_exc(file=sys.stderr)
        report = {"tools": [], "result": None, "cancelled": False, "late_responses": list(late.server),
                  "client_errors": list(late.client), "error": f"{type(error).__name__}: {error}"}
    print(json.dumps(report, sort_keys=True))
    return 0 if report.get("error") is None else 1


if __name__ == "__main__":
    sys.exit(main())
