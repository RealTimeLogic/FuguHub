# Lua FastMCP for the Barracuda App Server

FuguHub packages the Lua FastMCP framework shared with LSP-Claw under
`cms/lib/.lua/fastmcp/`. Mako loads these modules once per Lua state.
Each mounted CMS creates its own registry, authorization callback and
HTTP transport in `cms/.lua/mcpserver.lua`.

Version 0.3.0 supports [MCP 2026-07-28](https://modelcontextprotocol.io/specification/2026-07-28)
over Streamable HTTP. Each POST carries one independent JSON-RPC message.
Clients can call a tool directly or use `server/discover` to inspect server
identity, instructions, capabilities and supported versions.

## Modules

| Module | Responsibility |
|---|---|
| `fastmcp.engine` | Component registration, authorization, schema boundaries, and MCP capabilities |
| `fastmcp.schema` | The supported JSON Schema subset, validation, defaults, and request-local copies |
| `fastmcp.dispatcher` | JSON-RPC method dispatch and MCP result translation |
| `fastmcp.http` | Stateless Streamable HTTP with JSON responses |

## Creating a Server

Use `FastMCP.create`, following the established constructor convention for
Barracuda App Server Lua modules:

```lua
-- Register the components once when the application loads.
local FastMCP = require "fastmcp.engine"

local mcp = FastMCP.create {
   name = "Device Assistant",
   version = "1.0.0",
   instructions = "Use read operations before mutations.",
   strictSchemas = true,
   authorize = function(component, ctx) return true end,
   onDuplicate = "replace"
}
```

The required `name` is a string. Optional strings include `title`,
`version` (defaults to the framework version) and `websiteUrl`.
`instructions` is a string or a function that takes the request context
table and returns a string. `icons` is an optional array of icon objects.
`defaultEnabled` is a boolean that defaults to true. The `authorize`
callback is described below. The `onDuplicate` string accepts `replace`
(the default), `ignore`, `warn` or `error`.

`strictSchemas` defaults to `true`. Validation always checks declared values.
Strict mode additionally rejects unknown object fields when a schema says
`additionalProperties = false`. Defaults are applied to a copy; caller-owned
argument tables and registration metadata are not changed. Schema validation
is not authorization.

Absent properties remain optional unless named by `required` or supplied with
a default. Lua tables are shape-checked: contiguous numeric-key tables are
arrays, string-key tables are objects, and an empty table may represent either.
Sparse, mixed-key, and invalid-key tables are rejected instead of being
silently converted to another JSON shape.

## Tools

```lua
mcp:tool("setLevel", {
   description = "Set the output level.",
   inputSchema = {
      type = "object",
      properties = {
         level = { type="integer", minimum=0, maximum=100 }
      },
      required = { "level" },
      additionalProperties = false
   },
   outputSchema = {
      type = "object",
      properties = { applied = { type="integer" } },
      required = { "applied" },
      additionalProperties = false
   },
   annotations = { idempotentHint=true }
}, function(args, ctx)
   return { applied=args.level }
end)
```

Input is validated before the handler runs. When `outputSchema` exists, the
handler's table result, or a `toolResult.structuredContent` value, is validated
afterward. Invalid client input becomes a tool error with structured `field`,
`code`, `expected`, and `received` details. Invalid output is reported as an
`outputValidation` tool implementation error.

A tool may provide `onInputError(validationError, arguments, ctx)` to translate
an input-validation failure into an application-specific `FastMCP.error`. If
the callback returns `nil`, FastMCP uses its normal `Invalid tool arguments`
error. The callback does not bypass validation or invoke the tool handler.

Useful result helpers are:

```lua
return FastMCP.error("Cannot set level", { code="deviceRejected" })

return FastMCP.toolResult {
   content = { { type="text", text="Level updated" } },
   structuredContent = { applied=42 },
   meta = { request="example" }
}
```

## Resources and Resource Templates

```lua
mcp:resource("device://status", {
   name="Device status", mimeType="application/json"
}, function(ctx)
   return { online=true }
end)

mcp:resourceTemplate("device://logs/{name}", {
   name="Named log",
   mimeType="text/plain",
   parameters = {
      name = { type="string", required=true, minLength=1 }
   }
}, function(params, ctx)
   return FastMCP.resourceContent { text=readLog(params.name) }
end)
```

Static resource values are also allowed. Template captures are percent-decoded
exactly once. `+` remains `+`, as appropriate for a URI path. Invalid percent
encoding and decoded slashes are rejected, and declared parameters are
validated before the handler runs.

## Prompts

```lua
mcp:prompt("diagnose", {
   description="Create a diagnostic workflow.",
   arguments = {
      symptom = { type="string", required=true, minLength=3 }
   }
}, function(args, ctx)
   return "Diagnose this symptom: " .. args.symptom
end)
```

Prompt arguments use the same schema subset and are rejected as JSON-RPC
invalid parameters when they do not validate. A prompt handler may return a
string, messages, or `FastMCP.promptResult`.

## Supported Schema Subset

The validator supports:

- `type`: `object`, `array`, `string`, `number`, `integer`, `boolean`, `null`
- `properties`, `required`, `additionalProperties`, and `default`
- `enum` and `items`
- `minimum`, `maximum`, `minLength`, and `maxLength`
- nested objects and arrays

This is deliberately not a complete JSON Schema implementation. Keywords such
as `$ref`, combinators, patterns, formats, tuple schemas, and conditional
schemas are unsupported. Tool schemas are checked at registration so an
unsupported keyword fails early.

## Registry Control and Authorization

```lua
mcp:disable("tool", "setLevel")
mcp:enable("tool", "setLevel")
mcp:remove("tool", "setLevel")
```

Kinds may be singular or plural: tool, resource, resourceTemplate, and prompt.
Removal also removes the ordering entry, so re-registering an identifier does
not duplicate it in list responses.

The server-level `authorize(component, ctx)` callback and component-level
`authorize(ctx)` callback control discovery and access. Returning false hides
or rejects the component. HTTP authentication and browser Origin policy belong
in the HTTP adapter/application and are separate from component authorization.

## Streamable HTTP

FuguHub routes `<cms-base>/mcp/` to the transport and keeps its binary
archive, transfer, asset and theme routes separate. The CMS checks the
request origin and bearer token on each call. A missing token disables the
endpoint. Browser preflight requires an allowed origin and no credentials.
The request and response limits are 5 MiB and 6 MiB. Forwarded headers
are untrusted. The application checks the shared engine protocol version
at startup. Upgrade all applications that share this Lua module cache
together and restart Mako.

`Http.streamable(mcp, options)` takes a FastMCP instance and an optional
table. It returns a transport whose `handle(cmd)` method writes the HTTP
response. Omit any option to use its default.

| Option | Type and default | Behavior |
|---|---|---|
| `authorizeOrigin` | Function, absent by default | Called with the Origin string or nil, the BAS request and a new context table. Return true to allow or false and an optional reason string to deny. Without a callback, requests with Origin are denied and other requests have no credential check. |
| `trustForwardedHeaders` | Boolean, false | Use forwarded host and scheme only behind a trusted proxy that sanitizes those headers. |
| `maxRequestBodyBytes` | Positive integer, 1048576 | Reject excessive declared or actual size with HTTP 413. |
| `maxResponseBytes` | Positive integer, 4194304 | Bound encoded responses. Encoding or size failures return HTTP 500, with a JSON-RPC error if it fits. |

### Sending a request

Use [Streamable HTTP](https://modelcontextprotocol.io/specification/2026-07-28/basic/transports/streamable-http)
with `Content-Type: application/json` and `Accept: application/json, text/event-stream`.
Send a POST for each call. OPTIONS handles browser preflight. Other methods
return 405. For example, on a local FuguHub instance with a configured token,
a client can list the tools without any prior calls.

```sh
# Set MCP_TOKEN to the configured token before calling the local server.
curl http://localhost/mcp/ \
  -H "Authorization: Bearer $MCP_TOKEN" \
  -H 'Content-Type: application/json' \
  -H 'Accept: application/json, text/event-stream' \
  -H 'MCP-Protocol-Version: 2026-07-28' \
  -H 'Mcp-Method: tools/list' \
  --data '{"jsonrpc":"2.0","id":1,"method":"tools/list","params":{"_meta":{"io.modelcontextprotocol/protocolVersion":"2026-07-28","io.modelcontextprotocol/clientCapabilities":{}}}}'
```

For each request, `MCP-Protocol-Version` and `Mcp-Method` must match the
version string in `params._meta` and the JSON-RPC method string. Include
`Mcp-Name` for `tools/call` and `prompts/get` (the `params.name` string)
and `resources/read` (the `params.uri` string). Use the specification's
Base64 encoding for header values that cannot be sent as plain ASCII.
The `io.modelcontextprotocol/clientCapabilities` object is required even
if empty. `io.modelcontextprotocol/clientInfo` is an optional object with
string `name` and `version` fields.

The dispatcher rejects invalid metadata with `-32602`, mismatched or missing
headers with `-32020` and unsupported revisions with `-32022`. These return
HTTP 400. Unknown methods return HTTP 404 and `-32601`. Accepted notifications
return HTTP 202 with an empty body. Tool execution errors use `isError=true`
in a completed result.

### Context and results

The handler's `ctx` table belongs to the request. `ctx.protocolVersion` and
`ctx.method` are strings. `ctx.jsonrpcId` is a string or integer and
`ctx.requestId` is its string representation on HTTP. `ctx.meta` contains
the request metadata table. `ctx.client.capabilities` is a table and
`ctx.client.info` is an optional table. Treat these client declarations
as unverified. Use the application's authorization checks for access decisions.
`ctx.serverOrigin` is an optional advisory URL string derived from the host
and scheme.

All successful JSON-RPC results carry `resultType="complete"` and the
`io.modelcontextprotocol/serverInfo` object in `_meta`. Discovery, component
lists and resource reads include `ttlMs=0` and `cacheScope="private"`.
The adapter sends a single JSON response and does not advertise subscriptions,
progress streams, completions or multi-round-trip interactions.

## Serialization Contract

`Dispatcher.jsonEncode` is a direct alias for `ba.json.encode`. FastMCP requires
a BAS runtime whose native encoder supports the metatable field
`__jsontype = "array"`, including nested empty tables.

`FastMCP.array(value)` accepts an optional table (default: a new empty table),
sets its metatable to a shared array metatable, and returns the same table.
This replaces any existing metatable. `FastMCP.isArray(value)` returns a boolean
indicating whether a table's metatable directly contains the exact string
marker `__jsontype = "array"`. Array markers are not payload fields.

```lua
-- Keep an empty result list as an array in the JSON response.
local data = { items = FastMCP.array() }
local json, err = Dispatcher.jsonEncode(data)
assert(json, err)
assert(json == '{"items":[]}')
```

Encoding follows the native contract: ordinary empty tables become `{}`;
marked empty tables become `[]`. A table with nonzero raw length becomes an
array of indexed values, ignoring other keys. Otherwise it becomes an object
with string or numeric keys. Unsupported values and recursive references
become JSON null; unsupported object-key types return an error. The marker
does not change nonempty-table encoding. `ba.json.null` encodes as JSON null.

`Dispatcher.jsonEncode(value)` requires a table and returns an encoded string
on success, or `nil, error` on an encoding failure. A non-table argument is an
API usage error and raises a Lua error. The dispatcher
translates encoding failures into JSON-RPC error `-32603`, and the HTTP adapter
returns a bounded HTTP 500 error response when response encoding fails.

Binary resource content supplied as `blob` is base64 encoded; `blobBase64` is
passed through. Incoming MCP bodies use `ba.json.decode`, with an adapter check
that rejects zero or multiple JSON documents in one HTTP request body.

## Tests

Build the deployments from the repository root and run the package tests.

```powershell
# Test both CMS editions with separate temporary databases and loopback listeners.
.\create-deploy.cmd
.\create-core-deploy.cmd
python tools/test-mcp.py
```

The local `tests/run.ps1` integration suite also exercises the CMS tools,
resources, prompts, trace buffer, direct transfers and persistence.

## Relationship to Python FastMCP

The shared ideas are one server-owned registry and first-class tools,
resources, templates, and prompts. Lua metadata and schemas are explicit.
For the Python project, see [FastMCP](https://gofastmcp.com/). For the protocol,
see the [Model Context Protocol](https://modelcontextprotocol.io/).
