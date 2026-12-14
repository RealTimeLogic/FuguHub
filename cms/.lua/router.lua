local content = appreq "content"
local menus = appreq "menus"
local renderer = appreq "renderer"
local settings = appreq "settings"
local terms = appreq "terms"
local loadModule = appreq

local M = {}

local function acceptsDeflate(_ENV)
   local ae = _ENV.request:header("Accept-Encoding")
   if not ae then return false end
   for token in ae:gmatch("[^,]+") do
      local name = token:match("^%s*([^;%s]+)")
      if name and name:lower() == "deflate" then
         local q = token:match("[;%s][qQ]%s*=%s*([^;%s]+)")
         return not q or (tonumber(q) or 0) > 0
      end
   end
   return false
end

local function variantHeaders(app, policy)
   return {
      ["Vary"] = settings.isHtmxEnabled(app) and
         "Accept-Encoding, HX-Request, HX-History-Restore-Request" or "Accept-Encoding",
      ["Cache-Control"] = policy
   }
end

local function normalizedCachePolicy(row)
   local policy = row.cache_policy or "default"
   if policy == "revalidate" or policy == "no-cache" or policy == "no-store" then
      return policy
   end
   return row.render_mode == "html" and "revalidate" or "no-cache"
end

local function isHtmxFragmentRequest(_ENV, htmxEnabled)
   return htmxEnabled and _ENV.request:header("hx-request") == "true" and
      _ENV.request:header("hx-history-restore-request") ~= "true"
end

local function etagMatches(header, etag)
   if not header then return false end
   -- GET and HEAD use weak comparison against complete entity tags.
   if header == "*" or header == etag then return true end
   local strong = etag:sub(3)
   for token in header:gmatch("[^,]+") do
      local tag = token:match('^%s*(.-)%s*$')
      if tag == etag or tag == strong then return true end
   end
   return false
end

local function setResponseHeaders(response, headers)
   for name, value in pairs(headers) do response:setheader(name, value) end
end

local function applyContentCachePolicy(_ENV, app, row, statusCode)
   local policy = normalizedCachePolicy(row)
   local headers = variantHeaders(app, policy == "revalidate" and
      "private, max-age=0, must-revalidate" or policy)
   local updated = policy == "revalidate" and tonumber(row.updated_at)
   if updated and not statusCode then
      local variant = isHtmxFragmentRequest(_ENV, settings.isHtmxEnabled(app)) and "fragment" or "full"
      headers.ETag = 'W/"cms-' .. row.id .. "-" .. updated .. "-" ..
         app.presentationRevision .. "-" .. variant .. '"'
   end
   if headers.ETag and etagMatches(request:header("If-None-Match"), headers.ETag) then
      local method = request:method()
      if method == "GET" or method == "HEAD" then
         setResponseHeaders(response, headers)
         response:setstatus(304)
         return true
      end
   end
   return false, headers
end

local function renderWithOptionalCompression(_ENV, app, templateName, model)
   if not response:initial() then return false end
   local compressed = acceptsDeflate(_ENV) and response:setresponse()
   setResponseHeaders(response, model.responseHeaders)
   response:setcontenttype("text/html; charset=utf-8")
   local ok, err = renderer.renderTemplate(_ENV, app, templateName, model)
   if not ok then
      if compressed then compressed:abort() end
      if not response:committed() then
         response:reset()
         response:senderror(500, err or "CMS rendering failed")
      end
   elseif compressed then
      setResponseHeaders(response, model.responseHeaders)
      response:setcontenttype("text/html; charset=utf-8")
      compressed:finalize(true)
   end
   return true
end

local function accessContext(_ENV, route, row)
   local handled = false
   local request = _ENV.request
   local ctx = {
      event = "access",
      path = row and row.path or request:uri(),
      uri = request:uri(),
      method = request:method(),
      route = route,
      content = row,
      isHtmx = request:header("hx-request") and true or false,
   }
   function ctx:handle()
      handled = true
   end
   function ctx:isHandled()
      return handled
   end
   function ctx:isAdmin()
      return false
   end
   function ctx:isStatic()
      return false
   end
   function ctx:isCmsRoute()
      return true
   end
   return ctx
end

local function emitAccess(_ENV, app, route, row)
   if not app.cms or type(app.cms.emit) ~= "function" then
      return false
   end
   local ctx = accessContext(_ENV, route, row)
   app.cms:emit("access", _ENV, ctx)
   return ctx:isHandled() or _ENV.response:committed()
end

