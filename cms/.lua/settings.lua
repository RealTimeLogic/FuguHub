local db = appreq "db"

local M = {}

local function normalizePath(path, default)
   path = tostring(path or ""):gsub("^%s+", ""):gsub("%s+$", "")
   if path == "" then path = default or "/" end
   path = path:gsub("[?#].*$", "")
   if path:sub(1, 1) ~= "/" then path = "/" .. path end
   if path:sub(-1) ~= "/" then path = path .. "/" end
   return path
end

local function rebasePostReferences(conn, oldBasePath, newBasePath)
   if oldBasePath == newBasePath then return end
   -- Stored paths start with '/'. Update each row once, even if a new URL
   -- is also the old URL of another post. A linked post takes precedence.
   local old = db.quote(oldBasePath:sub(1, -2))
   local new = db.quote(newBasePath:sub(1, -2))
   local oldUrls = "(SELECT " .. old .. "||path FROM content WHERE type='post')"
   local start = "length(" .. old .. ")+1"
   db.execute(conn, string.format([[UPDATE menu_items SET url=%s||COALESCE(
      (SELECT path FROM content WHERE id=menu_items.content_id AND type='post'),
      substr(url,%s)) WHERE content_id IN (SELECT id FROM content WHERE type='post')
      OR url IN %s]], new, start, oldUrls))
   db.execute(conn, string.format([[UPDATE redirects SET to_path=%s||substr(to_path,%s)
      WHERE to_path IN %s]], new, start, oldUrls))
end

M.normalizePath = normalizePath

function M.load(app)
   local values = {}
   for _, row in ipairs(db.readRows(app, [[SELECT key,value FROM options WHERE key IN
      ('htmx_enabled','smq_enabled','blog_base_path','not_found_enabled','not_found_path')]])) do
      values[row.key] = row.value
   end
   local settings = app.settings or {}
   settings.htmxEnabled = values.htmx_enabled == "1"
   settings.smqEnabled = settings.htmxEnabled and values.smq_enabled == "1"
   settings.blogBasePath = normalizePath(values.blog_base_path, "/blog/")
   settings.notFoundEnabled = values.not_found_enabled == "1"
   settings.notFoundPath = normalizePath(values.not_found_path, "/404/")
   app.settings = settings
   return app.settings
end

function M.isHtmxEnabled(app)
   if not app.settings or app.settings.htmxEnabled == nil then
      M.load(app)
   end
   return app.settings.htmxEnabled == true
end

function M.isSmqEnabled(app)
   if not app.settings or app.settings.smqEnabled == nil then
      M.load(app)
   end
   return app.settings.htmxEnabled == true and app.settings.smqEnabled == true
end

function M.blogBasePath(app)
   if not app.settings or not app.settings.blogBasePath then
      M.load(app)
   end
   return app.settings.blogBasePath or "/blog/"
end

function M.isNotFoundEnabled(app)
   if not app.settings or app.settings.notFoundEnabled == nil then
      M.load(app)
   end
   return app.settings.notFoundEnabled == true
end

function M.notFoundPath(app)
   if not app.settings or not app.settings.notFoundPath then
      M.load(app)
   end
   return app.settings.notFoundPath or "/404/"
end

function M.setHtmxEnabled(app, enabled)
   return M.update(app, { htmxEnabled = enabled }).htmxEnabled
end

function M.setSmqEnabled(app, enabled)
   return M.update(app, { smqEnabled = enabled }).smqEnabled
end

function M.setBlogBasePath(app, path)
   return M.update(app, { blogBasePath = path }).blogBasePath
end

function M.setNotFound(app, enabled, path)
   return M.update(app, {
      notFoundEnabled = enabled,
      notFoundPath = path
   }).notFoundPath
end

function M.update(app, values)
   values = values or {}
   local oldBlogBasePath = M.blogBasePath(app)
   local htmxEnabled = values.htmxEnabled
   if htmxEnabled == nil then htmxEnabled = M.isHtmxEnabled(app) end
   local smqEnabled = values.smqEnabled
   if smqEnabled == nil then smqEnabled = M.isSmqEnabled(app) end
   smqEnabled = htmxEnabled == true and smqEnabled == true
   local blogBasePath = normalizePath(values.blogBasePath, oldBlogBasePath)
   local notFoundEnabled = values.notFoundEnabled
   if notFoundEnabled == nil then notFoundEnabled = M.isNotFoundEnabled(app) end
   local notFoundPath = normalizePath(values.notFoundPath, M.notFoundPath(app))
   db.withWrite(app, function(conn)
      rebasePostReferences(conn, oldBlogBasePath, blogBasePath)
      db.execute(conn, string.format([[INSERT OR REPLACE INTO options(key,value) VALUES
         ('htmx_enabled','%d'),('smq_enabled','%d'),('blog_base_path',%s),
         ('not_found_enabled','%d'),('not_found_path',%s)]],
         htmxEnabled and 1 or 0, smqEnabled and 1 or 0, db.quote(blogBasePath),
         notFoundEnabled and 1 or 0, db.quote(notFoundPath)))
   end)
   app.settings = {
      htmxEnabled = htmxEnabled == true,
      smqEnabled = smqEnabled,
      blogBasePath = blogBasePath,
      notFoundEnabled = notFoundEnabled == true,
      notFoundPath = notFoundPath
   }
   return app.settings
end

function M.updateWithRuntime(app, values, applyRuntime)
   local previous = {
      htmxEnabled = M.isHtmxEnabled(app),
      smqEnabled = M.isSmqEnabled(app),
      blogBasePath = M.blogBasePath(app),
      notFoundEnabled = M.isNotFoundEnabled(app),
      notFoundPath = M.notFoundPath(app)
   }
   local ok, updated = pcall(M.update, app, values)
   if not ok then
      return nil, tostring(updated), { committed = false, rolledBack = false }
   end
   local runtimeOk, runtimeErr = pcall(applyRuntime, updated)
   if runtimeOk then return updated end

   local rollbackOk, rollbackErr = pcall(function()
      M.update(app, previous)
      applyRuntime(previous)
   end)
   if rollbackOk then
      return nil, tostring(runtimeErr), {
         committed = false,
         rolledBack = true
      }
   end
   return nil, tostring(runtimeErr), {
      committed = true,
      rolledBack = false,
      rollbackError = tostring(rollbackErr)
   }
end

return M
