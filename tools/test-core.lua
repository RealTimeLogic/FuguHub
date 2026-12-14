-- Run from the repository root with mako tools/test-core.lua.
package.path = "cms/.lua/?.lua;plugins/large-file-mailer/.lua/?.lua;" .. package.path
appreq = require

local zip = appreq "zip_writer"
assert(zip._crc32("123456789") == 0xcbf43926)
local entries = { { path = "caf\195\169.txt", content = "sample" } }
local data = assert(zip.encode(entries))
assert(string.unpack("<I2", data, 7) == 0x800)
assert(not zip.encode { { path = "a//b" } })
local ok, err = zip.write(entries, function() return nil, "disk full" end)
assert(not ok and err:find("disk full", 1, true))

-- A consumed ticket must release its file on both read and write failures.
local transfer = appreq "mcpfiles"
local function noop() end
local ticket = { tempPath = "snapshot", contentType = "application/zip", size = 3 }
local response = { setstatus = noop, setcontenttype = noop, setheader = noop }
local function download(read, write, expectedError)
   local closed, removed = false, false
   local file = { read = read, close = function() closed = true end }
   local io = {
      open = function() return file end,
      remove = function(_, path) removed = closed and path == ticket.tempPath end
   }
   response.write = write
   local ok, err = pcall(transfer.download, io, response, ticket)
   assert(removed)
   if expectedError then assert(not ok and err:find(expectedError, 1, true))
   else assert(ok, err) end
end
local function chunk() return "abc" end
download(chunk, noop)
download(noop, noop, "Truncated download")
download(function() return nil, "read failed" end, noop, "read failed")
download(chunk, function() error("disconnected") end, "disconnected")

-- Failed uploads must not leave partial files available for installation.
local function checkUpload(length, closeResult, expectedError)
   local removed = false
   local io = {
      open = function()
         return {
            write = function() return true end,
            close = function() return closeResult, "disk full" end
         }
      end,
      remove = function() removed = true end
   }
   local request = {
      header = function() return tostring(length) end,
      rawrdr = function() return ("abc"):gmatch(".") end
   }
   local info, err = transfer.saveRequest(io, request, 4)
   if expectedError then
      assert(not info and removed and err:find(expectedError, 1, true))
   else
      assert(info and info.size == 3 and #info.sha256 == 64 and not removed)
   end
end
checkUpload(3, true)
checkUpload(4, true, "Incomplete upload")
checkUpload(3, nil, "disk full")

local parse = require "eml/EmailMessage"
assert(not parse("invalid-eml"))
assert(not parse("no colon\r\n\r\nbody"))
assert(not parse("Subject: no separator\r\nbody"))
assert(parse("Subject: Folded\r\n value\r\n\r\nbody").subject == "Folded value")
assert(parse("Subject: No type\n\nbody").txtbody == "body")

local csrf = appreq "csrf"
local session = {}
local env = { request = { session = function() return session end } }
assert(not csrf.validate(env, {}))
local token = csrf.token(env)
assert(csrf.validate(env, { _csrf = token }))
assert(not csrf.validate(env, { _csrf = token .. "x" }))

-- Exercise the row cache with deterministic reads and a tiny capacity.
local db, content = appreq "db", appreq "content"
local site = { readCache = {}, settings = { blogBasePath = "/blog/" }, contentCacheMaxEntries = 2 }
local reads, current = 0
function db.withRead(_, fn) return fn({}) end
function db.one()
   reads = reads + 1
   return { type = "page", path = current, title = "original" }
end
local function get(path)
   current = path
   return content.byPath(site, path)
end
get("/a/").title = "request only"
get("/b/")
assert(get("/a/").title == "original" and reads == 2)
get("/c/")
get("/a/")
assert(reads == 3)
get("/b/")
assert(reads == 4 and site.readCache.contentRows.count == 2)
site.readCache = {}
site.contentCacheMaxBytes = 1
get("/a/")
assert(site.readCache.contentRows.count == 0)
print("PASS ZIP, transfer cleanup, EML, CSRF and content cache")
