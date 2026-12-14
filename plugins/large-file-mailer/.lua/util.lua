local db = app.appreq "db"
local trim = (app.appreq "validation").trim
local quote, execute = db.quote, db.execute
local rows, one, sqlRow = db.readRows, db.readOne, db.one

local function integer(value, minimum, maximum, label)
   value = tonumber(value)
   if not value or value % 1 ~= 0 or value < minimum or value > maximum then
      error(label .. " must be an integer from " .. minimum .. " to " .. maximum, 3)
   end
   return value
end

local function insertId(conn)
   return tonumber(sqlRow(conn, "SELECT last_insert_rowid() AS id").id)
end

local function emailAddress(value)
   value = trim(value)
   if #value > 254 or not value:match("^[^%s@]+@[^%s@]+%.[^%s@]+$") then
      error("Invalid recipient email address", 3)
   end
   return value
end

local function mailboxAddress(value, field, optional)
   value = trim(value)
   field = field or "email address"
   if value == "" and optional then return "" end
   if value == "" or #value > 320 or value:find("[\r\n]") then
      error("Invalid " .. field, 3)
   end
   local display, address = value:match("^([^<>]*)<([^<>]+)>$")
   if not address then
      if value:find("[<>]") then error("Invalid " .. field, 3) end
      address = value
   end
   address = trim(address)
   if #address > 254 or not address:match("^[^%s@]+@[^%s@]+%.[^%s@]+$") then
      error("Invalid " .. field, 3)
   end
   display = trim(display)
   return display ~= "" and (display .. " <" .. address .. ">") or address
end

return {
   trim = trim,
   quote = quote,
   execute = execute,
   integer = integer,
   rows = rows,
   one = one,
   sqlRow = sqlRow,
   insertId = insertId,
   emailAddress = emailAddress,
   mailboxAddress = mailboxAddress,
}