local function modelBase(_ENV, app, pageState)
   local htmxEnabled = settings.isHtmxEnabled(app)
   return {
      site = {
         title = "FuguHub",
         htmxEnabled = htmxEnabled,
         baseUri = app.baseUri or "/",
      },
      url = app.url,
      pathFromUri = app.pathFromUri,
      menu = menus.tree(app, "primary"),
      themeAssetVersion = app.theme and app.theme.assetVersion or app.runtimeId,
      pageState = pageState or {},
      htmxEnabled = htmxEnabled,
      smqEnabled = htmxEnabled and settings.isSmqEnabled(app),
      smqEndpoint = app.url("/SMQ/"),
      htmxFragment = isHtmxFragmentRequest(_ENV, htmxEnabled),
   }
end

local function renderContentRow(_ENV, app, row, responseHeaders, templateName)
   local pageState = app.pageTable and app.pageTable("content", row.id or row.path or _ENV.request:uri()) or {}
   local model = modelBase(_ENV, app, pageState)
   local categories = row.type == "post" and
      terms.forContent(app, row.id, "category") or {}
   row.categories = categories
   model.content = row
   model.categories = categories
   model.responseHeaders = responseHeaders
   model.renderBody = function()
      renderer.renderBody(_ENV, app, row, model.pageState)
   end

   local template = templateName or (row.type == "post" and "post" or "page")
   return renderWithOptionalCompression(_ENV, app, template, model)
end

local function categorySlugForPath(blogBasePath, path)
   local prefix = blogBasePath .. "category/"
   if path:sub(1, #prefix) ~= prefix then return nil end
   local slug = path:sub(#prefix + 1):gsub("/$", "")
   if slug == "" or slug:find("/", 1, true) then return nil end
   return slug
end

local function renderArchive(_ENV, app, path, title, posts, category)
   local headers = variantHeaders(app, "no-cache")
   setResponseHeaders(_ENV.response, headers)
   local route = category and "category" or "archive"
   local archiveRow = {
      type = "archive",
      archive_type = category and "category" or "blog",
      title = title,
      path = path,
      meta_description = category and category.description or "",
      head_html = "",
   }
   if emitAccess(_ENV, app, route, archiveRow) then
      return true
   end
   local model = modelBase(_ENV, app,
      app.pageTable and app.pageTable("route", path) or {})
   model.responseHeaders = headers
   model.content = archiveRow
   model.posts = posts
   model.category = category
   local template = category and app.theme.hasTemplate and
      app.theme.hasTemplate("taxonomy") and "taxonomy" or "archive"
   return renderWithOptionalCompression(_ENV, app, template, model)
end

function M.renderContentPath(_ENV, app, path, routeName, statusCode)
   local redir = routeName ~= "content" and content.redirectByPath(app, path)
   if redir then
      _ENV.response:sendredirect(app.url(redir.to_path),
         tonumber(redir.status_code) == 301)
      return true
   end
   local row = content.byPath(app, path)
   if not row then
      return false
   end
   if emitAccess(_ENV, app, routeName or "content", row) then
      return true
   end
   local handled, headers = applyContentCachePolicy(_ENV, app, row, statusCode)
   if handled then
      return true
   end
   if statusCode then
      _ENV.response:setstatus(statusCode)
   end
   local template = routeName == "not-found" and "not-found" or nil
   return renderContentRow(_ENV, app, row, headers, template)
end

function M.new(app)
   return function(_ENV, relpath)
      if response:committed() then return end

      response:setheader("x-content-type-options", "nosniff")

      local request = _ENV.request
      local uri = request:uri()
      local path = app.pathFromUri and app.pathFromUri(uri) or uri:gsub("[?#].*$", "")

      local previewId = tonumber(request:data"cms-preview")
      if previewId then
         local admin = loadModule "admin"
         if not admin.isAdmin(_ENV, app) then
            response:senderror(403, "Admin access required")
            return true
         end
         local row = content.byId(app, previewId)
         if not row then
            response:senderror(404, "Preview content not found")
            return true
         end
         if row.path ~= path then
            response:sendredirect(app.url(row.path .. "?cms-preview=" .. previewId))
            return true
         end
         local headers = variantHeaders(app, "no-store")
         setResponseHeaders(response, headers)
         if emitAccess(_ENV, app, "preview", row) then
            return true
         end
         return renderContentRow(_ENV, app, row, headers)
      end

      local redir = content.redirectByPath(app, path)
      if redir then
         response:sendredirect(app.url(redir.to_path), tonumber(redir.status_code) == 301)
         return true
      end

      local blogBasePath = settings.blogBasePath(app)
      if path == blogBasePath then
         return renderArchive(_ENV, app, path, "Blog", content.recentPosts(app, 10))
      end

      local categorySlug = categorySlugForPath(blogBasePath, path)
      if categorySlug then
         local posts, category = terms.categoryArchive(app, categorySlug)
         if posts then
            return renderArchive(_ENV, app, path, category.name, posts, category)
         end
      end

      return M.renderContentPath(_ENV, app, path, "content")
   end
end

return M
