"""MCP server for AI agents at /mcp, built with fastapi-mcp.

Every route tagged "mcp" becomes one tool: its name is the route's operation_id, its description
the summary and docstring, its input the request model's fields from schemas.py. So the texts are
written once, in the routers and schemas.py, and Swagger lists the agent tools in its "mcp" section.

To give agents a route, add the tag to that route only, not to its router:
    @router.post("/select", operation_id="select_rows", tags=["mcp"], ...)
Every tool is loaded by the agent at the start of each conversation (a few hundred tokens each),
so tag only what agents need.

Agents call the routes with their own Authorization header, forwarded from their /mcp connection
(set it in the agent's MCP client): the login check, validation, permissions (access.py) and
database rules are the same as for the REST API. /mcp itself needs the key too.
The group of a call: every tool whose route reads X-Group-Id takes an x_group_id argument, sent to
the route as that header, so an agent can call list_my_groups and pick a group per call. An
X-Group-Id header set on the connection is forwarded too, as the default; the argument replaces it.
Only agents see the argument: the REST API and Swagger keep the header alone.
An agent's key is an API key (tk_..., create_api_key or assign_api_key): it works only in its groups,
as its person (a group key as no one), and needs a group like every other caller.
"""
import logging

from fastapi import FastAPI
from fastapi_mcp import AuthConfig, FastApiMCP

from access import GROUP_HEADER
from routers.auth import VerifyAuth

_log = logging.getLogger("uvicorn.error")      # shown in the uvicorn output

GROUP_ARGUMENT = "x_group_id"
_GROUP_SCHEMA = {
    "type": "string", "format": "uuid", "title": GROUP_ARGUMENT,
    "description": "The group to work in for this call: a group_id from list_my_groups. "
                   "Leave it out to use the group set on the connection, if any.",
}


def _reads_group(operation: dict) -> bool:
    return any(p.get("in") == "header" and p.get("name", "").lower() == GROUP_HEADER.lower()
               for p in operation.get("parameters", []))


class _GroupMCP(FastApiMCP):
    """fastapi-mcp turns query, path and body parameters into tool arguments, never headers: this
    adds x_group_id to the tools of routes that read X-Group-Id and sends it as that header."""

    def setup_server(self) -> None:
        super().setup_server()
        self._group_tools = set()
        for tool in self.tools:
            if not _reads_group(self.operation_map[tool.name]):
                continue
            properties = tool.inputSchema.setdefault("properties", {})
            if GROUP_ARGUMENT in properties:      # the route's own field of that name: keep it, no argument
                _log.warning("MCP tool %s already has a %s field: it gets no group argument", tool.name, GROUP_ARGUMENT)
                continue
            properties[GROUP_ARGUMENT] = dict(_GROUP_SCHEMA)
            self._group_tools.add(tool.name)

    async def _execute_api_tool(self, client, tool_name, arguments, operation_map, http_request_info=None):
        if tool_name in self._group_tools and arguments and arguments.get(GROUP_ARGUMENT):
            arguments = dict(arguments)
            group = str(arguments.pop(GROUP_ARGUMENT))
            if http_request_info is not None:     # replaces the connection's header, which is forwarded last
                headers = {k: v for k, v in http_request_info.headers.items() if k.lower() != GROUP_HEADER.lower()}
                http_request_info = http_request_info.model_copy(update={"headers": {**headers, GROUP_HEADER: group}})
            else:
                arguments[GROUP_HEADER] = group   # a header parameter of the route: fastapi-mcp sends it as one
        return await super()._execute_api_tool(client, tool_name, arguments, operation_map, http_request_info)


def mount(app: FastAPI) -> FastApiMCP:
    """Add /mcp to the app. Call it after every router is included."""
    mcp = _GroupMCP(
        app,
        name="takekontrol",
        include_tags=["mcp"],
        headers=["authorization", "x-group-id", "x-language", "x-demo-generation"],
        auth_config=AuthConfig(dependencies=[VerifyAuth]),      # /mcp needs an API key or token
    )
    mcp.mount_http(mount_path="/mcp")
    return mcp


def refresh(mcp: FastApiMCP) -> None:
    """Build the tools again at startup, once the database enums are loaded, so the input fields list
    their values. Logs the tool names, so a missing or misspelled tag shows at once."""
    mcp.setup_server()
    for tool in mcp.tools:
        # fastapi-mcp adds an example response to every description; agents don't need it, it costs tokens
        tool.description = tool.description.split("\n\n### Responses:")[0]
    _log.info("MCP tools for agents: %s", ", ".join(tool.name for tool in mcp.tools) or "none")
