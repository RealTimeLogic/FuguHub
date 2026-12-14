local db = appreq "db"
local contentpath = appreq "contentpath"

local M = {}

local function rowSize(row)
   local size = 0
   for key, value in pairs(row) do
      if type(key) == "string" then size = size + #key end
      if type(value) == "string" then size = size + #value end
   end
   return size
end

local function contentCache(app)
   local cache = app.readCache.contentRows
   if not cache then
      cache = {
         entries = {},
         count = 0,
         bytes = 0,
         maxEntries = tonumber(app.contentCacheMaxEntries) or 128,
         maxBytes = tonumber(app.contentCacheMaxBytes) or 4 * 1024 * 1024,
      }
      app.readCache.contentRows = cache
   end
   return cache
end

-- Oldest first. Reuse an entry on a hit instead of scanning all cached
-- paths on every eviction. Keep request-specific fields off the shared row.
local function unlink(cache, entry)
   if entry.prev then entry.prev.next = entry.next else cache.first = entry.next end
   if entry.next then entry.next.prev = entry.prev else cache.last = entry.prev end
end

local function append(cache, entry)
   entry.prev, entry.next = cache.last, nil
   if cache.last then cache.last.next = entry else cache.first = entry end
   cache.last = entry
end

local function cacheRow(cache, path, row)
   if cache.maxEntries < 1 or cache.maxBytes < 1 or cache.entries[path] then return end
   local size = rowSize(row)
   if size > cache.maxBytes then return end
   local entry = { path = path, row = row, size = size }
   cache.entries[path] = entry
   append(cache, entry)
   cache.count = cache.count + 1
   cache.bytes = cache.bytes + size
   while cache.count > cache.maxEntries or cache.bytes > cache.maxBytes do
      local oldest = cache.first
      unlink(cache, oldest)
      cache.entries[oldest.path] = nil
      cache.count = cache.count - 1
      cache.bytes = cache.bytes - oldest.size
   end
end

function M.byPath(app, path)
   local cache = contentCache(app)
   local entry = cache.entries[path]
   if entry then
      if entry ~= cache.last then
         unlink(cache, entry)
         append(cache, entry)
      end
      return contentpath.copy(entry.row)
   end

   local row = db.withRead(app, function(conn)
      local postPath = contentpath.postStoragePath(app, path)
      local found
      if postPath then
         found = db.one(conn, "SELECT * FROM content WHERE type='post' AND path=" ..
            db.quote(postPath) .. " AND status='published' LIMIT 1")
      end
      if not found then
         found = db.one(conn, "SELECT * FROM content WHERE type='page' AND path=" ..
            db.quote(path) .. " AND status='published' LIMIT 1")
      end
      if not found then
         found = db.one(conn, [[SELECT * FROM content WHERE type<>'post'
            AND type<>'page' AND path=]] .. db.quote(path) ..
            " AND status='published' LIMIT 1")
      end
      return found
   end)
   if not row then return nil end
   row = contentpath.decorate(app, row)
   -- Retain the original cache reference across the read. An invalidation
   -- while waiting on SQLite must not repopulate the new cache with old data.
   cacheRow(cache, path, row)
   return contentpath.copy(row)
end

function M.byId(app, id)
   id = tonumber(id)
   if not id then return nil end
   return db.withRead(app, function(conn)
      return contentpath.decorate(app,
         db.one(conn, "SELECT * FROM content WHERE id=" .. id .. " LIMIT 1"))
   end)
end

function M.redirectByPath(app, path)
   local cache = app.readCache
   local redirects = cache.redirects
   if not redirects then
      redirects = db.withRead(app, function(conn)
         local indexed = {}
         for _, row in ipairs(db.rows(conn, "SELECT * FROM redirects")) do
            indexed[row.from_path] = row
         end
         return indexed
      end)
      cache.redirects = redirects
   end
   return redirects[path]
end

function M.recentPosts(app, limit)
   limit = tonumber(limit) or 10
   return db.withRead(app, function(conn)
      local out = {}
      for _, row in ipairs(db.rows(conn,
         "SELECT * FROM content WHERE type='post' AND status='published' ORDER BY updated_at DESC LIMIT " ..
         limit)) do
         out[#out + 1] = contentpath.decorate(app, row)
      end
      return out
   end)
end

M.storagePath = contentpath.storagePath
M.publicPath = contentpath.publicPath
M.decorate = contentpath.decorate

return M
