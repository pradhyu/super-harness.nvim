local bit = require("bit")
local uv = vim.uv or vim.loop

local M = {}

local WS_GUID = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"

-- =============================================================================
-- Pure LuaJIT SHA-1 & Base64 (RFC 6455 Sec-WebSocket-Accept)
-- =============================================================================

local function sha1_raw(msg)
  local len = #msg
  local bit_len_hi = math.floor(len / 0x20000000)
  local bit_len_lo = (len * 8) % 0x100000000

  local pad_len = (55 - len) % 64
  local padded = msg
    .. "\128"
    .. string.rep("\0", pad_len)
    .. string.char(
      bit.band(bit.rshift(bit_len_hi, 24), 0xff),
      bit.band(bit.rshift(bit_len_hi, 16), 0xff),
      bit.band(bit.rshift(bit_len_hi, 8), 0xff),
      bit.band(bit_len_hi, 0xff),
      bit.band(bit.rshift(bit_len_lo, 24), 0xff),
      bit.band(bit.rshift(bit_len_lo, 16), 0xff),
      bit.band(bit.rshift(bit_len_lo, 8), 0xff),
      bit.band(bit_len_lo, 0xff)
    )

  local h0 = 0x67452301
  local h1 = 0xEFCDAB89
  local h2 = 0x98BADCFE
  local h3 = 0x10325476
  local h4 = 0xC3D2E1F0

  local w = {}
  for chunk = 1, #padded, 64 do
    for i = 0, 15 do
      local o = chunk + i * 4
      local b1, b2, b3, b4 = padded:byte(o, o + 3)
      w[i] = bit.bor(bit.lshift(b1, 24), bit.lshift(b2, 16), bit.lshift(b3, 8), b4)
    end
    for i = 16, 79 do
      w[i] = bit.rol(bit.bxor(w[i - 3], w[i - 8], w[i - 14], w[i - 16]), 1)
    end

    local a, b, c, d, e = h0, h1, h2, h3, h4
    for i = 0, 79 do
      local f, k
      if i < 20 then
        f = bit.bor(bit.band(b, c), bit.band(bit.bnot(b), d))
        k = 0x5A827999
      elseif i < 40 then
        f = bit.bxor(b, c, d)
        k = 0x6ED9EBA1
      elseif i < 60 then
        f = bit.bor(bit.band(b, c), bit.band(b, d), bit.band(c, d))
        k = 0x8F1BBCDC
      else
        f = bit.bxor(b, c, d)
        k = 0xCA62C1D6
      end
      local temp = bit.tobit(bit.rol(a, 5) + f + e + k + w[i])
      e = d
      d = c
      c = bit.rol(b, 30)
      b = a
      a = temp
    end

    h0 = bit.tobit(h0 + a)
    h1 = bit.tobit(h1 + b)
    h2 = bit.tobit(h2 + c)
    h3 = bit.tobit(h3 + d)
    h4 = bit.tobit(h4 + e)
  end

  local function u32be(v)
    return string.char(
      bit.band(bit.rshift(v, 24), 0xff),
      bit.band(bit.rshift(v, 16), 0xff),
      bit.band(bit.rshift(v, 8), 0xff),
      bit.band(v, 0xff)
    )
  end

  return u32be(h0) .. u32be(h1) .. u32be(h2) .. u32be(h3) .. u32be(h4)
end

local B64 = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"

local function base64_encode(data)
  if vim.base64 and vim.base64.encode then
    return vim.base64.encode(data)
  end
  local out = {}
  local len = #data
  for i = 1, len, 3 do
    local b1, b2, b3 = data:byte(i, i + 2)
    local n = bit.bor(bit.lshift(b1 or 0, 16), bit.lshift(b2 or 0, 8), b3 or 0)
    local c1 = bit.band(bit.rshift(n, 18), 0x3f) + 1
    local c2 = bit.band(bit.rshift(n, 12), 0x3f) + 1
    local c3 = bit.band(bit.rshift(n, 6), 0x3f) + 1
    local c4 = bit.band(n, 0x3f) + 1
    table.insert(out, B64:sub(c1, c1))
    table.insert(out, B64:sub(c2, c2))
    table.insert(out, b2 and B64:sub(c3, c3) or "=")
    table.insert(out, b3 and B64:sub(c4, c4) or "=")
  end
  return table.concat(out)
