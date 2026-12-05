local db = appreq "db"
local rw = require "rwfile"

local M = {}

local MODE_OPTION = "secret_storage_mode"
local PORTABLE = "portable"
local DEVICE = "device-bound"
local UNPROTECTED = "unprotected"
local IDENTITY_KEY = "makocms-identity"
local MCP_KEY = "FuguHub-MCP-Token"
local SMTP_KEY = "FuguHub-Large-File-Mailer-SMTP"

local validModes = {
   [PORTABLE] = true,
   [DEVICE] = true,
   [UNPROTECTED] = true
}

local function execute(conn, sql)
   local result, err = conn:execute(sql)
   if result == nil then error(tostring(err or "SQL execution failed"), 2) end
   if type(result) == "userdata" and result.close then result:close() end
   return result
end

local function one(conn, sql)
   local cursor, err = conn:execute(sql)
   if not cursor then error(tostring(err or "SQL query failed"), 2) end
   local row = cursor:fetch({}, "a")
   cursor:close()
   return row
end

local function tableExists(conn, name)
   return one(conn, "SELECT name FROM sqlite_master WHERE type='table' AND name=" ..
      db.quote(name)) ~= nil
end

local function hasStoredSecrets(app)
   return db.withRead(app, function(conn)
      if one(conn, "SELECT id FROM identity_credentials WHERE id=1") then
         return true
      end
      if one(conn, "SELECT value FROM options WHERE key='mcp_token_encrypted'") then
         return true
      end
      return tableExists(conn, "mailer_smtp_secret") and one(conn,
         "SELECT singleton FROM mailer_smtp_secret WHERE singleton=1") ~= nil
   end)
end

local function normalizeMode(value)
   if value == nil or value == "" then return nil end
   value = tostring(value):lower()
   if value == "device" or value == "device_bound" then value = DEVICE end
   if not validModes[value] then
      error("FuguHub secret storage must be portable, device-bound, or unprotected", 3)
   end
   return value
end

local function keyFileName(app)
   local name = tostring(app.dbName or "cms"):gsub("[^%w%._%-]", "_")
   return name .. ".secrets.key"
end

local function readPortableKey(app, create)
   local name = keyFileName(app)
   local encoded, readErr = rw.file(app.dataIo, name)
   if encoded then
      local version, data = encoded:match("^(v1):([^%s]+)$")
      local key = version and ba.b64decode(data) or nil
      if not key or #key ~= 32 then
         error("FuguHub portable secret key " .. name .. " is corrupt", 3)
      end
      return key, name
   end
   if app.dataIo:stat(name) then
      error("Cannot read FuguHub portable secret key " .. name .. ": " ..
         tostring(readErr or "empty file"), 3)
   end
   if not create then
      return nil, name
   end
   local key = ba.rndbs(32)
   local ok, writeErr = rw.file(app.dataIo, name,
      "v1:" .. ba.b64urlencode(key))
   if not ok then
      error("Cannot create FuguHub portable secret key " .. name .. ": " ..
         tostring(writeErr or "write failed"), 3)
   end
   return key, name
end

local function derivedKey(master, purpose)
   return ba.crypto.PBKDF2("sha256", master,
      "FuguHub secret:" .. purpose, 100, 32)
end

local function seal(prefix, key, value)
   local iv = ba.rndbs(12)
   local cipher, tag = ba.crypto.symmetric("GCM", key, iv):encrypt(value)
   return table.concat({
      prefix, ba.b64urlencode(iv), ba.b64urlencode(tag), ba.b64urlencode(cipher)
   }, ":")
end

local function openSealed(prefix, key, encoded)
   local version, ivText, tagText, cipherText =
      tostring(encoded or ""):match("^([^:]+):([^:]+):([^:]+):([^:]+)$")
   if version ~= prefix then return nil, "secret has an unsupported format" end
   local iv = ba.b64decode(ivText)
   local tag = ba.b64decode(tagText)
   local cipher = ba.b64decode(cipherText)
   if not iv or #iv ~= 12 or not tag or not cipher then
      return nil, "secret is corrupt"
   end
   local value = ba.crypto.symmetric("GCM", key, iv):decrypt(cipher, tag)
   if value == nil then return nil, "secret cannot be decrypted" end
   return value
