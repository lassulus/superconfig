#!/usr/bin/env python3
"""One MCP server (stdio) for the MCP Adapter plugin of any WordPress site.

The tools take the site as an argument and forward to
https://<site>/wp-json/mcp/mcp-adapter-default-server, so a new site needs no
new MCP server entry in the client's config, only its credentials.

Credentials (application passwords, which WordPress issues per site and
user) are kept in $XDG_CONFIG_HOME/wordpress-mcp/sites.json (mode 600) as a
map of site to Authorization header. add_site checks them against the site
before saving.
"""

from __future__ import annotations

import base64
import json
import os
from pathlib import Path
from typing import Any
from urllib.parse import urlsplit

import httpx2
from mcp import Client
from mcp.client.streamable_http import streamable_http_client
from mcp.server.mcpserver import MCPServer
from mcp.server.mcpserver.exceptions import ToolError
from mcp.shared._httpx_utils import create_mcp_http_client

ENDPOINT = "/wp-json/mcp/mcp-adapter-default-server"


def sites_file() -> Path:
    config = os.environ.get("XDG_CONFIG_HOME") or str(Path.home() / ".config")
    return Path(config) / "wordpress-mcp" / "sites.json"


def load_sites() -> dict[str, str]:
    try:
        sites: dict[str, str] = json.loads(sites_file().read_text())
    except FileNotFoundError:
        return {}
    return sites


def save_sites(sites: dict[str, str]) -> None:
    path = sites_file()
    path.parent.mkdir(parents=True, exist_ok=True)
    tmp = path.with_suffix(".tmp")
    fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    with os.fdopen(fd, "w") as f:
        json.dump(sites, f, indent=2, sort_keys=True)
        f.write("\n")
    tmp.replace(path)


def normalize(site: str) -> str:
    """beesmooth.ch, https://beesmooth.ch/ and www.beesmooth.ch/x all name
    the host, which is the key in sites.json."""
    host = urlsplit(site if "//" in site else "//" + site).hostname
    if not host:
        raise ToolError(f"not a site: {site!r}")
    return host


def authorization(site: str) -> str:
    auth = load_sites().get(site)
    if auth is None:
        raise ToolError(
            f"no credentials for {site}; add them with add_site "
            "(WordPress user and an application password for it)"
        )
    return auth


async def call(
    site: str, auth: str, tool: str | None, arguments: dict[str, Any]
) -> Any:
    """tools/list when tool is None, else tools/call; one connection each."""
    url = f"https://{site}{ENDPOINT}"
    # The SDK reports a refused request (wrong password: 401) only as "error
    # response", so keep the last one for the message.
    refused: list[str] = []

    async def note(response: httpx2.Response) -> None:
        if response.status_code >= 400:
            await response.aread()
            refused[:] = [f"HTTP {response.status_code}: {response.text[:300]}"]

    try:
        async with create_mcp_http_client(headers={"Authorization": auth}) as http:
            http.event_hooks["response"].append(note)
            async with Client(streamable_http_client(url, http_client=http)) as client:
                if tool is None:
                    listed = await client.list_tools()
                    return [
                        t.model_dump(mode="json", by_alias=True, exclude_none=True)
                        for t in listed.tools
                    ]
                result = await client.call_tool(tool, arguments)
    except ToolError:
        raise
    except Exception as e:
        # the transport's task group wraps the real error
        cause: BaseException = e
        while isinstance(cause, BaseExceptionGroup) and len(cause.exceptions) == 1:
            cause = cause.exceptions[0]
        detail = refused[0] if refused else f"{type(cause).__name__}: {cause}"
        raise ToolError(f"{url}: {detail}") from e
    dumped = result.model_dump(mode="json", by_alias=True, exclude_none=True)
    if result.is_error:
        raise ToolError(json.dumps(dumped.get("content", dumped)))
    return dumped


mcp = MCPServer(
    "wordpress",
    instructions=(
        "WordPress sites with the MCP Adapter plugin. Every tool takes the "
        "site (its domain). List a site's tools with list_tools, run one "
        "with call_tool. A site not in sites needs add_site first."
    ),
)


@mcp.tool()
def sites() -> list[str]:
    """Sites with saved credentials."""
    return sorted(load_sites())


@mcp.tool()
async def add_site(site: str, user: str, application_password: str) -> list[str]:
    """Save credentials for a site, after checking them by listing its tools.
    The application password is made in WordPress under Users > Profile >
    Application Passwords. Returns the site's tool names."""
    site = normalize(site)
    token = base64.b64encode(f"{user}:{application_password}".encode()).decode()
    auth = f"Basic {token}"
    tools = await call(site, auth, None, {})
    found = load_sites()
    found[site] = auth
    save_sites(found)
    return [t["name"] for t in tools]


@mcp.tool()
async def list_tools(site: str) -> Any:
    """The tools of a site's MCP server, with their input schemas."""
    site = normalize(site)
    return await call(site, authorization(site), None, {})


@mcp.tool()
async def call_tool(
    site: str, name: str, arguments: dict[str, Any] | None = None
) -> Any:
    """Run one of a site's tools (see list_tools) with its arguments."""
    site = normalize(site)
    return await call(site, authorization(site), name, arguments or {})


def main() -> None:
    mcp.run()


if __name__ == "__main__":
    main()