end

--- Compute RFC 6455 Sec-WebSocket-Accept header value
---@param sec_key string
---@return string
function M.compute_accept(sec_key)
  return base64_encode(sha1_raw(tostring(sec_key or "") .. WS_GUID))
end

-- =============================================================================
-- RFC 6455 Frame Encoding / Decoding
-- =============================================================================

--- Encode a server-to-client WebSocket frame (unmasked per RFC 6455)
---@param payload string
---@param opcode? integer default 0x1 (text)
---@return string
function M.encode_frame(payload, opcode)
  payload = tostring(payload or "")
  opcode = opcode or 0x1
  local len = #payload
  local b1 = bit.bor(0x80, bit.band(opcode, 0x0f))
  local header
  if len < 126 then
    header = string.char(b1, len)
  elseif len <= 0xffff then
    header = string.char(b1, 126, bit.band(bit.rshift(len, 8), 0xff), bit.band(len, 0xff))
  else
    local hi = math.floor(len / 0x100000000)
    local lo = len % 0x100000000
    header = string.char(
      b1,
      127,
      bit.band(bit.rshift(hi, 24), 0xff),
      bit.band(bit.rshift(hi, 16), 0xff),
      bit.band(bit.rshift(hi, 8), 0xff),
      bit.band(hi, 0xff),
      bit.band(bit.rshift(lo, 24), 0xff),
      bit.band(bit.rshift(lo, 16), 0xff),
      bit.band(bit.rshift(lo, 8), 0xff),
      bit.band(lo, 0xff)
    )
  end
  return header .. payload
end

--- Encode a masked client-to-server WebSocket frame (useful for testing/clients)
---@param payload string
---@param opcode? integer default 0x1 (text)
---@param mask_bytes? integer[] 4-byte mask key
---@return string
function M.encode_client_frame(payload, opcode, mask_bytes)
  payload = tostring(payload or "")
  opcode = opcode or 0x1
  local m = mask_bytes or { 0x37, 0xfa, 0x21, 0x3d }
  local len = #payload
  local b1 = bit.bor(0x80, bit.band(opcode, 0x0f))
  local header
  if len < 126 then
    header = string.char(b1, bit.bor(0x80, len))
  elseif len <= 0xffff then
    header = string.char(b1, bit.bor(0x80, 126), bit.band(bit.rshift(len, 8), 0xff), bit.band(len, 0xff))
  else
    local hi = math.floor(len / 0x100000000)
    local lo = len % 0x100000000
    header = string.char(
      b1,
      bit.bor(0x80, 127),
      bit.band(bit.rshift(hi, 24), 0xff),
      bit.band(bit.rshift(hi, 16), 0xff),
      bit.band(bit.rshift(hi, 8), 0xff),
      bit.band(hi, 0xff),
      bit.band(bit.rshift(lo, 24), 0xff),
      bit.band(bit.rshift(lo, 16), 0xff),
      bit.band(bit.rshift(lo, 8), 0xff),
      bit.band(lo, 0xff)
    )
  end
  local masked = {}
  for i = 1, len do
    local kb = m[((i - 1) % 4) + 1]
    masked[i] = string.char(bit.bxor(payload:byte(i), kb))
  end
  return header .. string.char(m[1], m[2], m[3], m[4]) .. table.concat(masked)
end