end

local function portableJsonUser(store, purpose)
   local auth = ba.create.jsonuser()
   local records = {}
   local wrapper = {}

   local function install(nextRecords)
      if type(nextRecords) ~= "table" then return nil, "Data corrupt" end
      local ok, err = auth:set(nextRecords)
      if not ok then return nil, err end
      records = nextRecords
      return true
   end

   function wrapper.users()
      local users = {}
      for username in pairs(records) do users[#users + 1] = username end
      return users
   end

   function wrapper.setuser(username, user)
      if user then
         if type(user) == "string" then user = { pwd = user, roles = {} } end
         records[username] = user
      else
         records[username] = nil
      end
      local ok, err = install(records)
      if not ok then error(err, 2) end
      local json, jsonErr = ba.json.encode(records)
      if not json then error(tostring(jsonErr or "Cannot encode user database"), 2) end
      return store.encrypt(purpose, json)
   end

   function wrapper.setdb(encoded)
      local json, decryptErr = store.decrypt(purpose, encoded)
      if not json then return nil, decryptErr end
      local ok, decoded = pcall(ba.json.decode, json)
      if not ok or type(decoded) ~= "table" then return nil, "Data corrupt" end
      return install(decoded)
   end

   function wrapper.getauth()
      return auth
   end

   return wrapper
end

local function createStore(app, mode, createPortableKey)
   local store = { mode = mode }
   local portableKey
   if mode == PORTABLE then
      portableKey, store.keyFile = readPortableKey(app, createPortableKey)
      if not portableKey then
         error("FuguHub portable secret key " .. store.keyFile ..
            " is missing. Copy the key file with the SQLite database.", 3)
      end
   end

   function store.encrypt(purpose, value)
      value = tostring(value or "")
      if mode == PORTABLE then
         return seal("p1", derivedKey(portableKey, purpose), value)
      elseif mode == DEVICE then
         local unique = ba.tpm.uniquekey(purpose, 32)
         local key = ba.crypto.hash"sha256"(unique)(true)
         return seal("v1", key, value)
      end
      return "u1:" .. ba.b64urlencode(value)
   end

   function store.decrypt(purpose, encoded)
      if mode == PORTABLE then
         return openSealed("p1", derivedKey(portableKey, purpose), encoded)
      elseif mode == DEVICE then
         local unique = ba.tpm.uniquekey(purpose, 32)
         local key = ba.crypto.hash"sha256"(unique)(true)
         return openSealed("v1", key, encoded)
      end
      local version, data = tostring(encoded or ""):match("^(u1):(.+)$")
      if version ~= "u1" then return nil, "secret has an unsupported format" end
      local value = ba.b64decode(data)
      if value == nil then return nil, "secret is corrupt" end
      return value
   end

   function store.jsonuser(purpose)
      if mode == DEVICE then return ba.tpm.jsonuser(purpose, false) end
      return portableJsonUser(store, purpose)
   end

   return store
end

local function roles(conn, username)
   local cursor, err = conn:execute(
      "SELECT role_name FROM identity_user_roles WHERE username=" ..
      db.quote(username) .. " ORDER BY role_name")
   if not cursor then error(tostring(err or "Role query failed"), 2) end
   local result = {}
   while true do
      local row = cursor:fetch({}, "a")
      if not row then break end
      result[#result + 1] = row.role_name
   end
   cursor:close()
   return result
end

local function migrateIdentity(conn, source, target)
   local row = one(conn,
      "SELECT encrypted_base64 FROM identity_credentials WHERE id=1")
   if not row then return nil end
   local sourceUsers = source.jsonuser(IDENTITY_KEY)
   local ok, err = sourceUsers.setdb(ba.b64decode(row.encrypted_base64))
   if not ok then error("Cannot decrypt existing FuguHub users: " .. tostring(err), 2) end
   local targetUsers = target.jsonuser(IDENTITY_KEY)
   local encrypted
   for _, username in ipairs(sourceUsers.users()) do
      local profile = one(conn,
         "SELECT disabled,max_users,recycle,inactive FROM identity_profiles WHERE username=" ..
         db.quote(username))
      if not profile then
         error("Cannot migrate credentials without a profile for " .. username, 2)
      end
      encrypted = targetUsers.setuser(username, {
         pwd = sourceUsers.getauth():getpwd(username),
         roles = tonumber(profile.disabled) == 1 and {} or roles(conn, username),
         maxUsers = tonumber(profile.max_users) or 3,
         recycle = tonumber(profile.recycle) == 1,
         inactive = tonumber(profile.inactive) or 1200
      })
   end
   return encrypted and ba.b64encode(encrypted) or nil
end

local function migrate(app, currentMode, targetMode)
   local storedSecrets = hasStoredSecrets(app)
   local source = createStore(app, currentMode,
      currentMode == PORTABLE and not storedSecrets)
   local target = createStore(app, targetMode, targetMode == PORTABLE)
   app.db.writeSync(function(conn)
      local identity = migrateIdentity(conn, source, target)
      local mcp = one(conn, "SELECT value FROM options WHERE key='mcp_token_encrypted'")
      local mcpToken
      if mcp then
         mcpToken = assert(source.decrypt(MCP_KEY, mcp.value))
      end
      local smtp
      if tableExists(conn, "mailer_smtp_secret") then
         smtp = one(conn,
            "SELECT encrypted_password FROM mailer_smtp_secret WHERE singleton=1")
      end
      local smtpPassword
      if smtp then
         smtpPassword = assert(source.decrypt(SMTP_KEY, smtp.encrypted_password))
      end

      if identity then
         execute(conn, "UPDATE identity_credentials SET encrypted_base64=" ..
            db.quote(identity) .. " WHERE id=1")
      end
      if mcpToken then
         execute(conn, "UPDATE options SET value=" ..
            db.quote(target.encrypt(MCP_KEY, mcpToken)) ..
            " WHERE key='mcp_token_encrypted'")
      end
      if smtpPassword then
         execute(conn, "UPDATE mailer_smtp_secret SET encrypted_password=" ..
            db.quote(target.encrypt(SMTP_KEY, smtpPassword)) ..
            " WHERE singleton=1")
      end
      execute(conn, "INSERT OR REPLACE INTO options(key,value) VALUES(" ..
         db.quote(MODE_OPTION) .. "," .. db.quote(targetMode) .. ")")
   end)
   trace("Migrated FuguHub secret storage from", currentMode, "to", targetMode)
   return target
end

function M.configure(app, opts)
   opts = opts or {}
   local row = db.readOne(app,
      "SELECT value FROM options WHERE key=" .. db.quote(MODE_OPTION))
   local requested = normalizeMode(opts.mode)
   local current = row and normalizeMode(row.value) or
      (opts.created and (requested or PORTABLE) or DEVICE)
   local target = requested or current

   local store
   if target ~= current then
      store = migrate(app, current, target)
   else
      store = createStore(app, target,
         target == PORTABLE and (opts.created or not hasStoredSecrets(app)))
      if not row then
         db.withWrite(app, function(conn)
            execute(conn, "INSERT OR REPLACE INTO options(key,value) VALUES(" ..
               db.quote(MODE_OPTION) .. "," .. db.quote(target) .. ")")
         end)
      end
   end
   app.secretStore = store
   app.secretStorageMode = target
   if target == UNPROTECTED then
      trace("WARNING: FuguHub secret storage is unprotected")
   end
   return store
end

M.PORTABLE = PORTABLE
M.DEVICE = DEVICE
M.UNPROTECTED = UNPROTECTED
M.MODE_OPTION = MODE_OPTION

return M
