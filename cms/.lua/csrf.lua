local http = appreq "cmshttp"

local M = {}
local TOKEN_KEY = "fuguhubCsrfToken"

local function randomToken()
   return (ba.rndbs(32):gsub(".", function(ch)
      return string.format("%02x", string.byte(ch))
   end))
end

local secureEqual = (appreq "validation").secureEqual

function M.token(_ENV)
   local session = _ENV.request:session(true)
   if not session[TOKEN_KEY] then
      session[TOKEN_KEY] = randomToken()
   end
   return session[TOKEN_KEY]
end

function M.field(_ENV)
   _ENV.response:write("<input type='hidden' name='_csrf' value='",
      http.htmlAttr(M.token(_ENV)), "'>")
end

function M.validate(_ENV, data)
   local session = _ENV.request:session()
   return session and secureEqual(session[TOKEN_KEY], data and data._csrf)
end

return M