--- Try to decode one complete WebSocket frame from a byte buffer.
---@param buf string
---@return table|nil frame { fin: boolean, opcode: integer, payload: string }, string remaining
function M.decode_frame(buf)
  if #buf < 2 then
    return nil, buf
  end
  local b1, b2 = buf:byte(1, 2)
  local fin = bit.band(b1, 0x80) ~= 0
  local opcode = bit.band(b1, 0x0f)
  local masked = bit.band(b2, 0x80) ~= 0
  local len = bit.band(b2, 0x7f)
  local pos = 3

  if len == 126 then
    if #buf < pos + 1 then
      return nil, buf
    end
    local n1, n2 = buf:byte(pos, pos + 1)
    len = n1 * 256 + n2
    pos = pos + 2
  elseif len == 127 then
    if #buf < pos + 7 then
      return nil, buf
    end
    local hi = 0
    for i = 0, 3 do
      hi = hi * 256 + buf:byte(pos + i)
    end
    local lo = 0
    for i = 4, 7 do
      lo = lo * 256 + buf:byte(pos + i)
    end
    len = hi * 0x100000000 + lo
    pos = pos + 8
  end

  local mask_key = nil
  if masked then
    if #buf < pos + 3 then
      return nil, buf
    end
    mask_key = { buf:byte(pos, pos + 3) }
    pos = pos + 4
  end

  if #buf < pos + len - 1 then
    return nil, buf
  end

  local raw_payload = buf:sub(pos, pos + len - 1)
  local remaining = buf:sub(pos + len)

  local payload
  if masked and len > 0 then
    local out = {}
    for i = 1, len do
      local kb = mask_key[((i - 1) % 4) + 1]
      out[i] = string.char(bit.bxor(raw_payload:byte(i), kb))
    end
    payload = table.concat(out)
  else
    payload = raw_payload
  end

  return { fin = fin, opcode = opcode, payload = payload }, remaining
end

-- =============================================================================
-- HTTP Upgrade Parser & Pure-Lua WebSocket Server
-- =============================================================================

local function parse_http_headers(raw_head)
  local headers = {}
  local lines = vim.split(raw_head, "\r\n", { plain = true })
  local req_line = lines[1] or ""
  for i = 2, #lines do
    local k, v = lines[i]:match("^([^:]+):%s*(.*)$")
    if k and v then
      headers[k:lower()] = vim.trim(v)
    end
  end
  return req_line, headers
end

