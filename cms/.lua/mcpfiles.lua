-- File and HTTP operations shared by content, asset and theme transfers.
local M = {}

function M.ticketId()
   return ba.b64urlencode(ba.rndbs(24))
end

function M.jsonResponse(response, status, value)
   local encoded = ba.json.encode(value)
   response:setstatus(status)
   response:setcontenttype("application/json; charset=utf-8")
   response:setheader("Cache-Control", "no-store")
   response:setheader("Content-Length", tostring(#encoded))
   response:send(encoded)
end

function M.readFile(io, path, maxBytes, mode)
   local file, err = io:open(path, "rb")
   if not file then return nil, tostring(err) end
   local chunks, size = {}, 0
   local hash = mode and ba.crypto.hash"sha256"
   while true do
      local chunk, readErr = file:read(16384)
      if chunk and #chunk > 0 then
         size = size + #chunk
         if size > maxBytes then file:close() return nil, "File exceeds size limit" end
         if hash then hash(chunk) end
         if mode ~= "digest" then chunks[#chunks + 1] = chunk end
      elseif readErr then
         file:close()
         return nil, tostring(readErr)
      else
         break
      end
   end
   file:close()
   local digest = hash and hash(true, "hex")
   if mode == "digest" then return digest, size end
   return table.concat(chunks), nil, digest, size
end

function M.fileDigest(io, path, maxBytes)
   return M.readFile(io, path, maxBytes, "digest")
end

-- A temporary file is published to the caller only after the final close.
local function stage(dataIo, path, maxBytes, produce, declared)
   local output, err = dataIo:open(path, "wb")
   if not output then return nil, tostring(err) end
   local size, hash = 0, ba.crypto.hash"sha256"
   local ok, failure = pcall(produce, function(chunk)
      size = size + #chunk
      if size > maxBytes then error("File exceeds size limit", 0) end
      hash(chunk)
      assert(output:write(chunk))
   end)
   local closed, closeErr = output:close()
   if ok and declared and declared ~= size then ok, failure = false, "Incomplete upload" end
   if not ok or not closed then
      dataIo:remove(path)
      return nil, tostring(failure or closeErr or "File close failed")
   end
   return { path = path, size = size, sha256 = hash(true, "hex") }
end

function M.snapshot(dataIo, sourceIo, path, prefix, maxBytes)
   local source, err = sourceIo:open(path, "rb")
   if not source then return nil, tostring(err) end
   local info, failure = stage(dataIo, prefix .. M.ticketId(), maxBytes, function(write)
      while true do
         local chunk, readErr = source:read(16384)
         if chunk and #chunk > 0 then write(chunk)
         elseif readErr then error(readErr)
         else break end
      end
   end)
   source:close()
   if info then info.tempPath, info.path = info.path, nil end
   return info, failure
end

function M.saveRequest(dataIo, request, maxBytes)
   local declared = tonumber(request:header("Content-Length") or "")
   if declared and declared > maxBytes then return nil, "Upload exceeds size limit" end
   return stage(dataIo, "FuguHub-upload-" .. M.ticketId(), maxBytes, function(write)
      local received = false
      for chunk in request:rawrdr() do
         if #chunk > 0 then write(chunk) received = true end
      end
      assert(received, "Upload body is empty")
   end, declared)
end

-- All tickets are single-use. Release the snapshot even on disconnect.
function M.download(dataIo, response, ticket, filename)
   local path = ticket.tempPath
   local file, err = dataIo:open(path, "rb")
   if not file then
      dataIo:remove(path)
      return M.jsonResponse(response, 500, { ok = false, error = tostring(err) })
   end
   local ok, failure = pcall(function()
      response:setstatus(200)
      response:setcontenttype(ticket.contentType)
      response:setheader("Cache-Control", "no-store")
      response:setheader("Content-Length", tostring(ticket.size))
      response:setheader("X-FuguHub-SHA256", ticket.sha256)
      if filename then
         response:setheader("Content-Disposition", 'attachment; filename="' .. filename .. '"')
      end
      local remaining = ticket.size
      while remaining > 0 do
         local chunk, readErr = file:read(math.min(16384, remaining))
         if not chunk or #chunk == 0 then error(readErr or "Truncated download") end
         local wrote, writeErr = response:write(chunk)
         if wrote == false or (not wrote and writeErr) then error(writeErr or "Download failed") end
         remaining = remaining - #chunk
      end
   end)
   file:close()
   dataIo:remove(path)
   if not ok then error(failure, 2) end
end

return M