--- Create a new pure-LuaJIT WebSocket server instance
---@param opts? { host?: string, port?: integer, auth_token?: string, on_connect?: fun(client_id: integer), on_message?: fun(client_id: integer, msg: string), on_disconnect?: fun(client_id: integer) }
---@return table server
function M.new_server(opts)
  opts = opts or {}
  local server = {
    host = opts.host or "127.0.0.1",
    port = opts.port or 0,
    auth_token = opts.auth_token,
    on_connect = opts.on_connect,
    on_message = opts.on_message,
    on_disconnect = opts.on_disconnect,
    _tcp = nil,
    _clients = {},
    _next_id = 0,
    running = false,
  }

  local function close_client(cid)
    local c = server._clients[cid]
    if not c then
      return
    end
    local was_open = c.state == "open"
    c.state = "closed"
    server._clients[cid] = nil
    if c.sock then
      pcall(function()
        c.sock:read_stop()
        if not c.sock:is_closing() then
          c.sock:close()
        end
      end)
    end
    if was_open and server.on_disconnect then
      vim.schedule(function()
        pcall(server.on_disconnect, cid)
      end)
    end
  end

  local function write_raw(c, bytes)
    if not c or not c.sock or c.sock:is_closing() then
      return false
    end
    local ok = pcall(function()
      c.sock:write(bytes)
    end)
    return ok
  end

  local function handle_frames(c)
    while true do
      local frame, rem = M.decode_frame(c.buf)
      if not frame then
        c.buf = rem
        return
      end
      c.buf = rem

      if frame.opcode == 0x8 then
        -- Close handshake
        write_raw(c, M.encode_frame("", 0x8))
        close_client(c.id)
        return
      elseif frame.opcode == 0x9 then
        -- Ping -> Pong
        write_raw(c, M.encode_frame(frame.payload, 0xA))
      elseif frame.opcode == 0xA then
        -- Pong -> ignore
      elseif frame.opcode == 0x1 or frame.opcode == 0x2 then
        if frame.fin then
          local msg = frame.payload
          if server.on_message then
            vim.schedule(function()
              pcall(server.on_message, c.id, msg)
            end)
          end
        else
          c.frag = { frame.payload }
        end
      elseif frame.opcode == 0x0 and c.frag then
        table.insert(c.frag, frame.payload)
        if frame.fin then
          local msg = table.concat(c.frag)
          c.frag = nil
          if server.on_message then
            vim.schedule(function()
              pcall(server.on_message, c.id, msg)
            end)
          end
        end
      end
    end
  end

  function server:start()
    if self.running then
      return true, self.port
    end
    if not uv or not uv.new_tcp then
      return false, "libuv tcp unavailable"
    end

    local tcp = uv.new_tcp()
    local ok_bind, bind_err = tcp:bind(self.host, self.port or 0)
    if not ok_bind then
      pcall(function() tcp:close() end)
      return false, tostring(bind_err or "bind failed")
    end

    local sockname = tcp:getsockname()
    self.port = sockname and sockname.port or self.port

    local ok_listen, listen_err = tcp:listen(64, function(err)
      if err then
        return
      end
      local sock = uv.new_tcp()
      if not tcp:accept(sock) then
        pcall(function() sock:close() end)
        return
      end
      self._next_id = self._next_id + 1
      local cid = self._next_id
      local client = {
        id = cid,
        sock = sock,
        state = "handshake",
        buf = "",
        frag = nil,
      }
      self._clients[cid] = client

      sock:read_start(function(rerr, chunk)
        if rerr or not chunk then
          close_client(cid)
          return
        end
        client.buf = client.buf .. chunk
        if client.state == "handshake" then
          local head_end = client.buf:find("\r\n\r\n", 1, true)
          if not head_end then
            if #client.buf > 16384 then
              close_client(cid)
            end
            return
          end
          local raw_head = client.buf:sub(1, head_end - 1)
          client.buf = client.buf:sub(head_end + 4)
          local _, headers = parse_http_headers(raw_head)
          local sec_key = headers["sec-websocket-key"]
          if not sec_key or sec_key == "" then
            write_raw(client, "HTTP/1.1 400 Bad Request\r\nConnection: close\r\n\r\n")
            close_client(cid)
            return
          end
          if self.auth_token and self.auth_token ~= "" then
            local auth = headers["x-claude-code-ide-authorization"]
            if auth ~= self.auth_token then
              write_raw(client, "HTTP/1.1 401 Unauthorized\r\nConnection: close\r\n\r\n")
              close_client(cid)
              return
            end
          end
          local accept = M.compute_accept(sec_key)
          local resp = table.concat({
            "HTTP/1.1 101 Switching Protocols",
            "Upgrade: websocket",
            "Connection: Upgrade",
            "Sec-WebSocket-Accept: " .. accept,
            "",
            "",
          }, "\r\n")
          write_raw(client, resp)
          client.state = "open"
          if self.on_connect then
            vim.schedule(function()
              pcall(self.on_connect, cid)
            end)
          end
          if #client.buf > 0 then
            handle_frames(client)
          end
        elseif client.state == "open" then
          handle_frames(client)
        end
      end)
    end)

    if not ok_listen then
      pcall(function() tcp:close() end)
      return false, tostring(listen_err or "listen failed")
    end

    self._tcp = tcp
    self.running = true
    return true, self.port
  end

  function server:send(client_id, text)
    local c = self._clients[client_id]
    if not c or c.state ~= "open" then
      return false
    end
    return write_raw(c, M.encode_frame(text, 0x1))
  end

  function server:broadcast(text)
    local frame = M.encode_frame(text, 0x1)
    local n = 0
    for _, c in pairs(self._clients) do
      if c.state == "open" and write_raw(c, frame) then
        n = n + 1
      end
    end
    return n
  end

  function server:client_count()
    local n = 0
    for _, c in pairs(self._clients) do
      if c.state == "open" then
        n = n + 1
      end
    end
    return n
  end

  function server:stop()
    self.running = false
    for cid, _ in pairs(vim.deepcopy(self._clients)) do
      close_client(cid)
    end
    if self._tcp then
      pcall(function()
        if not self._tcp:is_closing() then
          self._tcp:close()
        end
      end)
      self._tcp = nil
    end
  end

  return server
end

return M
